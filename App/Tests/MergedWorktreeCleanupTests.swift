import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import IdentifiedCollections
import Testing

@testable import Prowl

@Suite(.dependency(\.continuousClock, ImmediateClock()))
@MainActor
struct MergedWorktreeCleanupTests {
  private let repoRoot = "/tmp/repo"

  @Test func offersCleanupOnlyAboveThreshold() {
    let main = makeWorktree(id: repoRoot, name: "main")
    let fiveWorktrees = [main] + (1...4).map { makeWorktree(id: "\(repoRoot)/wt\($0)", name: "wt\($0)") }
    var state = makeState(worktrees: fiveWorktrees)
    #expect(state.offersMergedWorktreeCleanup(for: state.repositories[0]) == false)

    let sixWorktrees = fiveWorktrees + [makeWorktree(id: "\(repoRoot)/wt5", name: "wt5")]
    state = makeState(worktrees: sixWorktrees)
    #expect(state.offersMergedWorktreeCleanup(for: state.repositories[0]))

    // Archived worktrees are not in the sidebar, so they do not count.
    state.archivedWorktrees = [ArchivedWorktree(id: "\(repoRoot)/wt5", archivedAt: Date())]
    #expect(state.offersMergedWorktreeCleanup(for: state.repositories[0]) == false)
  }

  @Test func requestedListsSidebarWorktreesAndSelectsSafeOnes() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let mergedClean = makeWorktree(id: "\(repoRoot)/merged-clean", name: "merged-clean")
    let mergedDirty = makeWorktree(id: "\(repoRoot)/merged-dirty", name: "merged-dirty")
    let mergedPinned = makeWorktree(id: "\(repoRoot)/merged-pinned", name: "merged-pinned")
    let open = makeWorktree(id: "\(repoRoot)/open", name: "open")
    let archived = makeWorktree(id: "\(repoRoot)/archived", name: "archived")
    var state = makeState(worktrees: [main, mergedClean, mergedDirty, mergedPinned, open, archived])
    state.pinnedWorktreeIDs = [mergedPinned.id]
    state.archivedWorktrees = [ArchivedWorktree(id: archived.id, archivedAt: Date())]
    state.worktreeInfoByID = [
      mergedClean.id: WorktreeInfoEntry(pullRequest: makePullRequest(state: "MERGED", number: 1)),
      mergedDirty.id: WorktreeInfoEntry(
        addedLines: 1, removedLines: 1, pullRequest: makePullRequest(state: "MERGED", number: 2)),
      mergedPinned.id: WorktreeInfoEntry(pullRequest: makePullRequest(state: "MERGED", number: 3)),
      open.id: WorktreeInfoEntry(pullRequest: makePullRequest(state: "OPEN", number: 4)),
    ]
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    }

    await store.send(.mergedWorktreeCleanup(.requested(repoRoot))) {
      $0.mergedWorktreeCleanup = MergedWorktreeCleanup(
        repositoryID: repoRoot,
        repositoryName: "repo",
        items: [
          makeItem(mergedPinned, number: 3, state: "MERGED", isMerged: true, isPinned: true, isSelected: false),
          makeItem(mergedClean, number: 1, state: "MERGED", isMerged: true, isSelected: true),
          makeItem(
            mergedDirty, number: 2, state: "MERGED", isMerged: true,
            lineChanges: LineChangeBadgePresentation(addedLines: 1, removedLines: 1, skippedUntrackedFileCount: 0),
            isSelected: false),
          makeItem(open, number: 4, state: "OPEN", isMerged: false, isSelected: false),
        ],
        deleteBranch: false
      )
    }
    #expect(store.state.mergedWorktreeCleanup?.mergedItemCount == 3)

    await store.send(.mergedWorktreeCleanup(.itemSelectionChanged(mergedDirty.id, true))) {
      $0.mergedWorktreeCleanup?.items[id: mergedDirty.id]?.isSelected = true
    }
    await store.send(.mergedWorktreeCleanup(.dismissed)) {
      $0.mergedWorktreeCleanup = nil
    }
  }

  @Test(.dependencies) func deleteSelectedReportsEachWorktreeWithoutAlerts() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let deleted = makeWorktree(id: "\(repoRoot)/deleted", name: "deleted")
    let keptBranch = makeWorktree(id: "\(repoRoot)/kept-branch", name: "kept-branch")
    let locked = makeWorktree(id: "\(repoRoot)/locked", name: "locked")
    let unselected = makeWorktree(id: "\(repoRoot)/unselected", name: "unselected")
    var state = makeState(worktrees: [main, deleted, keptBranch, locked, unselected])
    state.mergedWorktreeCleanup = MergedWorktreeCleanup(
      repositoryID: repoRoot,
      repositoryName: "repo",
      items: [
        makeItem(deleted, isMerged: true, isSelected: true),
        makeItem(keptBranch, isMerged: true, isSelected: true),
        makeItem(locked, isMerged: true, isSelected: true),
        makeItem(unselected, isMerged: false, isSelected: false),
      ],
      deleteBranch: true
    )
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.gitClient.removeWorktree = { worktree, _ in
        if worktree.name == "locked" {
          throw GitClientError.commandFailed(command: "git worktree remove", message: "locked")
        }
        return worktree.localURL!
      }
      $0.gitClient.deleteLocalBranch = { name, _, _ in
        if name == "kept-branch" {
          throw GitClientError.commandFailed(command: "git branch -d kept-branch", message: "not fully merged")
        }
        return .deleted
      }
      $0.gitClient.worktrees = { _ in [main, unselected] }
    }
    store.exhaustivity = .off

    await store.send(.mergedWorktreeCleanup(.deleteSelected)) {
      $0.mergedWorktreeCleanup?.isConfirmingDelete = true
    }
    await store.send(.mergedWorktreeCleanup(.deleteConfirmed)) {
      $0.mergedWorktreeCleanup?.isConfirmingDelete = false
      $0.mergedWorktreeCleanup?.phase = .running(.delete)
    }
    #expect(store.state.deleteBranchOnManualWorktreeDelete)
    // The deletes run concurrently, so their results arrive in any order.
    await store.finish()
    await store.skipReceivedActions()

    let cleanup = store.state.mergedWorktreeCleanup
    #expect(cleanup?.phase == .finished(.delete))
    #expect(cleanup?.items[id: deleted.id]?.outcome == .deleted)
    #expect(cleanup?.items[id: keptBranch.id]?.outcome == .deletedKeepingBranch)
    #expect(
      cleanup?.items[id: locked.id]?.outcome
        == .failed("Git command failed: git worktree remove\nlocked"))
    #expect(cleanup?.items[id: unselected.id]?.outcome == nil)
    #expect(store.state.alert == nil)
    #expect(store.state.pendingForceDeleteBranchRequests.isEmpty)
  }

  @Test(.dependencies) func deleteSelectedAsksForConfirmationBeforeDeleting() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let selected = makeWorktree(id: "\(repoRoot)/selected", name: "selected")
    var state = makeState(worktrees: [main, selected])
    state.mergedWorktreeCleanup = MergedWorktreeCleanup(
      repositoryID: repoRoot,
      repositoryName: "repo",
      items: [makeItem(selected, isMerged: true, isSelected: true)],
      deleteBranch: true
    )
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    }

    await store.send(.mergedWorktreeCleanup(.deleteSelected)) {
      $0.mergedWorktreeCleanup?.isConfirmingDelete = true
    }
    // Cancelling keeps the selection and does not remember the branch choice.
    await store.send(.mergedWorktreeCleanup(.deleteCancelled)) {
      $0.mergedWorktreeCleanup?.isConfirmingDelete = false
    }
    #expect(store.state.deleteBranchOnManualWorktreeDelete == false)
    #expect(store.state.deletingWorktreeIDs.isEmpty)

    // Confirming without a pending confirmation does nothing.
    await store.send(.mergedWorktreeCleanup(.deleteConfirmed))
  }

  @Test func deleteSelectedWithoutSelectionDoesNotAsk() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let unselected = makeWorktree(id: "\(repoRoot)/unselected", name: "unselected")
    var state = makeState(worktrees: [main, unselected])
    state.mergedWorktreeCleanup = MergedWorktreeCleanup(
      repositoryID: repoRoot,
      repositoryName: "repo",
      items: [makeItem(unselected, isMerged: false, isSelected: false)],
      deleteBranch: false
    )
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    }

    await store.send(.mergedWorktreeCleanup(.deleteSelected))
  }

  @Test(.dependencies) func archiveSelectedArchivesAndFinishes() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let first = makeWorktree(id: "\(repoRoot)/first", name: "first")
    let second = makeWorktree(id: "\(repoRoot)/second", name: "second")
    var state = makeState(worktrees: [main, first, second])
    state.mergedWorktreeCleanup = MergedWorktreeCleanup(
      repositoryID: repoRoot,
      repositoryName: "repo",
      items: [
        makeItem(first, isMerged: true, isSelected: true),
        makeItem(second, isMerged: true, isSelected: true),
      ],
      deleteBranch: false
    )
    let fixedDate = Date(timeIntervalSince1970: 1_000_000)
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date = .constant(fixedDate)
    }
    store.exhaustivity = .off

    await store.send(.mergedWorktreeCleanup(.archiveSelected)) {
      $0.mergedWorktreeCleanup?.phase = .running(.archive)
    }
    await store.finish()
    await store.skipReceivedActions()

    let cleanup = store.state.mergedWorktreeCleanup
    #expect(cleanup?.phase == .finished(.archive))
    #expect(cleanup?.items.map(\.outcome) == [.archived, .archived])
    #expect(Set(store.state.archivedWorktrees.map(\.id)) == [first.id, second.id])
  }

  @Test func startSkipsWorktreesThatAreAlreadyGone() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let gone = makeWorktree(id: "\(repoRoot)/gone", name: "gone")
    var state = makeState(worktrees: [main])
    state.mergedWorktreeCleanup = MergedWorktreeCleanup(
      repositoryID: repoRoot,
      repositoryName: "repo",
      items: [makeItem(gone, isMerged: true, isSelected: true)],
      deleteBranch: false
    )
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    }

    await store.send(.mergedWorktreeCleanup(.archiveSelected)) {
      $0.mergedWorktreeCleanup?.items[id: gone.id]?.outcome = .skipped
      $0.mergedWorktreeCleanup?.phase = .finished(.archive)
    }
  }

  @Test func deleteFailureAfterDismissShowsAlert() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let worktree = makeWorktree(id: "\(repoRoot)/feature", name: "feature")
    var state = makeState(worktrees: [main, worktree])
    var cleanup = MergedWorktreeCleanup(
      repositoryID: repoRoot,
      repositoryName: "repo",
      items: [makeItem(worktree, isMerged: true, isSelected: true)],
      deleteBranch: false
    )
    cleanup.phase = .running(.delete)
    state.mergedWorktreeCleanup = cleanup
    state.deletingWorktreeIDs = [worktree.id]
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    }
    store.exhaustivity = .off

    await store.send(.mergedWorktreeCleanup(.dismissed)) {
      $0.mergedWorktreeCleanup = nil
    }
    await store.send(.worktreeLifecycle(.deleteWorktreeFailed("boom", worktreeID: worktree.id)))
    #expect(store.state.alert != nil)
  }

  // MARK: - Helpers

  private func makeWorktree(id: String, name: String) -> Worktree {
    Worktree(
      id: id,
      name: name,
      detail: "detail",
      workingDirectory: URL(fileURLWithPath: id),
      repositoryRootURL: URL(fileURLWithPath: repoRoot)
    )
  }

  private func makeState(worktrees: [Worktree]) -> RepositoriesFeature.State {
    let repository = Repository(
      id: repoRoot,
      rootURL: URL(fileURLWithPath: repoRoot),
      name: "repo",
      kind: .git,
      worktrees: IdentifiedArray(uniqueElements: worktrees),
      workspace: nil
    )
    var state = RepositoriesFeature.State()
    state.repositories = [repository]
    state.repositoryRoots = [repository.location]
    return state
  }

  private func makeItem(
    _ worktree: Worktree,
    number: Int? = nil,
    state: String? = nil,
    isMerged: Bool,
    isPinned: Bool = false,
    lineChanges: LineChangeBadgePresentation? = nil,
    isSelected: Bool
  ) -> MergedWorktreeCleanup.Item {
    MergedWorktreeCleanup.Item(
      id: worktree.id,
      name: worktree.name,
      path: worktree.location.displayPath,
      pullRequestNumber: number,
      pullRequestState: state,
      isMerged: isMerged,
      isPinned: isPinned,
      lineChanges: lineChanges,
      isSelected: isSelected
    )
  }

  private func makePullRequest(state: String, number: Int) -> GithubPullRequest {
    GithubPullRequest(
      number: number,
      title: "PR",
      state: state,
      additions: 0,
      deletions: 0,
      isDraft: false,
      reviewDecision: nil,
      mergeable: nil,
      mergeStateStatus: nil,
      updatedAt: nil,
      url: "https://example.com/pull/\(number)",
      headRefName: nil,
      baseRefName: "main",
      commitsCount: 1,
      authorLogin: "khoi",
      statusCheckRollup: nil
    )
  }
}
