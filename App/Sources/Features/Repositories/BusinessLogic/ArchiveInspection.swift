import ComposableArchitecture
import Foundation

nonisolated struct ArchiveHold: Equatable, Sendable {
  enum Reason: Equatable, Sendable {
    case changes, unpushed, unavailable, replaced, busy, deletionFailed, remote

    var message: String {
      switch self {
      case .changes: String(localized: "Kept because the worktree or a submodule has uncommitted files.")
      case .unpushed: String(localized: "Kept because the worktree or a submodule has unpushed commits.")
      case .remote:
        String(
          localized:
            "Prowl can’t check this remote worktree. It won’t be deleted at expiry. Delete it manually."
        )
      case .unavailable: String(localized: "Prowl couldn’t verify that this worktree is safe to delete.")
      case .replaced: String(localized: "The worktree or its branch has changed since it was archived.")
      case .deletionFailed: String(localized: "Prowl couldn’t delete this worktree. It will check again later.")
      case .busy: String(localized: "Kept because the worktree may still be in use.")
      }
    }
  }

  let reason: Reason
  let retryAt: Date
}

private nonisolated let archiveInspectionLimiter = ConcurrencyLimiter(limit: 4)

nonisolated struct ArchiveInspection: Equatable, Sendable {
  let id: UUID
  let target: ArchivedAutoDeleteTarget
  let archive: ArchivedWorktree
  let tree: Worktree
  let period: AutoDeletePeriod
  let created: Date?
  let fetchesPullRequests: Bool
  let account: GithubAccountOverride?

  /// A squash merge can remove the last remote ref containing the original commit.
  private func mergedHead(
    _ head: String, git: GitClientDependency, client: GithubCLIClient
  ) async -> String? {
    if let saved = archive.identity?.mergedHead { return saved == head ? head : nil }
    guard fetchesPullRequests, let root = tree.repositoryLocalURL else { return nil }
    let branch = tree.name
    for remote in await git.githubRemoteInfos(root) {
      guard !Task.isCancelled else { return nil }
      guard
        let rows = try? await client.batchPullRequests(
          remote.host, remote.owner, remote.repo, [branch], [branch], account),
        let request = rows[branch], request.headRefName == branch, request.state == "MERGED",
        request.headRefOid == head
      else { continue }
      return head
    }
    return nil
  }

  enum Outcome: Equatable, Sendable {
    case keep(ArchiveHold.Reason)
    case safe(onBranch: Bool)
  }

  func inspect(git: GitClientDependency, client: GithubCLIClient) async -> Outcome {
    guard !Task.isCancelled, let url = tree.localURL, let before = await git.archiveRevision(tree) else {
      return .keep(.unavailable)
    }
    if let identity = archive.identity, identity.checkout != ArchivedWorktree.Checkout(before) {
      return .keep(.replaced)
    }
    // A detached worktree is displayed by folder name. It has no branch to look up or delete.
    if let branch = before.branch, branch != tree.name { return .keep(.replaced) }
    let merged = before.branch == nil ? nil : await mergedHead(before.head, git: git, client: client)
    guard !Task.isCancelled else { return .keep(.unavailable) }
    let risks = await git.removalRisks(url, merged)
    if let risk = risks.first {
      switch risk.kind {
      case .uncommittedFiles: return .keep(.changes)
      case .unpushedCommits: return .keep(.unpushed)
      case .unverifiable, .checkFailed: return .keep(.unavailable)
      }
    }
    guard await git.archiveRevision(tree) == before else { return .keep(.replaced) }
    return .safe(onBranch: before.branch != nil)
  }
}

extension RepositoriesFeature.State {
  mutating func clearArchiveInspection(_ id: Worktree.ID) {
    archiveInspections[id] = nil
    archiveHolds[id] = nil
  }

  mutating func keepArchive(_ id: Worktree.ID, reason: ArchiveHold.Reason, now: Date) {
    archiveHolds[id] = ArchiveHold(
      reason: reason, retryAt: reason == .remote ? .distantFuture : now.addingTimeInterval(3600))
  }

  func expiringTree(_ target: ArchivedAutoDeleteTarget, period: AutoDeletePeriod, now: Date) -> Worktree? {
    guard archivedAutoDeletePeriod == period else { return nil }
    return expiredArchivedWorktrees(for: period, now: now).first {
      $0.worktree.id == target.worktreeID && $0.repository.id == target.repositoryID
    }?.worktree
  }
}

extension RepositoriesFeature {
  private func archiveRefusal(_ tree: Worktree, archive: ArchivedWorktree, state: State) -> ArchiveHold.Reason? {
    if case .remote = tree.location { return .remote }
    guard tree.isGitCheckout else { return .unavailable }
    if let identity = archive.identity, !identity.matches(tree) { return .replaced }
    return cleanupIsBusy(tree, state: state) ? .busy : nil
  }

  func cleanupIsBusy(_ tree: Worktree, state: State) -> Bool {
    guard !state.archivingWorktreeIDs.contains(tree.id),
      !state.removingRepositoryIDs.contains(tree.repositoryLocation.id),
      !terminalClient.hasProtectedPanes(tree.id),
      missionGuard.archiveFailure(for: tree.id) == nil
    else { return true }
    let root = PathPolicy.trimmingTrailingSlashes(tree.location.path)
    for entry in state.activeAgents.entries {
      if entry.worktreeID == tree.id { return true }
      if let path = entry.workingDirectory?.path(percentEncoded: false),
        path == root || path.hasPrefix(root + "/")
      {
        return true
      }
    }
    return false
  }

  func inspectArchive(
    _ target: ArchivedAutoDeleteTarget, period: AutoDeletePeriod, state: inout State
  ) -> Effect<Action> {
    let id = target.worktreeID
    guard state.archiveInspections[id] == nil,
      let tree = state.expiringTree(target, period: period, now: now),
      let archive = state.archivedWorktrees.first(where: { $0.id == id })
    else { return .none }
    if let hold = state.archiveHolds[id], hold.retryAt > now { return .none }
    if let reason = archiveRefusal(tree, archive: archive, state: state) {
      state.keepArchive(id, reason: reason, now: now)
      return .none
    }
    @Shared(.repositorySettings(tree.repositoryLocation)) var settings
    let check = ArchiveInspection(
      id: uuid(), target: target, archive: archive, tree: tree, period: period,
      created: ArchivedWorktree.Identity.creationDate(tree),
      fetchesPullRequests: settings.fetchesPullRequestState, account: settings.githubAccountOverride)
    state.archiveInspections[id] = check
    return .run { [gitClient, githubCLI] send in
      let outcome = await archiveInspectionLimiter.run {
        await check.inspect(git: gitClient, client: githubCLI)
      }
      await send(.archiveInspected(check, outcome))
    }
  }

  func finishArchiveInspection(
    _ check: ArchiveInspection, outcome: ArchiveInspection.Outcome, state: inout State
  ) -> Effect<Action> {
    let id = check.tree.id
    guard state.archiveInspections[id] == check else { return .none }
    state.clearArchiveInspection(id)
    let target = check.target
    guard let tree = state.expiringTree(target, period: check.period, now: now),
      tree.location == check.tree.location, tree.repositoryLocation == check.tree.repositoryLocation,
      state.archivedWorktrees.contains(check.archive)
    else { return .none }
    @Shared(.repositorySettings(tree.repositoryLocation)) var settings
    guard tree.name == check.tree.name, check.created == ArchivedWorktree.Identity.creationDate(tree),
      settings.fetchesPullRequestState == check.fetchesPullRequests, settings.githubAccountOverride == check.account
    else {
      state.keepArchive(id, reason: .replaced, now: now)
      return .none
    }
    if case .keep(let reason) = outcome {
      state.keepArchive(id, reason: reason, now: now)
      return .none
    }
    if let reason = archiveRefusal(tree, archive: check.archive, state: state) {
      state.keepArchive(id, reason: reason, now: now)
      return .none
    }
    // Reserve the worktree in the same reducer turn as the last check.
    @Shared(.settingsFile) var settingsFile
    let deleteBranch =
      outcome == .safe(onBranch: true) && settingsFile.global.deleteBranchOnAutomaticCleanup
      && state.prowlCreatedWorktreeIDs.contains(id)
    return reduceWorktreeLifecycle(
      state: &state,
      action: .deleteWorktreeConfirmed(id, target.repositoryID, deleteBranch: deleteBranch, automatic: true),
      expiry: check)
  }
}
