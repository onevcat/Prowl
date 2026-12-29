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

  @Test(.dependencies) func requestedChecksEachWorktreeAndSelectsTheOnesWithoutRisk() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let detached = makeWorktree(id: "\(repoRoot)/detached", name: "detached")
    let submoduleMoved = makeWorktree(id: "\(repoRoot)/submodule-moved", name: "submodule-moved")
    let unpushed = makeWorktree(id: "\(repoRoot)/unpushed", name: "unpushed")
    let pinned = makeWorktree(id: "\(repoRoot)/pinned", name: "pinned")
    let squashed = makeWorktree(id: "\(repoRoot)/squashed", name: "squashed")
    let archived = makeWorktree(id: "\(repoRoot)/archived", name: "archived")
    var state = makeState(worktrees: [main, detached, submoduleMoved, unpushed, pinned, squashed, archived])
    state.pinnedWorktreeIDs = [pinned.id]
    state.archivedWorktrees = [ArchivedWorktree(id: archived.id, archivedAt: Date())]
    var mergedPullRequest = makePullRequest(state: "MERGED", number: 1)
    mergedPullRequest.headRefOid = "abc123"
    var openPullRequest = makePullRequest(state: "OPEN", number: 2)
    openPullRequest.headRefOid = "def456"
    state.worktreeInfoByID = [
      // A moved submodule gitlink shows as a line change, but loses nothing.
      submoduleMoved.id: WorktreeInfoEntry(addedLines: 1, removedLines: 1, pullRequest: openPullRequest),
      squashed.id: WorktreeInfoEntry(pullRequest: mergedPullRequest),
    ]
    let unpushedRisk = GitRemovalRisk(submodulePath: "hub", kind: .unpushedCommits(2))
    let checkedHeads = LockIsolated<[String: String]>([:])
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.gitClient.removalRisks = { url, mergedPullRequestHead in
        checkedHeads.withValue { $0[url.lastPathComponent] = mergedPullRequestHead ?? "none" }
        return url.lastPathComponent == "unpushed" ? [unpushedRisk] : []
      }
      $0.gitClient.fetchAllRemotes = { _ in Issue.record("Only unpushed commits of the worktree itself fetch") }
    }
    store.exhaustivity = .off

    await store.send(.mergedWorktreeCleanup(.requested(repoRoot))) {
      $0.mergedWorktreeCleanup = MergedWorktreeCleanup(
        repositoryID: repoRoot,
        repositoryName: "repo",
        items: [
          makeItem(pinned, isMerged: false, isPinned: true, removalCheck: .running, isSelected: false),
          makeItem(detached, isMerged: false, removalCheck: .running, isSelected: false),
          makeItem(
            submoduleMoved, number: 2, state: "OPEN", isMerged: false,
            lineChanges: LineChangeBadgePresentation(addedLines: 1, removedLines: 1, skippedUntrackedFileCount: 0),
            removalCheck: .running, isSelected: false),
          makeItem(unpushed, isMerged: false, removalCheck: .running, isSelected: false),
          makeItem(squashed, number: 1, state: "MERGED", isMerged: true, removalCheck: .running, isSelected: false),
        ],
        deleteBranch: false
      )
    }
    #expect(store.state.mergedWorktreeCleanup?.isCheckingRemovalRisks == true)
    await store.finish()
    await store.skipReceivedActions()

    let items = store.state.mergedWorktreeCleanup?.items
    #expect(
      items?.map(\.removalCheck) == [
        .finished([]), .finished([]), .finished([]), .finished([unpushedRisk]), .finished([]),
      ])
    #expect(items?.filter(\.isSelected).map(\.id) == [detached.id, submoduleMoved.id, squashed.id])
    #expect(store.state.mergedWorktreeCleanup?.safeItemCount == 3)
    #expect(store.state.mergedWorktreeCleanup?.isCheckingRemovalRisks == false)
    // Only a merged pull request lends its head to the check.
    #expect(
      checkedHeads.value == [
        "pinned": "none", "detached": "none", "submodule-moved": "none", "unpushed": "none", "squashed": "abc123",
      ])
  }

  @Test(.dependencies) func unpushedCommitsAreCheckedAgainAfterOneFetch() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let first = makeWorktree(id: "\(repoRoot)/first", name: "first")
    let second = makeWorktree(id: "\(repoRoot)/second", name: "second")
    let dirty = makeWorktree(id: "\(repoRoot)/dirty", name: "dirty")
    let dirtyRisk = GitRemovalRisk(submodulePath: nil, kind: .uncommittedFiles(1))
    let fetched = LockIsolated(false)
    let fetchCount = LockIsolated(0)
    let checkCount = LockIsolated<[String: Int]>([:])
    let store = TestStore(initialState: makeState(worktrees: [main, first, second, dirty])) {
      RepositoriesFeature()
    } withDependencies: {
      $0.gitClient.removalRisks = { url, _ in
        checkCount.withValue { $0[url.lastPathComponent, default: 0] += 1 }
        if url.lastPathComponent == "dirty" { return [dirtyRisk] }
        return fetched.value ? [] : [GitRemovalRisk(submodulePath: nil, kind: .unpushedCommits(3))]
      }
      $0.gitClient.fetchAllRemotes = { _ in
        fetchCount.withValue { $0 += 1 }
        fetched.setValue(true)
      }
    }
    store.exhaustivity = .off

    await store.send(.mergedWorktreeCleanup(.requested(repoRoot)))
    await store.finish()
    await store.skipReceivedActions()

    let items = store.state.mergedWorktreeCleanup?.items
    #expect(fetchCount.value == 1)
    #expect(checkCount.value == ["first": 2, "second": 2, "dirty": 1])
    #expect(items?[id: first.id]?.removalCheck == .finished([]))
    #expect(items?[id: second.id]?.removalCheck == .finished([]))
    #expect(items?[id: dirty.id]?.removalCheck == .finished([dirtyRisk]))
    #expect(items?.filter(\.isSelected).map(\.id) == [first.id, second.id])
  }

  @Test(.dependencies) func failedFetchKeepsUnpushedCommitsUnselected() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let unpushed = makeWorktree(id: "\(repoRoot)/unpushed", name: "unpushed")
    let risk = GitRemovalRisk(submodulePath: nil, kind: .unpushedCommits(1))
    let store = TestStore(initialState: makeState(worktrees: [main, unpushed])) {
      RepositoriesFeature()
    } withDependencies: {
      $0.gitClient.removalRisks = { _, _ in [risk] }
      $0.gitClient.fetchAllRemotes = { _ in
        throw GitClientError.commandFailed(command: "git fetch --all", message: "offline")
      }
    }
    store.exhaustivity = .off

    await store.send(.mergedWorktreeCleanup(.requested(repoRoot)))
    await store.finish()
    await store.skipReceivedActions()

    #expect(store.state.mergedWorktreeCleanup?.items[id: unpushed.id]?.removalCheck == .finished([risk]))
    #expect(store.state.mergedWorktreeCleanup?.selectedItems.isEmpty == true)
  }

  @Test(.dependencies) func dismissStopsStartingChecks() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let worktrees = (1...(mergedWorktreeRemovalCheckWidth + 3)).map {
      makeWorktree(id: "\(repoRoot)/wt\($0)", name: "wt\($0)")
    }
    let (started, startedContinuation) = AsyncStream<Void>.makeStream()
    let checkCount = LockIsolated(0)
    let fetchCount = LockIsolated(0)
    let store = TestStore(initialState: makeState(worktrees: [main] + worktrees)) {
      RepositoriesFeature()
    } withDependencies: {
      $0.gitClient.removalRisks = { _, _ in
        checkCount.withValue { $0 += 1 }
        startedContinuation.yield()
        // Each check runs until the sheet closes; a cancelled check then reports unpushed commits.
        try? await Task.never()
        return [GitRemovalRisk(submodulePath: nil, kind: .unpushedCommits(1))]
      }
      $0.gitClient.fetchAllRemotes = { _ in fetchCount.withValue { $0 += 1 } }
    }
    store.exhaustivity = .off

    await store.send(.mergedWorktreeCleanup(.requested(repoRoot)))
    var iterator = started.makeAsyncIterator()
    for _ in 0..<mergedWorktreeRemovalCheckWidth { await iterator.next() }
    await store.send(.mergedWorktreeCleanup(.dismissed)) {
      $0.mergedWorktreeCleanup = nil
    }
    await store.finish()

    #expect(checkCount.value == mergedWorktreeRemovalCheckWidth)
    #expect(fetchCount.value == 0)
  }

  @Test func worktreeWithoutACheckFallsBackToTheMergedPullRequest() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let mergedClean = makeWorktree(id: "\(repoRoot)/merged-clean", name: "merged-clean")
    let mergedDirty = makeWorktree(id: "\(repoRoot)/merged-dirty", name: "merged-dirty")
    let open = makeWorktree(id: "\(repoRoot)/open", name: "open")
    let lineChanges = LineChangeBadgePresentation(addedLines: 1, removedLines: 1, skippedUntrackedFileCount: 0)
    var state = makeState(worktrees: [main, mergedClean, mergedDirty, open])
    state.mergedWorktreeCleanup = MergedWorktreeCleanup(
      repositoryID: repoRoot,
      repositoryName: "repo",
      items: [
        makeItem(mergedClean, isMerged: true, removalCheck: .running, isSelected: false),
        makeItem(mergedDirty, isMerged: true, lineChanges: lineChanges, removalCheck: .running, isSelected: false),
        makeItem(open, isMerged: false, removalCheck: .running, isSelected: false),
      ],
      deleteBranch: false
    )
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    }

    await store.send(.mergedWorktreeCleanup(.removalRisksChecked(mergedClean.id, nil))) {
      $0.mergedWorktreeCleanup?.items[id: mergedClean.id]?.removalCheck = .unavailable
      $0.mergedWorktreeCleanup?.items[id: mergedClean.id]?.isSelected = true
    }
    await store.send(.mergedWorktreeCleanup(.removalRisksChecked(mergedDirty.id, nil))) {
      $0.mergedWorktreeCleanup?.items[id: mergedDirty.id]?.removalCheck = .unavailable
    }
    await store.send(.mergedWorktreeCleanup(.removalRisksChecked(open.id, nil))) {
      $0.mergedWorktreeCleanup?.items[id: open.id]?.removalCheck = .unavailable
    }
    #expect(store.state.mergedWorktreeCleanup?.items[id: mergedDirty.id]?.holdsLocalWork == true)
    #expect(store.state.mergedWorktreeCleanup?.items[id: open.id]?.holdsLocalWork == false)
  }

  @Test func runningChecksBlockSelectionAndOperations() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let checked = makeWorktree(id: "\(repoRoot)/checked", name: "checked")
    let checking = makeWorktree(id: "\(repoRoot)/checking", name: "checking")
    var state = makeState(worktrees: [main, checked, checking])
    state.mergedWorktreeCleanup = MergedWorktreeCleanup(
      repositoryID: repoRoot,
      repositoryName: "repo",
      items: [
        makeItem(checked, isMerged: false, isSelected: true),
        makeItem(checking, isMerged: false, removalCheck: .running, isSelected: false),
      ],
      deleteBranch: false
    )
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    }

    await store.send(.mergedWorktreeCleanup(.itemSelectionChanged(checking.id, true)))
    await store.send(.mergedWorktreeCleanup(.archiveSelected))
    await store.send(.mergedWorktreeCleanup(.deleteSelected))
    await store.send(.mergedWorktreeCleanup(.itemSelectionChanged(checked.id, false))) {
      $0.mergedWorktreeCleanup?.items[id: checked.id]?.isSelected = false
    }
    // A result that arrives after the sheet closes changes nothing.
    await store.send(.mergedWorktreeCleanup(.dismissed)) {
      $0.mergedWorktreeCleanup = nil
    }
    await store.send(.mergedWorktreeCleanup(.removalRisksChecked(checking.id, [])))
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

  @Test(.dependencies, arguments: [false, true])
  func batchDeleteReloadsOnceAfterTheLastResult(lastDeleteFails: Bool) async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let first = makeWorktree(id: "\(repoRoot)/first", name: "first")
    let second = makeWorktree(id: "\(repoRoot)/second", name: "second")
    var state = makeState(worktrees: [main, first, second])
    state.deletingWorktreeIDs = [first.id, second.id]
    let loadCount = LockIsolated(0)
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.gitClient.worktrees = { _ in
        loadCount.withValue { $0 += 1 }
        return lastDeleteFails ? [main, second] : [main]
      }
    }
    store.exhaustivity = .off

    await store.send(.worktreeLifecycle(worktreeDeleted(first)))
    await store.finish()
    await store.skipReceivedActions()
    #expect(loadCount.value == 0)

    await store.send(
      .worktreeLifecycle(
        lastDeleteFails ? .deleteWorktreeFailed("locked", worktreeID: second.id) : worktreeDeleted(second)))
    await store.finish()
    await store.skipReceivedActions()
    #expect(loadCount.value == 1)
    #expect(store.state.deletingWorktreeIDs.isEmpty)
  }

  @Test(.dependencies) func aLoadFromBeforeADeleteDoesNotBringTheWorktreeBack() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let first = makeWorktree(id: "\(repoRoot)/first", name: "first")
    let second = makeWorktree(id: "\(repoRoot)/second", name: "second")
    var state = makeState(worktrees: [main, first, second])
    state.deletingWorktreeIDs = [first.id, second.id]
    let (started, startedContinuation) = AsyncStream.makeStream(of: Void.self)
    let (gate, gateContinuation) = AsyncStream.makeStream(of: Void.self)
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.gitClient.worktrees = { _ in
        startedContinuation.yield()
        for await _ in gate { break }
        return [main, first, second]
      }
    }
    store.exhaustivity = .off

    await store.send(.reloadRepositories(animated: false))
    for await _ in started { break }
    await store.send(.worktreeLifecycle(worktreeDeleted(first)))
    gateContinuation.finish()
    await store.finish()
    await store.skipReceivedActions()

    #expect(store.state.repositories[id: repoRoot]?.worktrees.map(\.id) == [main.id, second.id])
    #expect(store.state.deletingWorktreeIDs == [second.id])
  }

  @Test(.dependencies) func aDeleteDuringAnOpenAsksForAReloadAfterIt() async {
    let main = makeWorktree(id: repoRoot, name: "main")
    let first = makeWorktree(id: "\(repoRoot)/first", name: "first")
    let second = makeWorktree(id: "\(repoRoot)/second", name: "second")
    var state = makeState(worktrees: [main, first, second])
    state.deletingWorktreeIDs = [first.id, second.id]
    state.isOpeningRepositories = true
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    }
    store.exhaustivity = .off

    await store.send(.worktreeLifecycle(worktreeDeleted(first)))
    await store.finish()
    await store.skipReceivedActions()

    #expect(store.state.isOpeningRepositories)
    #expect(store.state.needsReloadAfterOpen)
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

  private func worktreeDeleted(_ worktree: Worktree) -> RepositoriesFeature.WorktreeLifecycleAction {
    .worktreeDeleted(
      worktree.id,
      repositoryID: repoRoot,
      selectionWasRemoved: false,
      nextSelection: nil,
      forceDeleteBranchRequest: nil
    )
  }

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
    removalCheck: MergedWorktreeCleanup.RemovalCheck = .finished([]),
    isSelected: Bool
  ) -> MergedWorktreeCleanup.Item {
    MergedWorktreeCleanup.Item(
      id: worktree.id,
      name: worktree.name,
      path: worktree.location.displayPath,
      pullRequestReference: number.map { "#\($0)" },
      pullRequestState: state,
      isMerged: isMerged,
      isPinned: isPinned,
      lineChanges: lineChanges,
      removalCheck: removalCheck,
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
