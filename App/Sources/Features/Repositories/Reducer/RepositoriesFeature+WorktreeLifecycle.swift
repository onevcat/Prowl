import ComposableArchitecture
import Foundation
import SwiftUI

extension RepositoriesFeature {
  // swiftlint:disable:next cyclomatic_complexity function_body_length
  func reduceWorktreeLifecycle(
    state: inout State,
    action: WorktreeLifecycleAction,
    expiry: ArchiveInspection? = nil
  ) -> Effect<Action> {
    switch action {
    case .requestArchiveWorktree(let worktreeID, let repositoryID):
      guard state.worktreeArchiveReadiness(worktreeID: worktreeID, repositoryID: repositoryID) == .ready,
        let repository = state.repositories[id: repositoryID],
        let worktree = repository.worktrees[id: worktreeID]
      else {
        return .none
      }
      if state.isWorktreeMerged(worktree) {
        return .send(.worktreeLifecycle(.archiveWorktreeConfirmed(worktree.id, repository.id)))
      }
      state.alert = AlertState {
        TextState(String(localized: "Archive worktree?"))
      } actions: {
        ButtonState(role: .destructive, action: .confirmArchiveWorktree(worktree.id, repository.id)) {
          TextState(String(localized: "Archive (⌘↩)"))
        }
        ButtonState(role: .cancel) {
          TextState(String(localized: "Cancel"))
        }
      } message: {
        TextState(archiveWorktreeAlertMessage(for: worktree.name))
      }
      return .none

    case .requestArchiveWorktrees(let targets):
      var validTargets: [ArchiveWorktreeTarget] = []
      var seenWorktreeIDs: Set<Worktree.ID> = []
      for target in targets {
        guard seenWorktreeIDs.insert(target.worktreeID).inserted,
          state.worktreeArchiveReadiness(worktreeID: target.worktreeID, repositoryID: target.repositoryID) == .ready
        else { continue }
        validTargets.append(target)
      }
      guard !validTargets.isEmpty else {
        return .none
      }
      if validTargets.count == 1, let target = validTargets.first {
        return .send(.worktreeLifecycle(.requestArchiveWorktree(target.worktreeID, target.repositoryID)))
      }
      let count = validTargets.count
      state.alert = AlertState {
        TextState(String(localized: "Archive \(count) worktrees?"))
      } actions: {
        ButtonState(role: .destructive, action: .confirmArchiveWorktrees(validTargets)) {
          TextState(String(localized: "Archive \(count) (⌘↩)"))
        }
        ButtonState(role: .cancel) {
          TextState(String(localized: "Cancel"))
        }
      } message: {
        TextState(archiveWorktreesAlertMessage())
      }
      return .none

    case .dismissMissionProtection:
      state.missionProtection = nil
      return .none

    case .requestCloseWorktreeMissions(let ids):
      do {
        state.missionProtection = try missionGuard.protection(for: ids)
        state.missionProtection?.isRequested = true
      } catch {
        state.missionProtection = MissionProtection(error: Self.missionCheckError(error))
      }
      return .none

    case .closeWorktreeMissions(let confirmed):
      guard state.missionProtection == confirmed else { return .none }
      let isSameTree = confirmed.trees.allSatisfy { state.worktree(for: $0.id) == $0 }
      guard confirmed.nextCleanups.isEmpty || isSameTree else {
        state.missionProtection = MissionProtection(
          error: String(
            localized: "A worktree changed while this window was open. Nothing was closed. Make a new request."))
        return .none
      }
      do {
        state.missionProtection = try missionGuard.close(
          confirmed, isTreeInUse: confirmed.worktreeIDs.contains(where: terminalClient.hasProtectedPanes))
      } catch {
        state.missionProtection = MissionProtection(
          error: String(localized: "Could not close the Missions. Check their status and try again."))
        return .none
      }
      guard state.missionProtection == nil else { return .none }
      // In this step, so no new Mission and no automatic cleanup can take the worktree first.
      return .merge(
        confirmed.nextCleanups.map { cleanup in
          let action: WorktreeLifecycleAction =
            switch cleanup {
            case .archive(let worktreeID, let repositoryID): .archiveWorktreeConfirmed(worktreeID, repositoryID)
            case .delete(let worktreeID, let repositoryID, let deleteBranch):
              .deleteWorktreeConfirmed(worktreeID, repositoryID, deleteBranch: deleteBranch)
            }
          return reduceWorktreeLifecycle(state: &state, action: action)
        })

    case .archiveWorktreeConfirmed(let worktreeID, let repositoryID, let automatic):
      guard !blocksCleanup(.archive(worktreeID, repositoryID), automatic: automatic, state: &state) else {
        return .none
      }
      return beginWorktreeArchive(
        worktreeID, repositoryID: repositoryID, isBackground: false, afterMerge: automatic, state: &state)

    case .archiveWorktreeInBackground(let requestID, let worktreeID, let repositoryID):
      state.awaitedBackgroundWorktreeArchiveIDs.insert(requestID)
      switch state.worktreeArchiveReadiness(worktreeID: worktreeID, repositoryID: repositoryID) {
      case .refused(let failure):
        state.recordBackgroundArchiveOutcome(.failed(failure, outputTail: []), requestID: requestID)
        return .none
      case .alreadyArchived:
        state.recordBackgroundArchiveOutcome(
          .archived(.init(alreadyArchived: true)), requestID: requestID)
        return .none
      case .ready:
        if let failure = missionGuard.archiveFailure(for: worktreeID) {
          state.recordBackgroundArchiveOutcome(.failed(failure, outputTail: []), requestID: requestID)
          return .none
        }
        state.backgroundWorktreeArchives[worktreeID] = BackgroundWorktreeArchive(requestID: requestID)
        return beginWorktreeArchive(worktreeID, repositoryID: repositoryID, isBackground: true, state: &state)
      }

    case .backgroundArchiveOutcomeConsumed(let requestID):
      state.awaitedBackgroundWorktreeArchiveIDs.remove(requestID)
      state.backgroundWorktreeArchiveOutcomes.removeValue(forKey: requestID)
      return .none

    case .archiveScriptProgressUpdated(let worktreeID, let progress):
      guard state.archivingWorktreeIDs.contains(worktreeID) else {
        return .none
      }
      state.archiveScriptProgressByWorktreeID[worktreeID] = progress
      return .none

    case .archiveScriptSucceeded(let worktreeID, let repositoryID, let identity):
      guard state.archivingWorktreeIDs.contains(worktreeID) else {
        // The worktree left its archive while the script ran; a caller that waits gets its end.
        state.endBackgroundArchive(of: worktreeID, with: .failed(.interrupted, outputTail: []))
        return .none
      }
      state.archiveScriptProgressByWorktreeID.removeValue(forKey: worktreeID)
      return .send(.worktreeLifecycle(.archiveWorktreeApply(worktreeID, repositoryID, identity: identity)))

    case .archiveScriptFailed(let worktreeID, let message, let exitCode):
      guard state.archivingWorktreeIDs.contains(worktreeID) else {
        state.endBackgroundArchive(of: worktreeID, with: .failed(.interrupted, outputTail: []))
        return .none
      }
      let outputTail = Array(
        (state.archiveScriptProgressByWorktreeID[worktreeID]?.outputLines ?? [])
          .suffix(WorktreeArchiveOutcome.outputTailLimit))
      state.archivingWorktreeIDs.remove(worktreeID)
      state.archiveScriptProgressByWorktreeID.removeValue(forKey: worktreeID)
      // An archive for a caller that waits reports to that caller, and shows no alert, also
      // when the caller left. The cleanup sheet keeps its own record.
      let isBackground = state.endBackgroundArchive(
        of: worktreeID, with: .failed(.scriptFailed(exitCode: exitCode), outputTail: outputTail))
      if state.recordMergedWorktreeCleanupOutcome(.failed(message), for: worktreeID) || isBackground {
        return .none
      }
      state.alert = messageAlert(title: String(localized: "Archive script failed"), message: message)
      return .none

    case .archiveWorktreeApply(let worktreeID, let repositoryID, let identity):
      guard identity == nil || state.archivingWorktreeIDs.contains(worktreeID) else { return .none }
      state.archivingWorktreeIDs.remove(worktreeID)
      // A background archive leaves the alert that the person sees as it is.
      let backgroundArchive = state.backgroundWorktreeArchives[worktreeID]
      guard let repository = state.repositories[id: repositoryID],
        let worktree = repository.worktrees[id: worktreeID]
      else {
        state.recordMergedWorktreeCleanupOutcome(.skipped, for: worktreeID)
        state.endBackgroundArchive(of: worktreeID, with: .failed(.worktreeNotFound, outputTail: []))
        return .none
      }
      if state.isWorktreeArchived(worktreeID) {
        if backgroundArchive == nil {
          state.alert = nil
        }
        state.recordMergedWorktreeCleanupOutcome(.skipped, for: worktreeID)
        state.endBackgroundArchive(
          of: worktreeID, with: .archived(.init(alreadyArchived: true)))
        return .none
      }
      let previousSelection = state.selectedWorktreeID
      let previousSelectedWorktree = state.worktree(for: previousSelection)
      let selectionWasRemoved = state.selectedWorktreeID == worktree.id
      let nextSelection =
        selectionWasRemoved
        ? nextWorktreeID(afterRemoving: worktree, in: repository, state: state)
        : nil
      var didUpdateWorktreeOrder = false
      let wasPinned = state.pinnedWorktreeIDs.contains(worktreeID)
      withAnimation {
        if backgroundArchive == nil {
          state.alert = nil
        }
        state.pinnedWorktreeIDs.removeAll { $0 == worktreeID }
        if var order = state.worktreeOrderByRepository[repositoryID] {
          order.removeAll { $0 == worktreeID }
          if order.isEmpty {
            state.worktreeOrderByRepository.removeValue(forKey: repositoryID)
          } else {
            state.worktreeOrderByRepository[repositoryID] = order
          }
          didUpdateWorktreeOrder = true
        }
        state.archivedWorktrees.append(
          ArchivedWorktree(id: worktreeID, archivedAt: now, identity: identity ?? .init(worktree)))
        state.recordMergedWorktreeCleanupOutcome(.archived, for: worktreeID)
        state.endBackgroundArchive(
          of: worktreeID,
          with: .archived(.init(skippedArchiveScript: backgroundArchive?.skippedArchiveScript ?? false)))
        if selectionWasRemoved {
          let nextWorktreeID = nextSelection ?? firstAvailableWorktreeID(in: repositoryID, state: state)
          state.selection = nextWorktreeID.map(SidebarSelection.worktree)
          state.selectedWorkspaceChildID = nil
        }
      }
      let archivedWorktrees = state.archivedWorktrees
      let repositories = state.repositories
      let selectedWorktree = state.worktree(for: state.selectedWorktreeID)
      let selectionChanged = selectionDidChange(
        previousSelectionID: previousSelection,
        previousSelectedWorktree: previousSelectedWorktree,
        selectedWorktreeID: state.selectedWorktreeID,
        selectedWorktree: selectedWorktree
      )
      var effects: [Effect<Action>] = [
        .send(.delegate(.repositoriesChanged(repositories))),
        saveArchivedWorktreesEffect(archivedWorktrees),
      ]
      if wasPinned {
        let pinnedWorktreeIDs = state.pinnedWorktreeIDs
        effects.append(
          .run { _ in
            await repositoryPersistence.savePinnedWorktreeIDs(pinnedWorktreeIDs)
          }
        )
      }
      if didUpdateWorktreeOrder {
        let worktreeOrderByRepository = state.worktreeOrderByRepository
        effects.append(
          .run { _ in
            await repositoryPersistence.saveWorktreeOrderByRepository(worktreeOrderByRepository)
          }
        )
      }
      if selectionChanged {
        effects.append(.send(.delegate(.selectedWorktreeChanged(selectedWorktree))))
      }
      return .merge(effects)

    case .unarchiveWorktree(let worktreeID):
      state.clearArchiveInspection(worktreeID)
      if !state.isWorktreeArchived(worktreeID) {
        return .none
      }
      withAnimation {
        state.archivedWorktrees.removeAll { $0.id == worktreeID }
      }
      let archivedWorktrees = state.archivedWorktrees
      let repositories = state.repositories
      return .merge(
        .send(.delegate(.repositoriesChanged(repositories))),
        saveArchivedWorktreesEffect(archivedWorktrees)
      )

    case .requestDeleteWorktree(let worktreeID, let repositoryID):
      if state.removingRepositoryIDs.contains(repositoryID) {
        return .none
      }
      guard let repository = state.repositories[id: repositoryID],
        let worktree = repository.worktrees[id: worktreeID]
      else {
        return .none
      }
      if state.isMainWorktree(worktree) {
        state.alert = messageAlert(
          title: String(localized: "Delete not allowed"),
          message: String(localized: "Deleting the main worktree is not allowed.")
        )
        return .none
      }
      if state.archivingWorktreeIDs.contains(worktree.id) {
        return .none
      }
      if state.deletingWorktreeIDs.contains(worktree.id) {
        return .none
      }
      state.deleteWorktreeConfirmation = makeDeleteWorktreeConfirmation(
        id: state.nextDeleteWorktreeConfirmationID,
        targets: [DeleteWorktreeTarget(worktreeID: worktree.id, repositoryID: repository.id)],
        state: state
      )
      state.nextDeleteWorktreeConfirmationID += 1
      return .none

    case .requestDeleteWorktrees(let targets):
      var validTargets: [DeleteWorktreeTarget] = []
      var seenWorktreeIDs: Set<Worktree.ID> = []
      for target in targets {
        guard seenWorktreeIDs.insert(target.worktreeID).inserted else { continue }
        if state.removingRepositoryIDs.contains(target.repositoryID) {
          continue
        }
        guard let repository = state.repositories[id: target.repositoryID],
          let worktree = repository.worktrees[id: target.worktreeID]
        else {
          continue
        }
        if state.isMainWorktree(worktree)
          || state.deletingWorktreeIDs.contains(worktree.id)
          || state.archivingWorktreeIDs.contains(worktree.id)
        {
          continue
        }
        validTargets.append(target)
      }
      guard !validTargets.isEmpty else {
        return .none
      }
      state.deleteWorktreeConfirmation = makeDeleteWorktreeConfirmation(
        id: state.nextDeleteWorktreeConfirmationID,
        targets: validTargets,
        state: state
      )
      state.nextDeleteWorktreeConfirmationID += 1
      return .none

    case .deleteWorktreePromptDeleteBranchChanged(let deleteBranch):
      state.deleteWorktreeConfirmation?.deleteBranch = deleteBranch
      return .none

    case .deleteWorktreePromptDismissed:
      state.deleteWorktreeConfirmation = nil
      return .none

    case .deleteWorktreePromptConfirmed:
      guard let confirmation = state.deleteWorktreeConfirmation else {
        return .none
      }
      state.deleteWorktreeConfirmation = nil
      state.$deleteBranchOnManualWorktreeDelete.withLock { $0 = confirmation.deleteBranch }
      return .merge(
        confirmation.targets.map { target in
          .send(
            .worktreeLifecycle(
              .deleteWorktreeConfirmed(
                target.worktreeID,
                target.repositoryID,
                deleteBranch: confirmation.deleteBranch
              ))
          )
        }
      )

    case .deleteWorktreeConfirmed(let worktreeID, let repositoryID, let deleteBranch, let automatic):
      guard
        !blocksCleanup(
          .delete(worktreeID, repositoryID, deleteBranch: deleteBranch), automatic: automatic,
          afterMerge: expiry == nil, state: &state)
      else { return .none }
      guard let repository = state.repositories[id: repositoryID],
        let worktree = repository.worktrees[id: worktreeID],
        !state.archivingWorktreeIDs.contains(worktreeID),
        !state.deletingWorktreeIDs.contains(worktreeID)
      else {
        state.recordMergedWorktreeCleanupOutcome(.skipped, for: worktreeID)
        return .none
      }
      state.alert = nil
      state.deletingWorktreeIDs.insert(worktree.id)
      let selectionWasRemoved = state.selectedWorktreeID == worktree.id
      let nextSelection =
        selectionWasRemoved
        ? nextWorktreeID(afterRemoving: worktree, in: repository, state: state)
        : nil
      let repositoryHost = repositoryHost
      return .run { send in
        do {
          try await repositoryHost.removeWorktree(worktree, deleteBranch: false)
          let forceDeleteBranchRequest: ForceDeleteBranchRequest?
          if deleteBranch {
            do {
              _ = try await repositoryHost.deleteLocalBranch(
                named: worktree.name, in: worktree.repositoryLocation, force: false)
              forceDeleteBranchRequest = nil
            } catch {
              forceDeleteBranchRequest = ForceDeleteBranchRequest(
                branchName: worktree.name,
                repositoryLocation: worktree.repositoryLocation,
                errorMessage: error.localizedDescription
              )
            }
          } else {
            forceDeleteBranchRequest = nil
          }
          await send(
            .worktreeLifecycle(
              .worktreeDeleted(
                worktree.id,
                repositoryID: repository.id,
                selectionWasRemoved: selectionWasRemoved,
                nextSelection: nextSelection,
                forceDeleteBranchRequest: forceDeleteBranchRequest
              )
            )
          )
        } catch {
          await send(
            .worktreeLifecycle(
              .deleteWorktreeFailed(error.localizedDescription, worktreeID: worktree.id, expiry: expiry)))
        }
      }

    case .worktreeDeleted(
      let worktreeID,
      let repositoryID,
      _,
      let nextSelection,
      let forceDeleteBranchRequest
    ):
      analyticsClient.capture("worktree_deleted", [String: Any]?.none)
      let previousSelection = state.selectedWorktreeID
      let previousSelectedWorktree = state.worktree(for: previousSelection)
      let wasPinned = state.pinnedWorktreeIDs.contains(worktreeID)
      var didUpdateWorktreeOrder = false
      let wasArchived = state.isWorktreeArchived(worktreeID)
      withAnimation(.easeOut(duration: 0.2)) {
        state.deletingWorktreeIDs.remove(worktreeID)
        state.archivingWorktreeIDs.remove(worktreeID)
        state.clearArchiveInspection(worktreeID)
        // The result of an archive script that still runs is dropped from here on.
        state.endBackgroundArchive(of: worktreeID, with: .failed(.interrupted, outputTail: []))
        state.pendingWorktrees.removeAll { $0.id == worktreeID }
        state.pendingSetupScriptWorktreeIDs.remove(worktreeID)
        state.pendingTerminalFocusWorktreeIDs.remove(worktreeID)
        state.archiveScriptProgressByWorktreeID.removeValue(forKey: worktreeID)
        state.worktreeInfoByID.removeValue(forKey: worktreeID)
        state.forgetPullRequestRefreshHistory(of: worktreeID)
        state.pinnedWorktreeIDs.removeAll { $0 == worktreeID }
        state.archivedWorktrees.removeAll { $0.id == worktreeID }
        state.$prowlCreatedWorktreeIDs.withLock {
          $0.removeAll { $0 == worktreeID }
        }
        if var order = state.worktreeOrderByRepository[repositoryID] {
          order.removeAll { $0 == worktreeID }
          if order.isEmpty {
            state.worktreeOrderByRepository.removeValue(forKey: repositoryID)
          } else {
            state.worktreeOrderByRepository[repositoryID] = order
          }
          didUpdateWorktreeOrder = true
        }
        _ = removeWorktree(worktreeID, repositoryID: repositoryID, state: &state)
        let selectionNeedsUpdate = state.selection == .worktree(worktreeID)
        if selectionNeedsUpdate {
          let nextWorktreeID = nextSelection ?? firstAvailableWorktreeID(in: repositoryID, state: state)
          state.selection = nextWorktreeID.map(SidebarSelection.worktree)
          state.selectedWorkspaceChildID = nil
        }
      }
      let repositories = state.repositories
      let selectedWorktree = state.worktree(for: state.selectedWorktreeID)
      let selectionChanged = selectionDidChange(
        previousSelectionID: previousSelection,
        previousSelectedWorktree: previousSelectedWorktree,
        selectedWorktreeID: state.selectedWorktreeID,
        selectedWorktree: selectedWorktree
      )
      var immediateEffects: [Effect<Action>] = [
        .send(.delegate(.repositoriesChanged(repositories)))
      ]
      if selectionChanged {
        immediateEffects.append(.send(.delegate(.selectedWorktreeChanged(selectedWorktree))))
      }
      var followupEffects: [Effect<Action>] = [reloadAfterLastDelete(state: state)]
      if wasPinned {
        let pinnedWorktreeIDs = state.pinnedWorktreeIDs
        followupEffects.append(
          .run { _ in
            await repositoryPersistence.savePinnedWorktreeIDs(pinnedWorktreeIDs)
          }
        )
      }
      if wasArchived {
        let archivedWorktrees = state.archivedWorktrees
        followupEffects.append(
          saveArchivedWorktreesEffect(archivedWorktrees)
        )
      }
      if didUpdateWorktreeOrder {
        let worktreeOrderByRepository = state.worktreeOrderByRepository
        followupEffects.append(
          .run { _ in
            await repositoryPersistence.saveWorktreeOrderByRepository(worktreeOrderByRepository)
          }
        )
      }
      // The cleanup sheet reports a kept branch; asking to force delete each one would stack alerts.
      let isCleanupTracked = state.recordMergedWorktreeCleanupOutcome(
        forceDeleteBranchRequest == nil ? .deleted : .deletedKeepingBranch,
        for: worktreeID
      )
      if let forceDeleteBranchRequest, !isCleanupTracked {
        state.pendingForceDeleteBranchRequests.append(forceDeleteBranchRequest)
        presentNextForceDeleteBranchAlert(state: &state)
      }
      return .concatenate(
        cancelLoadFromBeforeDelete(state: state),
        .merge(immediateEffects),
        .merge(followupEffects)
      )

    case .deleteWorktreeFailed(let message, let worktreeID, let failedExpiry):
      state.deletingWorktreeIDs.remove(worktreeID)
      // The reload below can immediately return the same expired checkout.
      if let failedExpiry, state.archivedAutoDeletePeriod == failedExpiry.period,
        state.archivedWorktrees.contains(failedExpiry.archive)
      {
        state.keepArchive(worktreeID, reason: .deletionFailed, now: now)
      }
      let reloadEffect = reloadAfterLastDelete(state: state)
      if state.recordMergedWorktreeCleanupOutcome(.failed(message), for: worktreeID) {
        return reloadEffect
      }
      state.alert = messageAlert(title: String(localized: "Unable to delete worktree"), message: message)
      return reloadEffect

    case .forceDeleteBranchConfirmed(let request):
      state.alert = nil
      removePendingForceDeleteBranchRequest(request, state: &state)
      presentNextForceDeleteBranchAlert(state: &state)
      let repositoryHost = repositoryHost
      return .run { send in
        do {
          _ = try await repositoryHost.deleteLocalBranch(
            named: request.branchName, in: request.repositoryLocation, force: true)
        } catch {
          await send(.worktreeLifecycle(.forceDeleteBranchFailed(error.localizedDescription)))
        }
      }

    case .forceDeleteBranchFailed(let message):
      state.alert = messageAlert(title: String(localized: "Unable to delete branch"), message: message)
      return .none
    }
  }

  /// A load that started before a delete can still list the worktree and would put its row back.
  /// The reload after the last delete replaces the cancelled load. An open must not be cancelled:
  /// it has not saved its folders yet.
  private func cancelLoadFromBeforeDelete(state: State) -> Effect<Action> {
    state.isOpeningRepositories ? .none : .cancel(id: CancelID.load)
  }

  /// Reloads when no delete is in flight. A reload reads every repository, so a batch delete must
  /// not start one for each worktree. A failed delete can be the last result of a batch.
  /// During an open, the action only asks for a reload after it, so each delete can send it.
  private func reloadAfterLastDelete(state: State) -> Effect<Action> {
    guard state.deletingWorktreeIDs.isEmpty || state.isOpeningRepositories, !state.repositories.isEmpty
    else { return .none }
    return .send(.reloadRepositories(animated: true))
  }

  var worktreeLifecycleReducer: some ReducerOf<Self> {
    Reduce { state, action in
      guard case .worktreeLifecycle(let action) = action else {
        return .none
      }
      return reduceWorktreeLifecycle(state: &state, action: action)
    }
  }
}

private func archiveWorktreeAlertMessage(for name: String) -> String {
  let shortcut = AppShortcuts.archivedWorktrees.display
  return String(localized: "Find \(name) later in Menu Bar > Worktrees > Archived Worktrees (\(shortcut)).")
}

private func archiveWorktreesAlertMessage() -> String {
  let shortcut = AppShortcuts.archivedWorktrees.display
  return String(localized: "Find them later in Menu Bar > Worktrees > Archived Worktrees (\(shortcut)).")
}

private func makeDeleteWorktreeConfirmation(
  id: Int,
  targets: [RepositoriesFeature.DeleteWorktreeTarget],
  state: RepositoriesFeature.State
) -> DeleteWorktreeConfirmation {
  let count = targets.count
  let defaultDeleteBranch = state.deleteBranchOnManualWorktreeDelete
  if count == 1,
    let target = targets.first,
    let worktree = state.repositories[id: target.repositoryID]?.worktrees[id: target.worktreeID]
  {
    return DeleteWorktreeConfirmation(
      id: id,
      title: String(localized: "Delete worktree?"),
      message: String(localized: "Delete \(worktree.name)? The worktree directory will be removed."),
      targets: targets,
      deleteBranch: defaultDeleteBranch
    )
  }
  return DeleteWorktreeConfirmation(
    id: id,
    title: String(localized: "Delete \(count) worktrees?"),
    message: String(localized: "Delete \(count) worktrees? Their worktree directories will be removed."),
    targets: targets,
    deleteBranch: defaultDeleteBranch
  )
}

private func forceDeleteBranchAlert(_ request: ForceDeleteBranchRequest) -> AlertState<RepositoriesFeature.Alert> {
  AlertState {
    TextState(String(localized: "Force delete branch?"))
  } actions: {
    ButtonState(role: .destructive, action: .confirmForceDeleteBranch(request)) {
      TextState(String(localized: "Force Delete"))
    }
    ButtonState(role: .cancel) {
      TextState(String(localized: "Keep Branch"))
    }
  } message: {
    TextState(
      String(
        localized: """
          The worktree was deleted, but \(request.branchName) could not be deleted safely.

          \(request.errorMessage)
          """
      )
    )
  }
}

func presentNextForceDeleteBranchAlert(state: inout RepositoriesFeature.State) {
  guard state.alert == nil, let request = state.pendingForceDeleteBranchRequests.first else {
    return
  }
  state.alert = forceDeleteBranchAlert(request)
}

func dismissCurrentForceDeleteBranchRequest(state: inout RepositoriesFeature.State) {
  guard let request = currentForceDeleteBranchRequest(from: state.alert) else {
    state.alert = nil
    return
  }
  state.alert = nil
  removePendingForceDeleteBranchRequest(request, state: &state)
  presentNextForceDeleteBranchAlert(state: &state)
}

private func removePendingForceDeleteBranchRequest(
  _ request: ForceDeleteBranchRequest,
  state: inout RepositoriesFeature.State
) {
  state.pendingForceDeleteBranchRequests.removeAll { $0 == request }
}

private func currentForceDeleteBranchRequest(
  from alert: AlertState<RepositoriesFeature.Alert>?
) -> ForceDeleteBranchRequest? {
  guard let alert else { return nil }
  for button in alert.buttons {
    if case .confirmForceDeleteBranch(let request)? = button.action.action {
      return request
    }
  }
  return nil
}

extension RepositoriesFeature {
  /// Starts the archive of a worktree: the archive script when the repository has one, then
  /// `archiveWorktreeApply`. An archive that the person confirmed closes the alert and, for a
  /// remote worktree, shows a toast. A background archive does neither.
  func beginWorktreeArchive(
    _ worktreeID: Worktree.ID,
    repositoryID: Repository.ID,
    isBackground: Bool,
    afterMerge: Bool = false, verifiedHead: String? = nil,
    state: inout State
  ) -> Effect<Action> {
    guard let repository = state.repositories[id: repositoryID],
      let worktree = repository.worktrees[id: worktreeID]
    else {
      state.recordMergedWorktreeCleanupOutcome(.skipped, for: worktreeID)
      if isBackground {
        state.endBackgroundArchive(of: worktreeID, with: .failed(.worktreeNotFound, outputTail: []))
      }
      return .none
    }
    if state.isWorktreeArchived(worktreeID) || state.archivingWorktreeIDs.contains(worktreeID)
      || state.deletingWorktreeIDs.contains(worktreeID)
    {
      // A background archive starts only when `worktreeArchiveReadiness` is ready, so it
      // does not come here. The owner of an archive that runs stays as it is.
      if !isBackground {
        state.alert = nil
      }
      state.recordMergedWorktreeCleanupOutcome(.skipped, for: worktreeID)
      return .none
    }
    if !isBackground {
      state.alert = nil
    }
    state.archivingWorktreeIDs.insert(worktreeID)
    // Capture before an archive script can change the checkout or a refresh replaces the PR.
    let merged = afterMerge ? state.worktreeInfoByID[worktreeID]?.pullRequest : nil
    @Shared(.repositorySettings(worktree.repositoryLocation)) var repositorySettings
    let script = repositorySettings.archiveScript
    let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
    if let reason = worktree.availability(of: .archiveScript).unavailableReason {
      repositoriesLogger.info("Archiving \(worktreeID) without its archive script: \(reason.message)")
      guard !isBackground else {
        // A caller that waits gets a warning in place of the toast, and only when the
        // repository has a script that did not run.
        state.backgroundWorktreeArchives[worktreeID]?.skippedArchiveScript = !trimmed.isEmpty
        return .send(.worktreeLifecycle(.archiveWorktreeApply(worktreeID, repositoryID)))
      }
      return .merge(
        .send(.showToast(.warning(reason.message))),
        .send(.worktreeLifecycle(.archiveWorktreeApply(worktreeID, repositoryID)))
      )
    }
    // The archive script is available only for a local worktree (checked above).
    guard let worktreeDirectory = worktree.localURL else {
      return .send(.worktreeLifecycle(.archiveWorktreeApply(worktreeID, repositoryID)))
    }
    let commandText = archiveScriptCommand(script)
    if !trimmed.isEmpty {
      state.archiveScriptProgressByWorktreeID[worktreeID] = ArchiveScriptProgress(
        titleText: String(localized: "Running archive script"),
        detailText: String(localized: "Preparing archive script"),
        commandText: commandText
      )
    }
    let shellClient = self.shellClient
    let scriptWithEnv = worktree.scriptEnvironmentExportPrefix + script
    return .run { [gitClient] send in
      let revision = await gitClient.archiveRevision(worktree)
      try Task.checkCancellation()
      let identity = ArchivedWorktree.Identity(worktree, revision: revision, merged: merged, verifiedHead: verifiedHead)
      if trimmed.isEmpty {
        await send(.worktreeLifecycle(.archiveWorktreeApply(worktreeID, repositoryID, identity: identity)))
        return
      }
      let envURL = URL(fileURLWithPath: "/usr/bin/env")
      var progress = ArchiveScriptProgress(
        titleText: String(localized: "Running archive script"),
        detailText: String(localized: "Running archive script"),
        commandText: commandText
      )
      do {
        for try await event in shellClient.runLoginStream(
          envURL,
          ["bash", "-lc", scriptWithEnv],
          worktreeDirectory,
          log: false
        ) {
          switch event {
          case .line(let line):
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            progress.appendOutputLine(text, maxLines: archiveScriptProgressLineLimit)
            await send(.worktreeLifecycle(.archiveScriptProgressUpdated(worktreeID: worktreeID, progress: progress)))
          case .finished:
            let success = WorktreeLifecycleAction.archiveScriptSucceeded(
              worktreeID: worktreeID, repositoryID: repositoryID, identity: identity)
            await send(.worktreeLifecycle(success))
          }
        }
      } catch {
        await send(
          .worktreeLifecycle(
            .archiveScriptFailed(
              worktreeID: worktreeID,
              message: error.localizedDescription,
              exitCode: (error as? ShellClientError)?.exitCode
            )
          )
        )
      }
    }
    .cancellable(id: CancelID.archiveScript(worktreeID), cancelInFlight: true)
  }
}

extension RepositoriesFeature {
  /// Saves the archived list. Each save writes the whole list from its own effect, so a newer
  /// save cancels an older one. The effect runs on the main actor and checks the cancel just
  /// before the write, so an older list never lands after a newer one.
  func saveArchivedWorktreesEffect(_ archivedWorktrees: [ArchivedWorktree]) -> Effect<Action> {
    let repositoryPersistence = self.repositoryPersistence
    return .run { @MainActor _ in
      try Task.checkCancellation()
      await repositoryPersistence.saveArchivedWorktrees(archivedWorktrees)
    }
    .cancellable(id: CancelID.archivedWorktreesSave, cancelInFlight: true)
  }
}

extension RepositoriesFeature.State {
  /// Whether an archive of the worktree can start now. The CLI handler, the reducer, and the
  /// archive requests of the app use this one rule.
  func worktreeArchiveReadiness(worktreeID: Worktree.ID, repositoryID: Repository.ID) -> WorktreeArchiveReadiness {
    guard let repository = repositories[id: repositoryID] else { return .refused(.worktreeNotFound) }
    if removingRepositoryIDs.contains(repositoryID) { return .refused(.repositoryBeingRemoved) }
    guard repository.capabilities.supportsWorktrees else { return .refused(.notGitRepository) }
    guard let worktree = repository.worktrees[id: worktreeID] else { return .refused(.worktreeNotFound) }
    if isMainWorktree(worktree) { return .refused(.mainWorktree) }
    if deletingWorktreeIDs.contains(worktreeID) { return .refused(.deleting) }
    if isAwaitedBackgroundCreation(worktree) { return .refused(.creating) }
    if archivingWorktreeIDs.contains(worktreeID) { return .refused(.archiving) }
    return isWorktreeArchived(worktreeID) ? .alreadyArchived : .ready
  }

  /// Whether a background creation made the worktree, and its caller still waits: for the
  /// load or for the first tab, which runs the setup script. An archive then would close
  /// that tab, or take the worktree away from the creation before it answers.
  private func isAwaitedBackgroundCreation(_ worktree: Worktree) -> Bool {
    backgroundWorktreeCreationOutcomes.values.contains { outcome in
      guard case .created(let created) = outcome else { return false }
      return created.worktree.id == worktree.id
        || RepositoriesFeature.isSameDestination(created.worktree.location, worktree.location)
    }
  }

  /// Keeps the outcome for its caller. A caller that gave up does not take it, so it is not
  /// kept.
  mutating func recordBackgroundArchiveOutcome(_ outcome: WorktreeArchiveOutcome, requestID: UUID) {
    guard awaitedBackgroundWorktreeArchiveIDs.contains(requestID) else { return }
    backgroundWorktreeArchiveOutcomes[requestID] = outcome
  }

  /// Ends the background archive of the worktree, when a background request owns its
  /// archive, and reports whether one did. Each path that ends an archive calls this, so a
  /// caller that waits always gets an outcome.
  @discardableResult
  mutating func endBackgroundArchive(of worktreeID: Worktree.ID, with outcome: WorktreeArchiveOutcome) -> Bool {
    guard let archive = backgroundWorktreeArchives.removeValue(forKey: worktreeID) else { return false }
    recordBackgroundArchiveOutcome(outcome, requestID: archive.requestID)
    return true
  }
}
