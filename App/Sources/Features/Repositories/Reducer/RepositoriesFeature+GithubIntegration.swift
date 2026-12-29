import AppKit
import ComposableArchitecture
import Foundation

private let unresolvedGithubRepositoryMessage = String(
  localized: """
    Prowl could not determine which GitHub repository owns this pull request. \
    Check the repository remote and try again.
    """
)

extension RepositoriesFeature {
  static func resolveGithubRemoteInfo(
    repositoryLocation: RepositoryLocation,
    githubCLI: GithubCLIClient,
    repositoryHost: RepositoryHost
  ) async -> GithubRemoteInfo? {
    // Parsing the local git remote URL is ~20x faster than spawning `gh repo view`
    // (no gh subprocess, no network round trip). The batched GraphQL query that
    // follows is itself authoritative about whether the repo exists on GitHub, so
    // gh is only useful as a fallback for non-standard remotes that the regex in
    // GitClient cannot parse.
    if let remoteInfo = await repositoryHost.remoteInfo(for: repositoryLocation) {
      return remoteInfo
    }
    return await ghRemoteInfo(repositoryLocation: repositoryLocation, githubCLI: githubCLI)
  }

  /// The fallback for remotes that the git remote parser cannot read. `gh repo view` reads
  /// the repository from its working directory on this Mac, so it runs only for a local one.
  private static func ghRemoteInfo(
    repositoryLocation: RepositoryLocation,
    githubCLI: GithubCLIClient
  ) async -> GithubRemoteInfo? {
    guard let rootURL = repositoryLocation.localURL else { return nil }
    return await githubCLI.resolveRemoteInfo(rootURL)
  }

  static func resolveGithubRemoteInfos(
    repositoryLocation: RepositoryLocation,
    githubCLI: GithubCLIClient,
    repositoryHost: RepositoryHost
  ) async -> [GithubRemoteInfo] {
    let remoteInfos = await repositoryHost.githubRemoteInfos(for: repositoryLocation)
    if !remoteInfos.isEmpty {
      return remoteInfos
    }
    if let remoteInfo = await ghRemoteInfo(repositoryLocation: repositoryLocation, githubCLI: githubCLI) {
      return [remoteInfo]
    }
    return []
  }

  /// Resolves the repository of a pull request, or dismisses the progress toast
  /// and explains that the repository is unknown.
  static func resolveGithubRemoteInfoOrAlert(
    for pullRequest: GithubPullRequest,
    repositoryLocation: RepositoryLocation,
    githubCLI: GithubCLIClient,
    repositoryHost: RepositoryHost,
    send: Send<Action>
  ) async -> GithubRemoteInfo? {
    if let remoteInfo = await resolveGithubRemoteInfo(
      for: pullRequest, repositoryLocation: repositoryLocation, githubCLI: githubCLI, repositoryHost: repositoryHost)
    {
      return remoteInfo
    }
    send(.dismissToast)
    send(
      .presentAlert(
        title: String(localized: "GitHub repository not resolved"),
        message: unresolvedGithubRepositoryMessage
      )
    )
    return nil
  }

  static func resolveGithubRemoteInfo(
    for pullRequest: GithubPullRequest,
    repositoryLocation: RepositoryLocation,
    githubCLI: GithubCLIClient,
    repositoryHost: RepositoryHost
  ) async -> GithubRemoteInfo? {
    if let remoteInfo = GitClient.parseGithubRemoteInfo(pullRequest.url) {
      return remoteInfo
    }
    return await resolveGithubRemoteInfo(
      repositoryLocation: repositoryLocation,
      githubCLI: githubCLI,
      repositoryHost: repositoryHost
    )
  }
}

extension RepositoriesFeature {
  // swiftlint:disable:next cyclomatic_complexity function_body_length
  func reduceGithubIntegration(
    state: inout State,
    action: GithubIntegrationAction
  ) -> Effect<Action> {
    switch action {
    case .delayedPullRequestRefresh(let worktreeID):
      guard let worktree = state.worktree(for: worktreeID),
        let repositoryID = state.repositoryID(containing: worktreeID),
        let repository = state.repositories[id: repositoryID]
      else {
        return .none
      }
      // An action just changed this pull request; its refresh must not wait for the cadence.
      state.pullRequestRefreshForcedWorktreeIDs.insert(worktreeID)
      let repositoryLocation = worktree.repositoryLocation
      let worktreeIDs = repository.worktrees.map(\.id)
      return .run { [clock] send in
        try? await clock.sleep(for: .seconds(2))
        await send(
          .worktreeInfoEvent(
            .repositoryPullRequestRefresh(
              repository: repositoryLocation,
              worktreeIDs: worktreeIDs
            )
          )
        )
      }
      .cancellable(id: CancelID.delayedPRRefresh(worktreeID), cancelInFlight: true)

    case .repositoryPullRequestRefreshRequested(let repositoryLocation, let worktreeIDs):
      // A remote host that does not answer gets no pull request refresh either; its
      // refresh cadence backs off, and the request would wait for the host too.
      guard !state.unreachableRepositoryIDs.contains(repositoryLocation.standardized.id) else { return .none }
      @Shared(.repositorySettings(repositoryLocation)) var repositorySettings
      guard repositorySettings.fetchesPullRequestState else {
        return .none
      }
      let selectedWorktreeID = state.selectedWorktreeID
      let checkpoints = state.pullRequestRefreshCheckpointByWorktreeID
      let forced = state.pullRequestRefreshForcedWorktreeIDs
      let currentDate = worktreeIDs.contains { checkpoints[$0] != nil && !forced.contains($0) } ? now : nil
      let worktrees = worktreeIDs.compactMap { state.worktree(for: $0) }.filter { worktree in
        guard let currentDate, !forced.contains(worktree.id) else {
          return true
        }
        return PullRequestRefreshCadence.isDue(
          branch: worktree.name,
          checkpoint: checkpoints[worktree.id],
          now: currentDate,
          isSelected: worktree.id == selectedWorktreeID
        )
      }
      guard let firstWorktree = worktrees.first,
        let repositoryID = state.repositoryID(containing: firstWorktree.id)
      else {
        return .none
      }
      let dueWorktreeIDs = worktrees.map(\.id)
      var seen = Set<String>()
      let branches =
        worktrees
        .map(\.name)
        .filter { !$0.isEmpty && seen.insert($0).inserted }
      guard !branches.isEmpty else {
        return .none
      }
      switch state.githubIntegrationAvailability {
      case .available:
        if state.inFlightPullRequestRefreshRepositoryIDs.contains(repositoryID) {
          queuePullRequestRefresh(
            repositoryID: repositoryID,
            repositoryLocation: repositoryLocation,
            worktreeIDs: dueWorktreeIDs,
            refreshesByRepositoryID: &state.queuedPullRequestRefreshByRepositoryID
          )
          return .none
        }
        state.inFlightPullRequestRefreshRepositoryIDs.insert(repositoryID)
        let sentMarks = state.pullRequestRefreshForcedWorktreeIDs.intersection(dueWorktreeIDs)
        state.pullRequestRefreshForcedWorktreeIDs.subtract(sentMarks)
        if !sentMarks.isEmpty {
          state.sentPullRequestRefreshMarks[repositoryID, default: []].formUnion(sentMarks)
        }
        // Only the selected worktree's pull request lists each check; the rest carry counts.
        let detailBranches = worktrees.filter { $0.id == state.selectedWorktreeID }.map(\.name)
        return enqueueBatchedPullRequestRefresh(
          repositoryID: repositoryID,
          repositoryLocation: repositoryLocation,
          worktrees: worktrees,
          branches: branches,
          detailBranches: detailBranches
        )
      case .unknown:
        queuePullRequestRefresh(
          repositoryID: repositoryID,
          repositoryLocation: repositoryLocation,
          worktreeIDs: dueWorktreeIDs,
          refreshesByRepositoryID: &state.pendingPullRequestRefreshByRepositoryID
        )
        return .send(.githubIntegration(.refreshGithubIntegrationAvailability))
      case .checking:
        queuePullRequestRefresh(
          repositoryID: repositoryID,
          repositoryLocation: repositoryLocation,
          worktreeIDs: dueWorktreeIDs,
          refreshesByRepositoryID: &state.pendingPullRequestRefreshByRepositoryID
        )
        return .none
      case .unavailable:
        queuePullRequestRefresh(
          repositoryID: repositoryID,
          repositoryLocation: repositoryLocation,
          worktreeIDs: dueWorktreeIDs,
          refreshesByRepositoryID: &state.pendingPullRequestRefreshByRepositoryID
        )
        return .none
      case .disabled:
        return .none
      }

    case .refreshGithubIntegrationAvailability:
      guard state.githubIntegrationAvailability != .checking,
        state.githubIntegrationAvailability != .disabled
      else {
        return .none
      }
      state.githubIntegrationAvailability = .checking
      let githubIntegration = githubIntegration
      let githubCLI = githubCLI
      return .run { send in
        let isAvailable = await githubIntegration.isAvailable()
        await send(.githubIntegration(.githubIntegrationAvailabilityUpdated(isAvailable)))
        // `glab` can wait a long time for a GitLab host, so GitHub refreshes start before it answers.
        if isAvailable, await githubCLI.loadGitlabHosts() {
          await send(.githubIntegration(.gitlabHostsFound))
        }
      }
      .cancellable(id: CancelID.githubIntegrationAvailability, cancelInFlight: true)

    case .gitlabHostsFound:
      // Everything that looked at a GitLab remote before now took it for an unknown host.
      var effects: [Effect<Action>] = state.repositories
        .filter { $0.capabilities.supportsCodeHost && state.githubHostsByRepositoryID[$0.id] == nil }
        .map { repository in
          .send(
            .githubIntegration(
              .repositoryPullRequestRefreshRequested(
                repositoryLocation: repository.location,
                worktreeIDs: repository.worktrees.map(\.id)
              )
            )
          )
        }
      if let effect = detectCodeHostsEffect(for: state.repositories) {
        effects.append(effect)
      }
      effects.append(refreshWorkspaceChildrenEffect(state: state))
      return .merge(effects)

    case .githubIntegrationAvailabilityUpdated(let isAvailable):
      guard state.githubIntegrationAvailability != .disabled else {
        return .none
      }
      state.githubIntegrationAvailability = isAvailable ? .available : .unavailable
      guard isAvailable else {
        for (repositoryID, queued) in state.queuedPullRequestRefreshByRepositoryID {
          queuePullRequestRefresh(
            repositoryID: repositoryID,
            repositoryLocation: queued.repositoryLocation,
            worktreeIDs: queued.worktreeIDs,
            refreshesByRepositoryID: &state.pendingPullRequestRefreshByRepositoryID
          )
        }
        state.queuedPullRequestRefreshByRepositoryID.removeAll()
        state.inFlightPullRequestRefreshRepositoryIDs.removeAll()
        state.restoreUnansweredPullRequestRefreshMarks()
        clearAllPullRequestRefreshTracking(state: &state)
        return .run { send in
          while !Task.isCancelled {
            try? await clock.sleep(for: githubIntegrationRecoveryInterval)
            guard !Task.isCancelled else {
              return
            }
            await send(.githubIntegration(.refreshGithubIntegrationAvailability))
          }
        }
        .cancellable(id: CancelID.githubIntegrationRecovery, cancelInFlight: true)
      }
      let pendingRefreshes = state.pendingPullRequestRefreshByRepositoryID.values.sorted {
        $0.repositoryLocation.id < $1.repositoryLocation.id
      }
      state.pendingPullRequestRefreshByRepositoryID.removeAll()
      return .merge(
        .cancel(id: CancelID.githubIntegrationRecovery),
        .merge(
          pendingRefreshes.map { pending in
            .send(
              .worktreeInfoEvent(
                .repositoryPullRequestRefresh(
                  repository: pending.repositoryLocation,
                  worktreeIDs: pending.worktreeIDs
                )
              )
            )
          }
        )
      )

    case .repositoryPullRequestRefreshCompleted(let repositoryID):
      state.restoreUnansweredPullRequestRefreshMarks(of: repositoryID)
      state.inFlightPullRequestRefreshRepositoryIDs.remove(repositoryID)
      clearPullRequestRefreshTracking(repositoryID: repositoryID, state: &state)
      guard state.githubIntegrationAvailability == .available,
        let pending = state.queuedPullRequestRefreshByRepositoryID.removeValue(
          forKey: repositoryID
        )
      else {
        return .none
      }
      return .send(
        .worktreeInfoEvent(
          .repositoryPullRequestRefresh(
            repository: pending.repositoryLocation,
            worktreeIDs: pending.worktreeIDs
          )
        )
      )

    case .pullRequestRefreshBatchCountResolved(let repositoryID, let hosts, let remotePriorities):
      state.githubHostsByRepositoryID[repositoryID] = hosts
      guard state.inFlightPullRequestRefreshRepositoryIDs.contains(repositoryID) else {
        return .none
      }
      state.prRefreshBatchCountsByRepositoryID[repositoryID] = max(1, hosts.count)
      state.prRefreshRemotePrioritiesByRepositoryID[repositoryID] = remotePriorities
      state.prRefreshResultPrioritiesByRepositoryID.removeValue(forKey: repositoryID)
      return .none

    case .repositoryPullRequestsLoaded(let repositoryID, let pullRequestsByWorktreeID):
      guard let repository = state.repositories[id: repositoryID] else {
        return .none
      }
      var mergedWorktreeIDs: [Worktree.ID] = []
      for worktreeID in pullRequestsByWorktreeID.keys.sorted() {
        guard let worktree = repository.worktrees[id: worktreeID] else {
          continue
        }
        let loadedPullRequest = pullRequestsByWorktreeID[worktreeID] ?? nil
        let displayedPullRequest = Self.displayPullRequest(loadedPullRequest, for: worktree)
        let previousPullRequest = state.worktreeInfoByID[worktreeID]?.pullRequest
        let pullRequest = Self.preservingMergeableState(
          displayedPullRequest,
          previous: previousPullRequest
        )
        guard previousPullRequest != pullRequest else {
          continue
        }
        let previousMerged = previousPullRequest?.state == "MERGED"
        let nextMerged = pullRequest?.state == "MERGED"
        updateWorktreePullRequest(
          worktreeID: worktreeID,
          pullRequest: pullRequest,
          state: &state
        )
        if state.mergedWorktreeAction != nil,
          !previousMerged,
          nextMerged,
          !state.isMainWorktree(worktree),
          !state.isWorktreeArchived(worktreeID),
          !state.deletingWorktreeIDs.contains(worktreeID)
        {
          mergedWorktreeIDs.append(worktreeID)
        }
      }
      guard !mergedWorktreeIDs.isEmpty else {
        return .none
      }
      switch state.mergedWorktreeAction {
      case .archive:
        return .merge(
          mergedWorktreeIDs.map { worktreeID in
            .send(.worktreeLifecycle(.archiveWorktreeConfirmed(worktreeID, repositoryID, automatic: true)))
          }
        )
      case .delete:
        @Shared(.settingsFile) var settingsFile
        return .merge(
          mergedWorktreeIDs.map { worktreeID in
            let shouldDeleteBranch =
              settingsFile.global.deleteBranchOnAutomaticCleanup
              && state.prowlCreatedWorktreeIDs.contains(worktreeID)
            return .send(
              .worktreeLifecycle(
                .deleteWorktreeConfirmed(
                  worktreeID,
                  repositoryID,
                  deleteBranch: shouldDeleteBranch, automatic: true
                ))
            )
          }
        )
      case nil:
        return .none
      }

    case .pullRequestAction(let worktreeID, let action):
      guard let worktree = state.worktree(for: worktreeID),
        let repositoryID = state.repositoryID(containing: worktreeID),
        let repository = state.repositories[id: repositoryID]
      else {
        return .send(
          .presentAlert(
            title: String(localized: "Repository not available"),
            message: String(localized: "Prowl could not find the selected repository.")
          )
        )
      }
      let repositoryLocation = worktree.repositoryLocation
      let optionalPullRequest = state.worktreeInfo(for: worktreeID)?.pullRequest
      if case .openOnCodeHost = action {
        let repositoryHost = repositoryHost
        let openURLClient = openURLClient
        let pullRequestURL = optionalPullRequest.flatMap { Self.validWebURL($0.url) }
        return .run { send in
          if let pullRequestURL {
            await openURLClient.open(pullRequestURL)
            return
          }
          guard let repositoryURL = await repositoryHost.repositoryWebURL(for: repositoryLocation) else {
            await send(
              .presentAlert(
                title: String(localized: "Repository URL not available"),
                message: String(localized: "Prowl could not determine a code host URL for this repository.")
              )
            )
            return
          }
          await openURLClient.open(repositoryURL)
        }
      }
      guard let pullRequest = optionalPullRequest else {
        return .send(
          .presentAlert(
            title: String(localized: "Pull request not available"),
            message: String(localized: "Prowl could not find a pull request for this worktree.")
          )
        )
      }
      let pullRequestRefresh = WorktreeInfoWatcherClient.Event.repositoryPullRequestRefresh(
        repository: worktree.repositoryLocation,
        worktreeIDs: repository.worktrees.map(\.id)
      )
      let branchName = pullRequest.headRefName ?? worktree.name
      let failingCheckDetailsURL = (pullRequest.statusCheckRollup?.checks ?? []).first {
        $0.checkState == .failure && $0.detailsUrl != nil
      }?.detailsUrl
      switch action {
      case .openOnCodeHost:
        return .none

      case .copyFailingJobURL:
        guard let failingCheckDetailsURL, !failingCheckDetailsURL.isEmpty else {
          return .send(
            .presentAlert(
              title: String(localized: "Failing check not found"),
              message: String(localized: "Prowl could not find a failing check URL.")
            )
          )
        }
        return .run { send in
          await MainActor.run {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(failingCheckDetailsURL, forType: .string)
          }
          await send(.showToast(.success(String(localized: "Failing job URL copied"))))
        }

      case .openFailingCheckDetails:
        guard let failingCheckDetailsURL, let url = URL(string: failingCheckDetailsURL) else {
          return .send(
            .presentAlert(
              title: String(localized: "Failing check not found"),
              message: String(localized: "Prowl could not find a failing check with details.")
            )
          )
        }
        return .run { @MainActor _ in
          NSWorkspace.shared.open(url)
        }

      case .markReadyForReview:
        let githubCLI = githubCLI
        let githubIntegration = githubIntegration
        let repositoryHost = repositoryHost
        return .run { send in
          guard await githubIntegration.isAvailable() else {
            await send(
              .presentAlert(
                title: String(localized: "GitHub integration unavailable"),
                message: String(localized: "Enable GitHub integration to mark a pull request as ready.")
              )
            )
            return
          }
          await send(.showToast(.inProgress(String(localized: "Marking PR ready…"))))
          do {
            @Shared(.repositorySettings(repositoryLocation)) var repositorySettings
            guard
              let remoteInfo = await Self.resolveGithubRemoteInfoOrAlert(
                for: pullRequest, repositoryLocation: repositoryLocation, githubCLI: githubCLI,
                repositoryHost: repositoryHost,
                send: send)
            else { return }
            try await githubCLI.markPullRequestReady(
              remoteInfo,
              pullRequest.number,
              repositorySettings.githubAccountOverride
            )
            await send(.showToast(.success(String(localized: "Pull request marked ready"))))
            await send(.githubIntegration(.delayedPullRequestRefresh(worktreeID)))
          } catch {
            await send(.dismissToast)
            await send(
              .presentAlert(
                title: String(localized: "Failed to mark pull request ready"),
                message: error.localizedDescription
              )
            )
          }
        }

      case .merge:
        let githubCLI = githubCLI
        let githubIntegration = githubIntegration
        let repositoryHost = repositoryHost
        return .run { send in
          guard await githubIntegration.isAvailable() else {
            await send(
              .presentAlert(
                title: String(localized: "GitHub integration unavailable"),
                message: String(localized: "Enable GitHub integration to merge a pull request.")
              )
            )
            return
          }
          @Shared(.repositorySettings(repositoryLocation)) var repositorySettings
          @Shared(.settingsFile) var settingsFile
          let strategy = repositorySettings.pullRequestMergeStrategy ?? settingsFile.global.pullRequestMergeStrategy
          await send(.showToast(.inProgress(String(localized: "Merging pull request…"))))
          do {
            guard
              let remoteInfo = await Self.resolveGithubRemoteInfoOrAlert(
                for: pullRequest, repositoryLocation: repositoryLocation, githubCLI: githubCLI,
                repositoryHost: repositoryHost,
                send: send)
            else { return }
            try await githubCLI.mergePullRequest(
              remoteInfo,
              pullRequest.number,
              strategy,
              repositorySettings.githubAccountOverride
            )
            await send(.showToast(.success(String(localized: "Pull request merged"))))
            await send(.worktreeInfoEvent(pullRequestRefresh))
            await send(.githubIntegration(.delayedPullRequestRefresh(worktreeID)))
          } catch {
            await send(.dismissToast)
            await send(
              .presentAlert(
                title: String(localized: "Failed to merge pull request"),
                message: error.localizedDescription
              )
            )
          }
        }

      case .close:
        let githubCLI = githubCLI
        let githubIntegration = githubIntegration
        let repositoryHost = repositoryHost
        return .run { send in
          guard await githubIntegration.isAvailable() else {
            await send(
              .presentAlert(
                title: String(localized: "GitHub integration unavailable"),
                message: String(localized: "Enable GitHub integration to close a pull request.")
              )
            )
            return
          }
          await send(.showToast(.inProgress(String(localized: "Closing pull request…"))))
          do {
            @Shared(.repositorySettings(repositoryLocation)) var repositorySettings
            guard
              let remoteInfo = await Self.resolveGithubRemoteInfoOrAlert(
                for: pullRequest, repositoryLocation: repositoryLocation, githubCLI: githubCLI,
                repositoryHost: repositoryHost,
                send: send)
            else { return }
            try await githubCLI.closePullRequest(
              remoteInfo,
              pullRequest.number,
              repositorySettings.githubAccountOverride
            )
            await send(.showToast(.success(String(localized: "Pull request closed"))))
            await send(.worktreeInfoEvent(pullRequestRefresh))
            await send(.githubIntegration(.delayedPullRequestRefresh(worktreeID)))
          } catch {
            await send(.dismissToast)
            await send(
              .presentAlert(
                title: String(localized: "Failed to close pull request"),
                message: error.localizedDescription
              )
            )
          }
        }

      case .copyCiFailureLogs:
        let githubCLI = githubCLI
        let githubIntegration = githubIntegration
        let repositoryHost = repositoryHost
        return .run { send in
          guard await githubIntegration.isAvailable() else {
            await send(
              .presentAlert(
                title: String(localized: "GitHub integration unavailable"),
                message: String(localized: "Enable GitHub integration to copy CI failure logs.")
              )
            )
            return
          }
          guard !branchName.isEmpty else {
            await send(
              .presentAlert(
                title: String(localized: "Branch name unavailable"),
                message: String(localized: "Prowl could not determine the pull request branch.")
              )
            )
            return
          }
          await send(.showToast(.inProgress(String(localized: "Fetching CI logs…"))))
          do {
            @Shared(.repositorySettings(repositoryLocation)) var repositorySettings
            let accountOverride = repositorySettings.githubAccountOverride
            guard
              let remoteInfo = await Self.resolveGithubRemoteInfoOrAlert(
                for: pullRequest, repositoryLocation: repositoryLocation, githubCLI: githubCLI,
                repositoryHost: repositoryHost,
                send: send)
            else { return }
            guard
              let run = try await githubCLI.latestFailedRun(
                remoteInfo: remoteInfo, branchName: branchName, accountOverride: accountOverride,
                noFailureMessage: String(localized: "Prowl could not find a failing workflow run to copy logs from."),
                send: send)
            else { return }
            let failedLogs = try await githubCLI.failedRunLogs(remoteInfo, run.databaseId, accountOverride)
            let logs =
              if failedLogs.isEmpty {
                try await githubCLI.runLogs(remoteInfo, run.databaseId, accountOverride)
              } else {
                failedLogs
              }
            guard !logs.isEmpty else {
              await send(.dismissToast)
              await send(
                .presentAlert(
                  title: String(localized: "No CI logs available"),
                  message: String(localized: "The workflow run failed but produced no logs.")
                )
              )
              return
            }
            await MainActor.run {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(logs, forType: .string)
            }
            await send(.showToast(.success(String(localized: "CI failure logs copied"))))
          } catch {
            await send(.dismissToast)
            await send(
              .presentAlert(
                title: String(localized: "Failed to copy CI failure logs"),
                message: error.localizedDescription
              )
            )
          }
        }

      case .rerunFailedJobs:
        let githubCLI = githubCLI
        let githubIntegration = githubIntegration
        let repositoryHost = repositoryHost
        return .run { send in
          guard await githubIntegration.isAvailable() else {
            await send(
              .presentAlert(
                title: String(localized: "GitHub integration unavailable"),
                message: String(localized: "Enable GitHub integration to re-run failed jobs.")
              )
            )
            return
          }
          guard !branchName.isEmpty else {
            await send(
              .presentAlert(
                title: String(localized: "Branch name unavailable"),
                message: String(localized: "Prowl could not determine the pull request branch.")
              )
            )
            return
          }
          await send(.showToast(.inProgress(String(localized: "Re-running failed jobs…"))))
          do {
            @Shared(.repositorySettings(repositoryLocation)) var repositorySettings
            let accountOverride = repositorySettings.githubAccountOverride
            guard
              let remoteInfo = await Self.resolveGithubRemoteInfoOrAlert(
                for: pullRequest, repositoryLocation: repositoryLocation, githubCLI: githubCLI,
                repositoryHost: repositoryHost,
                send: send)
            else { return }
            guard
              let run = try await githubCLI.latestFailedRun(
                remoteInfo: remoteInfo, branchName: branchName, accountOverride: accountOverride,
                noFailureMessage: String(localized: "Prowl could not find a failing workflow run to re-run."),
                send: send)
            else { return }
            try await githubCLI.rerunFailedJobs(remoteInfo, run.databaseId, accountOverride)
            await send(.showToast(.success(String(localized: "Failed jobs re-run started"))))
            await send(.githubIntegration(.delayedPullRequestRefresh(worktreeID)))
          } catch {
            await send(.dismissToast)
            await send(
              .presentAlert(
                title: String(localized: "Failed to re-run failed jobs"),
                message: error.localizedDescription
              )
            )
          }
        }
      }

    case .setGithubIntegrationEnabled(let isEnabled):
      if isEnabled {
        state.githubIntegrationAvailability = .unknown
        state.pendingPullRequestRefreshByRepositoryID.removeAll()
        state.queuedPullRequestRefreshByRepositoryID.removeAll()
        state.inFlightPullRequestRefreshRepositoryIDs.removeAll()
        state.restoreUnansweredPullRequestRefreshMarks()
        clearAllPullRequestRefreshTracking(state: &state)
        return .merge(
          .cancel(id: CancelID.githubIntegrationRecovery),
          .send(.githubIntegration(.refreshGithubIntegrationAvailability))
        )
      }
      state.githubIntegrationAvailability = .disabled
      state.pendingPullRequestRefreshByRepositoryID.removeAll()
      state.queuedPullRequestRefreshByRepositoryID.removeAll()
      state.inFlightPullRequestRefreshRepositoryIDs.removeAll()
      state.restoreUnansweredPullRequestRefreshMarks()
      clearAllPullRequestRefreshTracking(state: &state)
      let worktreeIDs = Array(state.worktreeInfoByID.keys)
      for worktreeID in worktreeIDs {
        state.worktreeInfoByID[worktreeID]?.uncheckedGitlabHost = nil
        updateWorktreePullRequest(
          worktreeID: worktreeID,
          pullRequest: nil,
          state: &state
        )
      }
      return .merge(
        .cancel(id: CancelID.githubIntegrationAvailability),
        .cancel(id: CancelID.githubIntegrationRecovery)
      )

    case .setMergedWorktreeAction(let action):
      state.mergedWorktreeAction = action
      return .none

    case .pullRequestRefreshBatchOutcome(let outcome):
      // A request that was on its way when the person turned the integration off.
      guard state.githubIntegrationAvailability != .disabled else { return .none }
      return reduceBatchOutcome(state: &state, outcome: outcome)

    case .rateLimitBlocksChanged(let blocks):
      state.githubRateLimitBlocks = blocks
      return .none

    case .retryRateLimitedRequests:
      // The selected worktree's refresh is the probe, so its status shows as soon as GitHub answers.
      var refresh: Action?
      if let worktreeID = state.selectedWorktreeID,
        let worktree = state.worktree(for: worktreeID),
        let repositoryID = state.repositoryID(containing: worktreeID),
        let repository = state.repositories[id: repositoryID]
      {
        state.pullRequestRefreshForcedWorktreeIDs.insert(worktreeID)
        refresh = .worktreeInfoEvent(
          .repositoryPullRequestRefresh(
            repository: worktree.repositoryLocation,
            worktreeIDs: repository.worktrees.map(\.id)
          )
        )
      }
      let githubCLI = githubCLI
      return .run { [refresh] send in
        await githubCLI.retryRateLimitedRequests()
        if let refresh {
          await send(refresh)
        }
      }
    }
  }

  private func reduceBatchOutcome(
    state: inout State,
    outcome: PullRequestRefreshCoordinator.Outcome
  ) -> Effect<Action> {
    if let (repositoryID, host) = outcome.unchecked {
      state.prRefreshUncheckedHostByRepositoryID[repositoryID] = host
    }
    switch outcome {
    case .refreshed(let repositoryID, let worktreeIDs, let prsByBranch, let confirmedNoPrBranches, let isPartial, _):
      guard let repository = state.repositories[id: repositoryID] else {
        state.inFlightPullRequestRefreshRepositoryIDs.remove(repositoryID)
        clearPullRequestRefreshTracking(repositoryID: repositoryID, state: &state)
        return .none
      }
      // A host whose repositories did not all answer leaves the branch status on that host unknown,
      // like a host whose batch failed: its found pull requests show, but nothing is confirmed absent
      // and no checkpoint is recorded.
      if isPartial {
        state.prRefreshFailedBatchRepositoryIDs.insert(repositoryID)
      }
      mergePullRequestRefreshResults(
        repositoryID: repositoryID,
        prsByBranch: prsByBranch,
        confirmedNoPrBranches: confirmedNoPrBranches,
        state: &state
      )
      guard consumePullRequestRefreshBatch(repositoryID: repositoryID, state: &state) else {
        return .none
      }
      let mergedPRsByBranch =
        state.prRefreshResultsByRepositoryID.removeValue(
          forKey: repositoryID
        ) ?? [:]
      let hadFailedBatch = state.prRefreshFailedBatchRepositoryIDs.remove(repositoryID) != nil
      let accumulatedConfirmedNoPrBranches =
        state.prRefreshNoPrBranchesByID.removeValue(
          forKey: repositoryID
        ) ?? []
      // A failed host batch means branch status on that host is unknown, even when
      // it arrived before this final refreshed outcome — suppress confirmed clears.
      let confirmedNoPrBranches = hadFailedBatch ? [] : accumulatedConfirmedNoPrBranches
      state.prRefreshResultPrioritiesByRepositoryID.removeValue(forKey: repositoryID)
      markUncheckedMergeRequests(
        repository: repository, worktreeIDs: worktreeIDs,
        answeredBranches: confirmedNoPrBranches.union(mergedPRsByBranch.keys), state: &state)
      // A branch's status is settled only when every host batch came back complete: a found pull
      // request or a confirmed absence then records a checkpoint from the answer and drops its mark.
      // Otherwise the branch stays due, and a sent mark goes back on completion.
      if !hadFailedBatch {
        recordAnsweredPullRequestRefresh(
          repositoryID: repositoryID,
          worktreeIDs: worktreeIDs,
          prsByBranch: mergedPRsByBranch,
          confirmedNoPrBranches: confirmedNoPrBranches,
          state: &state
        )
      }
      let prsByWorktreeID = pullRequestsByWorktreeID(
        repository: repository,
        worktreeIDs: worktreeIDs,
        prsByBranch: mergedPRsByBranch,
        confirmedNoPrBranches: confirmedNoPrBranches
      )
      return .merge(
        .send(
          .githubIntegration(
            .repositoryPullRequestsLoaded(
              repositoryID: repositoryID,
              pullRequestsByWorktreeID: prsByWorktreeID
            )
          )
        ),
        .send(.githubIntegration(.repositoryPullRequestRefreshCompleted(repositoryID)))
      )
    case .failed(let repositoryID, let worktreeIDs, _, _):
      state.prRefreshFailedBatchRepositoryIDs.insert(repositoryID)
      guard consumePullRequestRefreshBatch(repositoryID: repositoryID, state: &state) else {
        return .none
      }
      let mergedPRsByBranch =
        state.prRefreshResultsByRepositoryID.removeValue(
          forKey: repositoryID
        ) ?? [:]
      state.prRefreshFailedBatchRepositoryIDs.remove(repositoryID)
      _ = state.prRefreshNoPrBranchesByID.removeValue(forKey: repositoryID)
      state.prRefreshResultPrioritiesByRepositoryID.removeValue(forKey: repositoryID)
      let repository = state.repositories[id: repositoryID]
      if let repository {
        markUncheckedMergeRequests(
          repository: repository, worktreeIDs: worktreeIDs, answeredBranches: Set(mergedPRsByBranch.keys),
          state: &state)
      }
      guard !mergedPRsByBranch.isEmpty, let repository else {
        return .send(.githubIntegration(.repositoryPullRequestRefreshCompleted(repositoryID)))
      }
      return .merge(
        .send(
          .githubIntegration(
            .repositoryPullRequestsLoaded(
              repositoryID: repositoryID,
              pullRequestsByWorktreeID: pullRequestsByWorktreeID(
                repository: repository,
                worktreeIDs: worktreeIDs,
                prsByBranch: mergedPRsByBranch,
                confirmedNoPrBranches: []
              )
            )
          )
        ),
        .send(.githubIntegration(.repositoryPullRequestRefreshCompleted(repositoryID)))
      )
    }
  }

  /// Ends the refresh cycle: a branch with no answer from GitLab must not look like one with no merge request, and a
  /// merge request that stays from an earlier cycle must not look current, whatever host failed.
  private func markUncheckedMergeRequests(
    repository: Repository,
    worktreeIDs: [Worktree.ID],
    answeredBranches: Set<String>,
    state: inout State
  ) {
    let host = state.prRefreshUncheckedHostByRepositoryID.removeValue(forKey: repository.id)
    for worktreeID in worktreeIDs {
      guard let worktree = repository.worktrees[id: worktreeID] else { continue }
      var entry = state.worktreeInfoByID[worktreeID] ?? WorktreeInfoEntry()
      let old = entry.pullRequest.flatMap { $0.isMergeRequest ? URL(string: $0.url)?.host : nil }
      entry.uncheckedGitlabHost = answeredBranches.contains(worktree.name) ? nil : old ?? host
      state.worktreeInfoByID[worktreeID] = entry.isEmpty ? nil : entry
    }
  }

  private func mergePullRequestRefreshResults(
    repositoryID: Repository.ID,
    prsByBranch: [String: GithubPullRequest],
    confirmedNoPrBranches: Set<String>,
    state: inout State
  ) {
    var merged = state.prRefreshResultsByRepositoryID[repositoryID] ?? [:]
    var resultPriorities = state.prRefreshResultPrioritiesByRepositoryID[repositoryID] ?? [:]
    let remotePriorities = state.prRefreshRemotePrioritiesByRepositoryID[repositoryID] ?? [:]
    // Host batches race independently. Use the returned PR URL to recover its
    // source repo, then compare against the original remote order before replacing.
    for (branch, pullRequest) in prsByBranch {
      let priority = remotePriority(for: pullRequest, remotePriorities: remotePriorities)
      if merged[branch] == nil || priority < (resultPriorities[branch] ?? .max) {
        merged[branch] = pullRequest
        resultPriorities[branch] = priority
      }
    }
    // Accumulate confirmed-no-PR branches. Only clear when all repos for a
    // branch succeeded and none returned a PR — partial failures leave the
    // branch out of confirmedNoPrBranches so existing state is preserved.
    var existingConfirmed = state.prRefreshNoPrBranchesByID[repositoryID] ?? []
    existingConfirmed.formUnion(confirmedNoPrBranches)
    // Remove any confirmed-no-PR entries that now have a PR (priority-based
    // merge may have resolved a later host's PR over an earlier "no PR").
    existingConfirmed.subtract(merged.keys)
    state.prRefreshNoPrBranchesByID[repositoryID] = existingConfirmed
    state.prRefreshResultsByRepositoryID[repositoryID] = merged
    state.prRefreshResultPrioritiesByRepositoryID[repositoryID] = resultPriorities
  }

  private func remotePriority(
    for pullRequest: GithubPullRequest,
    remotePriorities: [String: Int]
  ) -> Int {
    guard let remoteInfo = GitClient.parseGithubRemoteInfo(pullRequest.url) else {
      return .max
    }
    return remotePriorities[Self.pullRequestRefreshRemotePriorityKey(remoteInfo)] ?? .max
  }

  private func clearPullRequestRefreshTracking(
    repositoryID: Repository.ID,
    state: inout State
  ) {
    state.prRefreshBatchCountsByRepositoryID.removeValue(forKey: repositoryID)
    state.prRefreshResultsByRepositoryID.removeValue(forKey: repositoryID)
    state.prRefreshNoPrBranchesByID.removeValue(forKey: repositoryID)
    state.prRefreshFailedBatchRepositoryIDs.remove(repositoryID)
    state.prRefreshUncheckedHostByRepositoryID.removeValue(forKey: repositoryID)
    state.prRefreshRemotePrioritiesByRepositoryID.removeValue(forKey: repositoryID)
    state.prRefreshResultPrioritiesByRepositoryID.removeValue(forKey: repositoryID)
  }

  private func clearAllPullRequestRefreshTracking(state: inout State) {
    state.prRefreshBatchCountsByRepositoryID.removeAll()
    state.prRefreshResultsByRepositoryID.removeAll()
    state.prRefreshNoPrBranchesByID.removeAll()
    state.prRefreshFailedBatchRepositoryIDs.removeAll()
    state.prRefreshUncheckedHostByRepositoryID.removeAll()
    state.prRefreshRemotePrioritiesByRepositoryID.removeAll()
    state.prRefreshResultPrioritiesByRepositoryID.removeAll()
  }

  private func recordAnsweredPullRequestRefresh(
    repositoryID: Repository.ID,
    worktreeIDs: [Worktree.ID],
    prsByBranch: [String: GithubPullRequest],
    confirmedNoPrBranches: Set<String>,
    state: inout State
  ) {
    let answered = worktreeIDs.compactMap { worktreeID -> (id: Worktree.ID, branch: String)? in
      guard let branch = state.worktree(for: worktreeID)?.name,
        prsByBranch[branch] != nil || confirmedNoPrBranches.contains(branch)
      else {
        return nil
      }
      return (worktreeID, branch)
    }
    guard !answered.isEmpty else {
      return
    }
    // The checkpoint reads the answer as GitHub gave it; the display may keep an earlier mergeability.
    let answeredAt = now
    for (worktreeID, branch) in answered {
      state.pullRequestRefreshCheckpointByWorktreeID[worktreeID] = PullRequestRefreshCadence.Checkpoint(
        branch: branch,
        pullRequest: prsByBranch[branch],
        answeredAt: answeredAt
      )
      state.sentPullRequestRefreshMarks[repositoryID]?.remove(worktreeID)
    }
  }

  private func consumePullRequestRefreshBatch(
    repositoryID: Repository.ID,
    state: inout State
  ) -> Bool {
    let remaining = (state.prRefreshBatchCountsByRepositoryID[repositoryID] ?? 1) - 1
    guard remaining > 0 else {
      state.prRefreshBatchCountsByRepositoryID.removeValue(forKey: repositoryID)
      return true
    }
    state.prRefreshBatchCountsByRepositoryID[repositoryID] = remaining
    return false
  }

  private func pullRequestsByWorktreeID(
    repository: Repository,
    worktreeIDs: [Worktree.ID],
    prsByBranch: [String: GithubPullRequest],
    confirmedNoPrBranches: Set<String>
  ) -> [Worktree.ID: GithubPullRequest?] {
    var prsByWorktreeID: [Worktree.ID: GithubPullRequest?] = [:]
    for worktreeID in worktreeIDs {
      guard let worktree = repository.worktrees[id: worktreeID] else { continue }
      if let pullRequest = prsByBranch[worktree.name] {
        prsByWorktreeID[worktreeID] = pullRequest
      } else if confirmedNoPrBranches.contains(worktree.name) {
        // All repos confirmed no PR for this branch — explicitly clear. A nil
        // literal through the subscript would remove the key instead of storing
        // an explicit nil, so downstream would never see the clear.
        prsByWorktreeID.updateValue(nil, forKey: worktreeID)
      }
      // Otherwise: unknown status (partial failure) — omit to preserve existing.
    }
    return prsByWorktreeID
  }

  func enqueueBatchedPullRequestRefresh(
    repositoryID: Repository.ID,
    repositoryLocation: RepositoryLocation,
    worktrees: [Worktree],
    branches: [String],
    detailBranches: [String] = []
  ) -> Effect<Action> {
    let worktreeIDs = worktrees.map(\.id)
    let coordinatorClient = pullRequestRefreshCoordinator
    let githubCLI = self.githubCLI
    let repositoryHost = self.repositoryHost
    return .run { send in
      let remoteInfos = await RepositoriesFeature.resolveGithubRemoteInfos(
        repositoryLocation: repositoryLocation,
        githubCLI: githubCLI,
        repositoryHost: repositoryHost
      )
      guard !remoteInfos.isEmpty else {
        // No GitHub remote configured for this repository — preserve existing PR
        // values rather than clearing them, which would cause a flicker during
        // refresh cycles.
        await send(.githubIntegration(.repositoryPullRequestRefreshCompleted(repositoryID)))
        return
      }
      @Shared(.repositorySettings(repositoryLocation)) var repositorySettings
      let remoteInfosByHost = Dictionary(grouping: remoteInfos, by: \.host)
      await send(
        .githubIntegration(
          .pullRequestRefreshBatchCountResolved(
            repositoryID: repositoryID,
            hosts: Set(remoteInfosByHost.keys),
            remotePriorities: Self.pullRequestRefreshRemotePriorities(remoteInfos)
          )
        )
      )
      for (host, hostRemoteInfos) in remoteInfosByHost {
        coordinatorClient.enqueue(
          PullRequestRefreshCoordinator.Request(
            repositoryID: repositoryID,
            host: host,
            repositories: hostRemoteInfos,
            accountOverride: repositorySettings.githubAccountOverride,
            branches: branches,
            worktreeIDs: worktreeIDs,
            detailBranches: detailBranches
          )
        )
      }
    }
  }

  nonisolated private static func displayPullRequest(
    _ pullRequest: GithubPullRequest?,
    for worktree: Worktree
  ) -> GithubPullRequest? {
    if worktree.isMain, pullRequest?.state.uppercased() == "MERGED" {
      return nil
    }
    return pullRequest
  }

  nonisolated private static func preservingMergeableState(
    _ pullRequest: GithubPullRequest?,
    previous: GithubPullRequest?
  ) -> GithubPullRequest? {
    guard var pullRequest else { return pullRequest }
    let newMergeable = pullRequest.mergeable?.uppercased()
    let previousMergeable = previous?.mergeable?.uppercased()
    let isUnknown = newMergeable == "UNKNOWN"
    let hasKnownPrevious = previousMergeable != nil && previousMergeable != "UNKNOWN"
    if isUnknown && hasKnownPrevious, let previous {
      pullRequest.mergeable = previous.mergeable
      pullRequest.mergeStateStatus = previous.mergeStateStatus
    }
    return pullRequest
  }

  nonisolated private static func pullRequestRefreshRemotePriorities(
    _ remoteInfos: [GithubRemoteInfo]
  ) -> [String: Int] {
    var priorities: [String: Int] = [:]
    for (index, remoteInfo) in remoteInfos.enumerated() {
      let key = pullRequestRefreshRemotePriorityKey(remoteInfo)
      if priorities[key] == nil {
        priorities[key] = index
      }
    }
    return priorities
  }

  nonisolated private static func pullRequestRefreshRemotePriorityKey(
    _ remoteInfo: GithubRemoteInfo
  ) -> String {
    [
      remoteInfo.host.lowercased(),
      remoteInfo.owner.lowercased(),
      remoteInfo.repo.lowercased(),
    ].joined(separator: "/")
  }

  nonisolated static func validWebURL(_ raw: String) -> URL? {
    guard let url = URL(string: raw),
      let scheme = url.scheme?.lowercased(),
      ["http", "https"].contains(scheme),
      url.host != nil
    else {
      return nil
    }
    return url
  }

  var githubIntegrationReducer: some ReducerOf<Self> {
    Reduce { state, action in
      guard case .githubIntegration(let action) = action else {
        return .none
      }
      return reduceGithubIntegration(state: &state, action: action)
    }
  }
}

extension GithubCLIClient {
  /// The latest run of `branchName` when it failed. Otherwise dismisses the
  /// progress toast and explains why.
  func latestFailedRun(
    remoteInfo: GithubRemoteInfo,
    branchName: String,
    accountOverride: GithubAccountOverride?,
    noFailureMessage: String,
    send: Send<RepositoriesFeature.Action>
  ) async throws -> GithubWorkflowRun? {
    guard let run = try await latestRun(remoteInfo, branchName, accountOverride) else {
      send(.dismissToast)
      send(
        .presentAlert(
          title: String(localized: "No workflow runs found"),
          message: String(localized: "Prowl could not find any workflow runs for this branch.")
        )
      )
      return nil
    }
    guard run.conclusion?.lowercased() == "failure" else {
      send(.dismissToast)
      send(.presentAlert(title: String(localized: "No failing workflow run"), message: noFailureMessage))
      return nil
    }
    return run
  }
}
