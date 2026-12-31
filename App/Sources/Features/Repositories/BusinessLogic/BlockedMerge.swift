import ComposableArchitecture
import Foundation

/// Evidence for another check, never an instruction to delete. The person can change the action before closing.
nonisolated struct BlockedMerge: Codable, Equatable, Sendable {
  let tree: MissionWorktree
  let number: Int
  let url: String
  let head: String

  func matches(_ request: GithubPullRequest) -> Bool {
    request.state == "MERGED" && request.url == url && request.number == number
      && request.headRefName == tree.branch && request.headRefOid == head
  }

  /// The sidebar can pick a PR from another fork with the same branch name.
  /// Ask for this number on this target only and require the source to be a configured remote too.
  func confirmed(
    remotes: [GithubRemoteInfo], client: GithubCLIClient, account: GithubAccountOverride?
  ) async throws -> Bool {
    guard
      let target = remotes.first(where: { remote in
        let route = GitlabHosts.contains(remote.host) ? "-/merge_requests" : "pull"
        return url.lowercased()
          == "https://\(remote.host)/\(remote.owner)/\(remote.repo)/\(route)/\(number)".lowercased()
      })
    else { return false }
    func candidate(_ source: GithubRemoteInfo) -> MissionPullRequest {
      MissionPullRequest(
        platform: GitlabHosts.contains(target.host) ? .gitlab : .github, host: target.host,
        target: "\(target.owner)/\(target.repo)", source: "\(source.owner)/\(source.repo)",
        branch: tree.branch, head: head, number: number, url: url)
    }
    let output = try await client.reportQuery(target.host, candidate(target).detailQuery(target), account)
    return remotes.contains { source in
      source.host.lowercased() == target.host.lowercased() && (try? candidate(source).status(in: output)) == .merged
    }
  }
}

/// Tied to one close event. Never persisted or replayed on startup.
nonisolated struct ReleasedMerge: Equatable, Sendable {
  let evidence: BlockedMerge
  let sequence: Int
}

private nonisolated let blockedMergeLimiter = ConcurrencyLimiter(limit: 4)

nonisolated struct BlockedMergeCheck: Equatable, Sendable {
  let release: ReleasedMerge
  let tree: Worktree
  let repository: Repository.ID
  let action: MergedWorktreeAction
  let account: GithubAccountOverride?

  func inspect(git: GitClientDependency, client: GithubCLIClient) async -> Bool {
    let merge = release.evidence
    guard let root = tree.repositoryLocalURL, let url = tree.localURL,
      let revision = await git.archiveRevision(tree), revision.branch == merge.tree.branch,
      revision.head == merge.head
    else { return false }
    let remotes = await git.githubRemoteInfos(root)
    guard !Task.isCancelled,
      (try? await merge.confirmed(remotes: remotes, client: client, account: account)) == true,
      !Task.isCancelled, await git.githubRemoteInfos(root) == remotes,
      await git.removalRisks(url, merge.head).isEmpty,
      await git.archiveRevision(tree) == revision
    else { return false }
    return !Task.isCancelled
  }
}

extension RepositoriesFeature.State {
  func blockedMerge(for id: Worktree.ID) -> BlockedMerge? {
    guard githubIntegrationAvailability != .disabled, mergedWorktreeAction != nil, let tree = worktree(for: id),
      tree.isGitCheckout, tree.localURL != nil,
      !isMainWorktree(tree), !isWorktreeArchived(id),
      let current = try? CoordinationStore.currentWorktree(tree), current.created != nil,
      let row = worktreeInfoByID[id]?.pullRequest, row.number > 0, let head = row.headRefOid, !head.isEmpty
    else { return nil }
    @Shared(.repositorySettings(tree.repositoryLocation)) var settings
    let merge = BlockedMerge(tree: current, number: row.number, url: row.url, head: head)
    return settings.fetchesPullRequestState && merge.matches(row) ? merge : nil
  }
}

extension RepositoriesFeature {
  private func eligibleMerge(_ release: ReleasedMerge, state: State) -> BlockedMergeCheck? {
    let merge = release.evidence
    guard case .checking(let closer) = missionGuard, let store = closer.tasks.coordination,
      (try? store.isLatestClose(release)) == true,
      state.githubIntegrationAvailability != .disabled, let action = state.mergedWorktreeAction,
      let tree = state.worktree(for: merge.tree.id) ?? state.worktree(for: merge.tree.path),
      tree.isGitCheckout, tree.localURL != nil, !state.isMainWorktree(tree), !state.isWorktreePinned(tree),
      !state.isWorktreeArchived(tree.id), !state.deletingWorktreeIDs.contains(tree.id),
      let repository = state.repositoryID(containing: tree.id),
      let current = try? CoordinationStore.currentWorktree(tree),
      current.branch == merge.tree.branch, merge.tree.isSame(as: current) == true,
      !cleanupIsBusy(tree, state: state)
    else { return nil }
    // A restarted app need not have repopulated the row yet. A newer, conflicting row vetoes the old evidence.
    if let row = state.worktreeInfoByID[tree.id]?.pullRequest, !merge.matches(row) { return nil }
    @Shared(.repositorySettings(tree.repositoryLocation)) var settings
    guard settings.fetchesPullRequestState else { return nil }
    return BlockedMergeCheck(
      release: release, tree: tree, repository: repository, action: action, account: settings.githubAccountOverride)
  }

  func reconsider(_ release: ReleasedMerge, state: inout State) -> Effect<Action> {
    guard let check = eligibleMerge(release, state: state) else { return .none }
    return .run { [gitClient, githubCLI] send in
      let safe = await blockedMergeLimiter.run {
        await check.inspect(git: gitClient, client: githubCLI)
      }
      await send(.blockedMergeChecked(check, safe))
    }
  }

  func finishBlockedMerge(_ check: BlockedMergeCheck, safe: Bool, state: inout State) -> Effect<Action> {
    guard safe, let current = eligibleMerge(check.release, state: state),
      current.repository == check.repository, current.action == check.action, current.account == check.account
    else { return .none }
    let id = current.tree.id
    // Reserve now. Sending another action would leave a turn in which a new Mission could take the tree.
    switch check.action {
    case .archive:
      return beginWorktreeArchive(
        id, repositoryID: current.repository, isBackground: false, verifiedHead: check.release.evidence.head,
        state: &state)
    case .delete:
      @Shared(.settingsFile) var settingsFile
      let branch = settingsFile.global.deleteBranchOnAutomaticCleanup && state.prowlCreatedWorktreeIDs.contains(id)
      return reduceWorktreeLifecycle(
        state: &state, action: .deleteWorktreeConfirmed(id, current.repository, deleteBranch: branch, automatic: true))
    }
  }
}
