import ComposableArchitecture
import Foundation
import IdentifiedCollections

/// A repository header offers the cleanup only when it shows more worktrees than this.
let mergedWorktreeCleanupThreshold = 5

/// The sheet that archives or deletes worktrees of one repository in a batch. The sheet lists
/// every worktree except the main one, selects the ones that are safe to remove, and then shows
/// what happened to each selected worktree.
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

  struct Item: Equatable, Identifiable {
    let id: Worktree.ID
    let name: String
    let path: String
    let pullRequestNumber: Int?
    let pullRequestState: String?
    let isMerged: Bool
    let isPinned: Bool
    let lineChanges: LineChangeBadgePresentation?
    var isSelected: Bool
    var outcome: Outcome?

    var hasUncommittedChanges: Bool { lineChanges != nil }
  }

  let repositoryID: Repository.ID
  let repositoryName: String
  var items: IdentifiedArrayOf<Item>
  var deleteBranch: Bool
  var phase: Phase = .selecting
  /// True while the sheet asks the user to confirm the delete of the selected worktrees.
  var isConfirmingDelete = false

  var selectedItems: [Item] { items.filter(\.isSelected) }
  var mergedItemCount: Int { items.count(where: \.isMerged) }
  var isComplete: Bool { selectedItems.allSatisfy { $0.outcome != nil } }
}

extension RepositoriesFeature {
  @CasePathable
  enum MergedWorktreeCleanupAction: Equatable {
    case requested(Repository.ID)
    case itemSelectionChanged(Worktree.ID, Bool)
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
      guard state.mergedWorktreeCleanup == nil,
        !state.removingRepositoryIDs.contains(repositoryID),
        let repository = state.repositories[id: repositoryID],
        repository.capabilities.supportsWorktrees
      else {
        return .none
      }
      state.mergedWorktreeCleanup = makeMergedWorktreeCleanup(for: repository, state: state)
      return .none

    case .itemSelectionChanged(let worktreeID, let isSelected):
      guard state.mergedWorktreeCleanup?.phase == .selecting else { return .none }
      state.mergedWorktreeCleanup?.items[id: worktreeID]?.isSelected = isSelected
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
      return .none
    }
  }

  private func startMergedWorktreeCleanup(
    _ operation: MergedWorktreeCleanup.Operation,
    state: inout State
  ) -> Effect<Action> {
    guard var cleanup = state.mergedWorktreeCleanup,
      cleanup.phase == .selecting,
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
      let isMerged = state.isWorktreeMerged(worktree)
      let isPinned = state.isWorktreePinned(worktree)
      // `git worktree remove --force` discards uncommitted changes, and a pin says the user
      // keeps the worktree on purpose: neither is selected unless the user selects it.
      let isSafeToRemove = isMerged && lineChanges == nil && !isPinned
      return MergedWorktreeCleanup.Item(
        id: worktree.id,
        name: worktree.name,
        path: worktree.location.displayPath,
        pullRequestNumber: info?.pullRequest?.number,
        pullRequestState: info?.pullRequest?.state.uppercased(),
        isMerged: isMerged,
        isPinned: isPinned,
        lineChanges: lineChanges,
        isSelected: isSafeToRemove
      )
    }
  return MergedWorktreeCleanup(
    repositoryID: repository.id,
    repositoryName: state.repositoryCustomTitles[repository.id] ?? repository.name,
    items: IdentifiedArray(uniqueElements: items),
    deleteBranch: state.deleteBranchOnManualWorktreeDelete
  )
}
