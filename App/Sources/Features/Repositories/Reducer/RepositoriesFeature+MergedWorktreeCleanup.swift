import ComposableArchitecture
import Foundation
import IdentifiedCollections

/// A repository header offers the cleanup only when it shows more worktrees than this.
let mergedWorktreeCleanupThreshold = 5

/// How many removal-risk checks run at the same time. Each check runs a few git commands per
/// submodule, and a repository can have dozens of worktrees.
nonisolated let mergedWorktreeRemovalCheckWidth = 4

/// The sheet that archives or deletes worktrees of one repository in a batch. The sheet lists
/// every worktree except the main one, checks each one for work that only it holds, selects the
/// ones that are safe to remove, and then shows what happened to each selected worktree.
struct MergedWorktreeCleanup: Equatable {
  enum Operation: Equatable, Sendable {
    case archive
    case delete
  }

  enum Phase: Equatable {
    case selecting
    case running(Operation)
    case finished(Operation)
  }

  enum Outcome: Equatable {
    case archived
    case deleted
    /// The worktree was deleted, but `git branch -d` did not delete its branch.
    case deletedKeepingBranch
    case failed(String)
    /// The worktree changed before the operation reached it, for example another flow removed it.
    case skipped
  }

  enum RemovalCheck: Equatable {
    case running
    case finished([GitRemovalRisk])
    /// The check cannot run on the worktree's host, so the merged pull request state decides.
    case unavailable
  }

  struct Item: Equatable, Identifiable {
    let id: Worktree.ID
    let name: String
    let path: String
    let pullRequestReference: String?
    let pullRequestState: String?
    let isMerged: Bool
    let isPinned: Bool
    let lineChanges: LineChangeBadgePresentation?
    var removalCheck: RemovalCheck
    var isSelected: Bool
    var outcome: Outcome?

    /// Nothing exists only in this worktree, and the user did not pin it to keep it.
    var isSafeToRemove: Bool {
      guard !isPinned else { return false }
      switch removalCheck {
      case .running: return false
      case .finished(let risks): return risks.isEmpty
      case .unavailable: return isMerged && lineChanges == nil
      }
    }

    /// True when a delete loses work that exists only in this worktree.
    var holdsLocalWork: Bool {
      switch removalCheck {
      case .running: false
      case .finished(let risks): !risks.isEmpty
      case .unavailable: lineChanges != nil
      }
    }
  }

  let repositoryID: Repository.ID
  let repositoryName: String
  var items: IdentifiedArrayOf<Item>
  var deleteBranch: Bool
  var phase: Phase = .selecting
  /// True while the sheet asks the user to confirm the delete of the selected worktrees.
  var isConfirmingDelete = false

  var selectedItems: [Item] { items.filter(\.isSelected) }
  var safeItemCount: Int { items.count(where: \.isSafeToRemove) }
  var isCheckingRemovalRisks: Bool { items.contains { $0.removalCheck == .running } }
  var isComplete: Bool { selectedItems.allSatisfy { $0.outcome != nil } }
}

extension RepositoriesFeature {
  @CasePathable
  enum MergedWorktreeCleanupAction: Equatable {
    case requested(Repository.ID)
    case itemSelectionChanged(Worktree.ID, Bool)
    /// Nil when the check cannot run on the worktree's host.
    case removalRisksChecked(Worktree.ID, [GitRemovalRisk]?)
    case deleteBranchChanged(Bool)
    case archiveSelected
    case deleteSelected
    case deleteConfirmed
    case deleteCancelled
    case dismissed
  }

  func reduceMergedWorktreeCleanup(
    state: inout State,
    action: MergedWorktreeCleanupAction
  ) -> Effect<Action> {
    switch action {
    case .requested(let repositoryID):
      return openMergedWorktreeCleanup(repositoryID, state: &state)

    case .itemSelectionChanged(let worktreeID, let isSelected):
      guard state.mergedWorktreeCleanup?.phase == .selecting,
        state.mergedWorktreeCleanup?.items[id: worktreeID]?.removalCheck != .running
      else {
        return .none
      }
      state.mergedWorktreeCleanup?.items[id: worktreeID]?.isSelected = isSelected
      return .none

    case .removalRisksChecked(let worktreeID, let risks):
      guard state.mergedWorktreeCleanup?.phase == .selecting,
        var item = state.mergedWorktreeCleanup?.items[id: worktreeID],
        item.removalCheck == .running
      else {
        return .none
      }
      item.removalCheck = risks.map(MergedWorktreeCleanup.RemovalCheck.finished) ?? .unavailable
      item.isSelected = item.isSafeToRemove
      state.mergedWorktreeCleanup?.items[id: worktreeID] = item
      return .none

    case .deleteBranchChanged(let deleteBranch):
      guard state.mergedWorktreeCleanup?.phase == .selecting else { return .none }
      state.mergedWorktreeCleanup?.deleteBranch = deleteBranch
      return .none

    case .archiveSelected:
      return startMergedWorktreeCleanup(.archive, state: &state)

    case .deleteSelected:
      guard let cleanup = state.mergedWorktreeCleanup,
        cleanup.phase == .selecting,
        !cleanup.isCheckingRemovalRisks,
        !cleanup.selectedItems.isEmpty
      else {
        return .none
      }
      state.mergedWorktreeCleanup?.isConfirmingDelete = true
      return .none

    case .deleteConfirmed:
      guard let cleanup = state.mergedWorktreeCleanup, cleanup.isConfirmingDelete else {
        return .none
      }
      state.mergedWorktreeCleanup?.isConfirmingDelete = false
      state.$deleteBranchOnManualWorktreeDelete.withLock { $0 = cleanup.deleteBranch }
      return startMergedWorktreeCleanup(.delete, state: &state)

    case .deleteCancelled:
      state.mergedWorktreeCleanup?.isConfirmingDelete = false
      return .none

    case .dismissed:
      // Operations in flight continue; their results then go to the usual alerts.
      state.mergedWorktreeCleanup = nil
      return .cancel(id: CancelID.mergedWorktreeRemovalCheck)
    }
  }

  /// Opens the sheet and starts the removal check of every listed worktree.
  private func openMergedWorktreeCleanup(_ repositoryID: Repository.ID, state: inout State) -> Effect<Action> {
    guard state.mergedWorktreeCleanup == nil,
      !state.removingRepositoryIDs.contains(repositoryID),
      let repository = state.repositories[id: repositoryID],
      repository.capabilities.supportsWorktrees
    else {
      return .none
    }
    let cleanup = makeMergedWorktreeCleanup(for: repository, state: state)
    state.mergedWorktreeCleanup = cleanup
    let targets = cleanup.items.compactMap { item -> RemovalRiskTarget? in
      guard let worktree = repository.worktrees[id: item.id] else { return nil }
      let pullRequest = state.worktreeInfoByID[item.id]?.pullRequest
      return RemovalRiskTarget(
        id: item.id,
        location: worktree.location,
        mergedPullRequestHead: item.isMerged ? pullRequest?.headRefOid : nil
      )
    }
    let repositoryHost = repositoryHost
    let repositoryLocation = repository.location
    return .run { send in
      await checkRemovalRisks(targets, in: repositoryLocation, host: repositoryHost) { id, risks in
        await send(.mergedWorktreeCleanup(.removalRisksChecked(id, risks)))
      }
    }
    .cancellable(id: CancelID.mergedWorktreeRemovalCheck, cancelInFlight: true)
  }

  private func startMergedWorktreeCleanup(
    _ operation: MergedWorktreeCleanup.Operation,
    state: inout State
  ) -> Effect<Action> {
    guard var cleanup = state.mergedWorktreeCleanup,
      cleanup.phase == .selecting,
      !cleanup.isCheckingRemovalRisks,
      !cleanup.selectedItems.isEmpty
    else {
      return .none
    }
    cleanup.phase = .running(operation)
    let repositoryID = cleanup.repositoryID
    var effects: [Effect<Action>] = []
    for item in cleanup.selectedItems {
      guard let worktree = state.repositories[id: repositoryID]?.worktrees[id: item.id],
        !state.isMainWorktree(worktree),
        !state.deletingWorktreeIDs.contains(worktree.id),
        !state.archivingWorktreeIDs.contains(worktree.id),
        !(operation == .archive && state.isWorktreeArchived(worktree.id))
      else {
        cleanup.items[id: item.id]?.outcome = .skipped
        continue
      }
      switch operation {
      case .archive:
        effects.append(.send(.worktreeLifecycle(.archiveWorktreeConfirmed(worktree.id, repositoryID))))
      case .delete:
        effects.append(
          .send(
            .worktreeLifecycle(
              .deleteWorktreeConfirmed(worktree.id, repositoryID, deleteBranch: cleanup.deleteBranch)
            )
          )
        )
      }
    }
    if cleanup.isComplete {
      cleanup.phase = .finished(operation)
    }
    state.mergedWorktreeCleanup = cleanup
    return .merge(effects)
  }

  var mergedWorktreeCleanupReducer: some ReducerOf<Self> {
    Reduce { state, action in
      guard case .mergedWorktreeCleanup(let action) = action else {
        return .none
      }
      return reduceMergedWorktreeCleanup(state: &state, action: action)
    }
  }
}

extension RepositoriesFeature.State {
  /// The worktrees that the sidebar shows for a repository, without the main worktree.
  func mergedWorktreeCleanupCandidates(in repository: Repository) -> [Worktree] {
    orderedPinnedWorktrees(in: repository) + orderedUnpinnedWorktrees(in: repository)
  }

  func offersMergedWorktreeCleanup(for repository: Repository) -> Bool {
    guard repository.capabilities.supportsWorktrees else { return false }
    let archived = archivedWorktreeIDSet
    return repository.worktrees.count(where: { !archived.contains($0.id) }) > mergedWorktreeCleanupThreshold
  }

  /// Records what an archive or delete did to a worktree of the running cleanup. Returns true when
  /// the cleanup tracks the worktree: the caller then leaves the report to the cleanup sheet and
  /// shows no alert.
  @discardableResult
  mutating func recordMergedWorktreeCleanupOutcome(
    _ outcome: MergedWorktreeCleanup.Outcome,
    for worktreeID: Worktree.ID
  ) -> Bool {
    guard var cleanup = mergedWorktreeCleanup,
      case .running(let operation) = cleanup.phase,
      let item = cleanup.items[id: worktreeID],
      item.isSelected,
      item.outcome == nil
    else {
      return false
    }
    cleanup.items[id: worktreeID]?.outcome = outcome
    if cleanup.isComplete {
      cleanup.phase = .finished(operation)
    }
    mergedWorktreeCleanup = cleanup
    return true
  }
}

private func makeMergedWorktreeCleanup(
  for repository: Repository,
  state: RepositoriesFeature.State
) -> MergedWorktreeCleanup {
  let items = state.mergedWorktreeCleanupCandidates(in: repository)
    .filter { !state.deletingWorktreeIDs.contains($0.id) && !state.archivingWorktreeIDs.contains($0.id) }
    .map { worktree in
      let info = state.worktreeInfoByID[worktree.id]
      let lineChanges: LineChangeBadgePresentation? =
        if let added = info?.addedLines, let removed = info?.removedLines {
          LineChangeBadgePresentation(
            addedLines: added,
            removedLines: removed,
            skippedUntrackedFileCount: info?.skippedUntrackedFileCount ?? 0
          )
        } else {
          nil
        }
      // Nothing is selected until its removal check finishes.
      return MergedWorktreeCleanup.Item(
        id: worktree.id,
        name: worktree.name,
        path: worktree.location.displayPath,
        pullRequestReference: info?.pullRequest?.reference,
        pullRequestState: info?.pullRequest?.state.uppercased(),
        isMerged: state.isWorktreeMerged(worktree),
        isPinned: state.isWorktreePinned(worktree),
        lineChanges: lineChanges,
        removalCheck: .running,
        isSelected: false
      )
    }
  return MergedWorktreeCleanup(
    repositoryID: repository.id,
    repositoryName: state.repositoryCustomTitles[repository.id] ?? repository.name,
    items: IdentifiedArray(uniqueElements: items),
    deleteBranch: state.deleteBranchOnManualWorktreeDelete
  )
}

private nonisolated struct RemovalRiskTarget: Sendable {
  let id: Worktree.ID
  let location: RepositoryLocation
  let mergedPullRequestHead: String?
}

private nonisolated let mergedWorktreeCleanupLogger = ProwlLogger("MergedWorktreeCleanup")

/// Checks every target and reports each result. The worktrees of a repository share its remote
/// refs, so a worktree with unpushed commits is checked again after one fetch of all remotes:
/// stale refs then do not hide commits that a remote already has.
private nonisolated func checkRemovalRisks(
  _ targets: [RemovalRiskTarget],
  in repository: RepositoryLocation,
  host: RepositoryHost,
  report: @escaping @Sendable (Worktree.ID, [GitRemovalRisk]?) async -> Void
) async {
  let unpushed = await checkRemovalRisks(targets, host: host) { target, risks in
    let hasUnpushedCommits =
      risks?.contains { risk in
        if risk.submodulePath == nil, case .unpushedCommits = risk.kind { true } else { false }
      } ?? false
    guard !hasUnpushedCommits else { return false }
    await report(target.id, risks)
    return true
  }
  // A closed sheet cancels the check: it then needs no fetch and no second pass.
  guard !unpushed.isEmpty, !Task.isCancelled else { return }
  do {
    try await host.fetchAllRemotes(in: repository)
  } catch {
    // The second check then reports the same unpushed commits, which keeps the worktrees unselected.
    mergedWorktreeCleanupLogger.warning("Fetch before the removal check failed", error: error)
  }
  _ = await checkRemovalRisks(unpushed, host: host) { target, risks in
    await report(target.id, risks)
    return true
  }
}

/// Runs the checks with `mergedWorktreeRemovalCheckWidth` at a time, and returns the targets
/// whose result `handle` did not take.
private nonisolated func checkRemovalRisks(
  _ targets: [RemovalRiskTarget],
  host: RepositoryHost,
  handle: @escaping @Sendable (RemovalRiskTarget, [GitRemovalRisk]?) async -> Bool
) async -> [RemovalRiskTarget] {
  await withTaskGroup(of: (RemovalRiskTarget, [GitRemovalRisk]?).self) { group in
    var pending = targets.makeIterator()
    func addNext() {
      guard !Task.isCancelled, let target = pending.next() else { return }
      group.addTask {
        (target, await host.removalRisks(in: target.location, mergedPullRequestHead: target.mergedPullRequestHead))
      }
    }
    for _ in 0..<mergedWorktreeRemovalCheckWidth { addNext() }
    var untaken: [RemovalRiskTarget] = []
    for await (target, risks) in group {
      addNext()
      if await !handle(target, risks) {
        untaken.append(target)
      }
    }
    return untaken
  }
}
