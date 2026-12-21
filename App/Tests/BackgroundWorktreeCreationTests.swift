import Clocks
import ComposableArchitecture
import ConcurrencyExtras
import DependenciesTestSupport
import Foundation
import IdentifiedCollections
import Sharing
import Testing

@testable import Prowl

/// A worktree creation for a caller that waits (docs-ai 013.003): it reports an outcome, keeps
/// the selection, shows no alert, and leaves nothing in the state when the caller gives up.
@MainActor
@Suite(.dependencies, .dependency(\.continuousClock, ImmediateClock()), .timeLimit(.minutes(1)))
struct BackgroundWorktreeCreationTests {
  private let repoRoot = "/tmp/prowl-background-worktree/repo"
  private var mainWorktree: Worktree { makeWorktree(id: repoRoot, name: "main") }
  private var createdWorktree: Worktree { makeWorktree(id: "\(repoRoot)-worktrees/swift-otter", name: "swift-otter") }
  private var repository: Repository { makeRepository(worktrees: [mainWorktree]) }

  @Test func backgroundCreationKeepsTheSelectionAndReportsTheWorktree() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    var state = makeState(repositories: [repository])
    state.selection = .worktree(mainWorktree.id)
    state.sidebarSelectedWorktreeIDs = [mainWorktree.id]
    let store = fixture.makeStore(initialState: state)
    let requestID = UUID()
    fixture.stream.holdsBeforeFinish.setValue(true)

    await store.send(create(requestID: requestID))
    await fixture.stream.held.waitUntilEntered()

    // The sidebar shows the pending row; the selection stays on the worktree of the person.
    #expect(store.state.pendingWorktrees.map(\.repositoryID) == [repository.id])
    #expect(store.state.selection == .worktree(mainWorktree.id))
    #expect(store.state.sidebarSelectedWorktreeIDs == [mainWorktree.id])
    #expect(store.state.backgroundWorktreeCreationOutcomes.isEmpty)

    fixture.stream.held.release()
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.receive(\.repositoriesLoaded)
    await store.finish()

    #expect(store.state.pendingWorktrees.isEmpty)
    #expect(store.state.selection == .worktree(mainWorktree.id))
    #expect(store.state.sidebarSelectedWorktreeIDs == [mainWorktree.id])
    #expect(store.state.worktreeHistoryBackStack.isEmpty)
    #expect(store.state.alert == nil)
    #expect(store.state.worktreeCreationPrompt == nil)
    #expect(!store.state.pendingTerminalFocusWorktreeIDs.contains(createdWorktree.id))
    #expect(store.state.pendingSetupScriptWorktreeIDs.contains(createdWorktree.id))
    #expect(store.state.repositories[id: repository.id]?.worktrees[id: createdWorktree.id] != nil)
    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID]
        == .created(
          WorktreeCreationOutcome.Created(
            worktree: createdWorktree, repositoryID: repository.id, baseRef: "origin/main", fetchFailure: nil,
            isLoaded: true)))
    // The first tab comes from the same delegate as for a creation on the Mac.
    #expect(fixture.delegates.value == [.repositoriesChanged, .worktreeCreated])

    await store.send(.worktreeCreation(.backgroundCreationOutcomeConsumed(requestID)))
    #expect(store.state.backgroundWorktreeCreationOutcomes.isEmpty)
    #expect(store.state.awaitedBackgroundWorktreeCreationIDs.isEmpty)
  }

  /// The person can select the pending row while the creation runs. Then the selection
  /// follows the row to the new worktree, as it does for a creation on the Mac.
  @Test func aPendingRowThatThePersonSelectedBecomesTheWorktree() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    var state = makeState(repositories: [repository])
    state.selection = .worktree(mainWorktree.id)
    let store = fixture.makeStore(initialState: state)
    fixture.stream.holdsBeforeFinish.setValue(true)

    await store.send(create(requestID: UUID()))
    await fixture.stream.held.waitUntilEntered()
    let pendingID = store.state.pendingWorktrees[0].id
    await store.send(.selectWorktree(pendingID))
    fixture.stream.held.release()
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()

    #expect(store.state.selection == .worktree(createdWorktree.id))
    #expect(fixture.delegates.value.contains(.selectedWorktreeChanged))
    #expect(!store.state.pendingTerminalFocusWorktreeIDs.contains(createdWorktree.id))
  }

  @Test func backgroundCreationFailureKeepsTheSelectionAndShowsNoAlert() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.stream.failure.setValue(GitClientError.commandFailed(command: "wt sw", message: "boom"))
    var state = makeState(repositories: [repository])
    state.selection = .worktree(mainWorktree.id)
    state.sidebarSelectedWorktreeIDs = [mainWorktree.id]
    let store = fixture.makeStore(initialState: state)
    let requestID = UUID()

    await store.send(create(requestID: requestID))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    // The outcome comes after the cleanup.
    await store.receive(\.worktreeCreation.creationCleanupFinished)
    await store.finish()

    #expect(store.state.pendingWorktrees.isEmpty)
    #expect(store.state.selection == .worktree(mainWorktree.id))
    #expect(store.state.sidebarSelectedWorktreeIDs == [mainWorktree.id])
    #expect(store.state.alert == nil)
    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID]
        == .failed(
          .creationFailed("Git command failed: wt sw\nboom"),
          outputTail: ["Preparing worktree (new branch 'swift-otter')", "fatal: boom"]))
    #expect(!fixture.delegates.value.contains(.selectedWorktreeChanged))
    #expect(!fixture.delegates.value.contains(.worktreeCreated))
  }

  @Test func theOutputTailKeepsTheLastLines() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.stream.lines.setValue((1...30).map { "line \($0)" })
    fixture.stream.failure.setValue(GitClientError.commandFailed(command: "wt sw", message: "boom"))
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.receive(\.worktreeCreation.creationCleanupFinished)
    await store.finish()

    guard case .failed(_, let outputTail, _) = store.state.backgroundWorktreeCreationOutcomes[requestID] else {
      Issue.record("Expected a failed outcome")
      return
    }
    #expect(outputTail == (11...30).map { "line \($0)" })
  }

  @Test(arguments: [
    BranchCase(name: "bad name", isValid: true, branches: [], failure: .branchNameInvalid),
    BranchCase(name: "   ", isValid: true, branches: [], failure: .branchNameInvalid),
    BranchCase(name: "bad..name", isValid: false, branches: [], failure: .branchNameInvalid),
    BranchCase(name: "Taken", isValid: true, branches: ["taken"], failure: .branchAlreadyExists),
    BranchCase(name: "main", isValid: true, branches: [], failure: .branchAlreadyExists),
  ])
  func aRefusedBranchNameIsAStructuredFailure(_ branchCase: BranchCase) async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.isValidBranchName.setValue(branchCase.isValid)
    fixture.localBranchNames.setValue(branchCase.branches)
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, name: .explicit(branchCase.name)))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()

    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID] == .failed(branchCase.failure, outputTail: []))
    #expect(store.state.alert == nil)
    #expect(store.state.pendingWorktrees.isEmpty)
    #expect(fixture.stream.requests.value.isEmpty)
    // Git did not run, so a branch with the name is not one that this attempt made.
    #expect(fixture.deletedBranches.value.isEmpty)
  }

  @Test func aCreationThatCannotStartReportsWhy() async {
    let plain = Repository(
      id: "/tmp/prowl-background-worktree/plain",
      rootURL: URL(fileURLWithPath: "/tmp/prowl-background-worktree/plain"),
      name: "plain", kind: .plain, worktrees: [])
    var state = makeState(repositories: [repository, plain])
    state.removingRepositoryIDs = [repository.id]
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    let store = fixture.makeStore(initialState: state)
    let cases: [(Repository.ID, WorktreeCreationFailure)] = [
      ("/tmp/prowl-background-worktree/gone", .repositoryNotFound),
      (plain.id, .notGitRepository),
      (repository.id, .repositoryBeingRemoved),
    ]

    for (repositoryID, failure) in cases {
      let requestID = UUID()
      await store.send(create(requestID: requestID, repositoryID: repositoryID))
      #expect(store.state.backgroundWorktreeCreationOutcomes[requestID] == .failed(failure, outputTail: []))
    }
    await store.finish()

    #expect(store.state.alert == nil)
    #expect(store.state.pendingWorktrees.isEmpty)
    #expect(fixture.stream.requests.value.isEmpty)
  }

  /// The check is after the fetch, so a ref that the fetch brings counts. A ref that names
  /// no commit ends the creation before git makes a folder or a branch.
  @Test func aBaseRefWithoutACommitFailsBeforeGitCreatesAnything() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.commitIDs.setValue([:])
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, base: .explicit("origin/gone"), fetch: true))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()

    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID]
        == .failed(.baseRefNotFound("origin/gone"), outputTail: []))
    #expect(fixture.calls.value == ["fetch origin", "commit origin/gone"])
    #expect(fixture.stream.requests.value.isEmpty)
    // Nothing was created, so there is nothing to clean up.
    #expect(fixture.removedWorktrees.value.isEmpty)
    #expect(fixture.deletedBranches.value.isEmpty)
    #expect(store.state.alert == nil)
  }

  /// No branch or tag name starts with `-`, and git reads such a ref as an option. The
  /// creation refuses it before the fetch and before any git command gets it.
  @Test func aBaseRefThatStartsWithADashFailsBeforeGitGetsIt() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    fixture.commitIDs.setValue(["--detach": "0123456789abcdef0123456789abcdef01234567"])
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, base: .explicit("--detach"), fetch: true))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()

    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID]
        == .failed(.baseRefNotFound("--detach"), outputTail: []))
    #expect(fixture.calls.value.isEmpty)
    #expect(fixture.stream.requests.value.isEmpty)
    #expect(store.state.worktreeCreationReservations.isEmpty)
  }

  @Test func aBaseRefWithACommitGoesToGitAsItIs() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))

    await store.send(create(requestID: UUID(), base: .explicit("origin/main")))
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()

    // `git branch` gets the ref by its name, so git sets the upstream of a remote-tracking
    // branch, as `git worktree add -b` did. `wt` gets no `--from`: the branch exists.
    #expect(fixture.branchStartPoints.value == ["origin/main"])
    #expect(fixture.stream.requests.value.map(\.baseRef) == [""])
    #expect(fixture.calls.value == ["commit origin/main"])
  }

  @Test func aFailedFetchIsInTheOutcomeAndTheCreationContinues() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    fixture.fetchFailure.setValue("network unreachable")
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, fetch: true))
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()

    guard case .created(let created) = store.state.backgroundWorktreeCreationOutcomes[requestID] else {
      Issue.record("Expected a created outcome")
      return
    }
    #expect(created.fetchFailure == "git fetch failed: network unreachable")
    #expect(created.baseRef == "origin/main")
  }

  /// `--fetch` fetches the remote of the base ref in each spelling of a remote-tracking
  /// branch, and git gets the ref as the caller gave it.
  @Test(arguments: ["origin/main", "remotes/origin/main", "refs/remotes/origin/main"])
  func theFetchReadsEachSpellingOfARemoteTrackingBase(_ base: String) async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    fixture.commitIDs.setValue([base: "1111111111111111111111111111111111111111"])
    fixture.fetchFailure.setValue("network unreachable")
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, base: .explicit(base), fetch: true))
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()

    #expect(fixture.calls.value == ["fetch origin", "commit \(base)"])
    #expect(fixture.branchStartPoints.value == [base])
    #expect(created(requestID, in: store)?.fetchFailure == "git fetch failed: network unreachable")
    #expect(created(requestID, in: store)?.baseRef == base)
  }

  @Test func aLocalBaseRefHasNoRemoteToFetch() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    fixture.commitIDs.setValue(["refs/heads/main": "1111111111111111111111111111111111111111"])
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))

    await store.send(create(requestID: UUID(), base: .explicit("refs/heads/main"), fetch: true))
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()

    #expect(fixture.calls.value == ["commit refs/heads/main"])
  }

  /// The caller gives up while git works: the outcome that comes later is not kept, and the
  /// creation still ends.
  @Test func anOutcomeThatNobodyWaitsForIsNotKept() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()
    fixture.stream.holdsBeforeFinish.setValue(true)

    await store.send(create(requestID: requestID))
    await fixture.stream.held.waitUntilEntered()
    #expect(store.state.awaitedBackgroundWorktreeCreationIDs == [requestID])
    await store.send(.worktreeCreation(.backgroundCreationOutcomeConsumed(requestID)))
    fixture.stream.held.release()
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.receive(\.repositoriesLoaded)
    await store.finish()

    #expect(store.state.backgroundWorktreeCreationOutcomes.isEmpty)
    #expect(store.state.awaitedBackgroundWorktreeCreationIDs.isEmpty)
    #expect(store.state.repositories[id: repository.id]?.worktrees[id: createdWorktree.id] != nil)
  }

  /// The id of the outcome is the id that a live load after the creation gives the worktree.
  /// A load that does not list the worktree, or that fails for the repository, settles nothing.
  @Test func theOutcomeTakesTheWorktreeOfTheLoadThatListsIt() async {
    let loaded = makeWorktree(id: "\(repoRoot)-worktrees/swift-otter/", name: "swift-otter")
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    var state = makeState(repositories: [repository])
    let requestID = UUID()
    let pendingID = "pending:\(UUID().uuidString)"
    state.awaitedBackgroundWorktreeCreationIDs = [requestID]
    state.pendingWorktrees = [
      PendingWorktree(
        id: pendingID, repositoryID: repository.id, progress: WorktreeCreationProgress(stage: .creatingWorktree))
    ]
    let store = fixture.makeStore(initialState: state)

    await store.send(
      .worktreeCreation(
        .createRandomWorktreeSucceeded(
          createdWorktree, repositoryID: repository.id, pendingID: pendingID, origin: .background(requestID),
          baseRef: "origin/main")))
    await store.receive(\.repositoriesLoaded)
    #expect(created(requestID, in: store)?.isLoaded == false)
    #expect(created(requestID, in: store)?.worktree.id == createdWorktree.id)

    fixture.failsWorktreeList.setValue(true)
    await store.send(.reloadRepositories(animated: false))
    await store.receive(\.repositoriesLoaded)
    #expect(created(requestID, in: store)?.isLoaded == false)

    fixture.failsWorktreeList.setValue(false)
    let main = mainWorktree
    fixture.listed.setValue([loaded, main])
    await store.send(.reloadRepositories(animated: false))
    await store.receive(\.repositoriesLoaded)
    await store.finish()

    #expect(created(requestID, in: store)?.isLoaded == true)
    #expect(created(requestID, in: store)?.worktree.id == loaded.id)
    #expect(store.state.repositories[id: repository.id]?.worktrees[id: loaded.id] != nil)
  }

  /// A creation from the Mac selects the row, focuses the first tab, shows an alert for a
  /// failure, and keeps no outcome. It makes the same check of the base ref as a background
  /// creation: the branch starts at that commit, and the cleanup compares the branch with it.
  @Test func aCreationFromTheMacSelectsTheRowAndShowsAnAlert() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    var state = makeState(repositories: [repository])
    state.selection = .worktree(mainWorktree.id)
    let store = fixture.makeStore(initialState: state)

    await store.send(
      .worktreeCreation(
        .createWorktreeInRepository(
          repositoryID: repository.id, nameSource: .random, baseRefSource: .explicit("origin/gone"),
          fetchRemote: false)))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()

    #expect(store.state.alert != nil)
    #expect(fixture.calls.value == ["commit origin/gone"])
    #expect(fixture.branchStartPoints.value.isEmpty)
    #expect(fixture.stream.requests.value.isEmpty)
    #expect(store.state.selection == .worktree(mainWorktree.id))
    await store.send(.alert(.dismiss))

    await store.send(
      .worktreeCreation(
        .createWorktreeInRepository(
          repositoryID: repository.id, nameSource: .random, baseRefSource: .explicit("origin/main"),
          fetchRemote: false)))
    #expect(store.state.selection == .worktree(store.state.pendingWorktrees[0].id))
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()

    #expect(store.state.selection == .worktree(createdWorktree.id))
    #expect(store.state.pendingTerminalFocusWorktreeIDs.contains(createdWorktree.id))
    #expect(store.state.pendingSetupScriptWorktreeIDs.contains(createdWorktree.id))
    #expect(fixture.branchStartPoints.value == ["origin/main"])
    #expect(store.state.backgroundWorktreeCreationOutcomes.isEmpty)
    #expect(store.state.awaitedBackgroundWorktreeCreationIDs.isEmpty)
    #expect(fixture.delegates.value.suffix(3) == [.repositoriesChanged, .selectedWorktreeChanged, .worktreeCreated])

    fixture.stream.failure.setValue(GitClientError.commandFailed(command: "wt sw", message: "boom"))
    await store.send(
      .worktreeCreation(
        .createWorktreeInRepository(
          repositoryID: repository.id, nameSource: .random, baseRefSource: .repositorySetting,
          fetchRemote: false)))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()

    #expect(store.state.alert != nil)
    #expect(store.state.selection == .worktree(createdWorktree.id))
    #expect(store.state.backgroundWorktreeCreationOutcomes.isEmpty)
  }

  /// Git can list a checkout while wt is still copying files. No caller can open
  /// its first tab until the creation has installed the setup script.
  @Test(arguments: [false, true])
  func aReloadKeepsTheSelectedCreationUntilItFinishes(interactive: Bool) async {
    let fast = makeWorktree(id: "\(repoRoot)-worktrees/fast", name: "fast")
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree, fast, createdWorktree])
    fixture.stream.holdsBeforeFinish.setValue(true)
    var state = makeState(repositories: [repository])
    state.selection = .worktree(mainWorktree.id)
    let store = fixture.makeStore(initialState: state)

    await store.send(
      .worktreeCreation(
        .createWorktreeInRepository(
          repositoryID: repository.id, nameSource: .explicit(createdWorktree.name), baseRefSource: .repositorySetting,
          fetchRemote: false, origin: interactive ? .interactive : .background(UUID()))))
    await fixture.stream.held.waitUntilEntered()
    let pendingID = store.state.pendingWorktrees[0].id
    if !interactive { await store.send(.selectWorktree(pendingID)) }

    await store.send(
      .worktreeCreation(
        .createRandomWorktreeSucceeded(
          fast, repositoryID: repository.id, pendingID: "pending:fast", origin: .background(UUID()),
          baseRef: "origin/main")))
    await store.receive(\.repositoriesLoaded)
    #expect(store.state.pendingWorktrees.map(\.id) == [pendingID])
    #expect(store.state.selection == .worktree(pendingID))
    #expect(store.state.repositories[id: repository.id]?.worktrees[id: fast.id] != nil)
    #expect(store.state.repositories[id: repository.id]?.worktrees[id: createdWorktree.id] == nil)

    fixture.stream.held.release()
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()
    #expect(store.state.pendingWorktrees.isEmpty)
    #expect(store.state.selection == .worktree(createdWorktree.id))
    #expect(store.state.pendingSetupScriptWorktreeIDs.contains(createdWorktree.id))
    #expect(store.state.pendingTerminalFocusWorktreeIDs.contains(createdWorktree.id) == interactive)
  }

  @Test func aCreationHidesOnlyItsOwnCheckoutOnACrossRepositoryReload() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree, createdWorktree])
    let otherRoot = RepositoryLocation.local(URL(filePath: "/tmp/another-repository"))
    let other = Worktree(name: createdWorktree.name, detail: "", location: otherRoot, repositoryLocation: otherRoot)
    let otherRepository = Repository(location: otherRoot, name: "another", worktrees: [other])
    var state = makeState(repositories: [repository, otherRepository])
    state.selection = .worktree(mainWorktree.id)
    let store = fixture.makeStore(initialState: state)
    fixture.stream.holdsBeforeFinish.setValue(true)
    await store.send(create(requestID: UUID(), name: .explicit(createdWorktree.name)))
    await fixture.stream.held.waitUntilEntered()
    let pendingID = store.state.pendingWorktrees[0].id
    await store.send(.selectWorktree(pendingID))

    let listed = makeRepository(worktrees: [mainWorktree, createdWorktree])
    await store.send(
      .repositoriesLoaded([listed, otherRepository], failures: [], roots: state.repositoryRoots, animated: false))
    #expect(store.state.selection == .worktree(pendingID))
    #expect(store.state.repositories[id: repository.id]?.worktrees[id: createdWorktree.id] == nil)
    #expect(store.state.repositories[id: otherRepository.id]?.worktrees[id: other.id] == other)
    fixture.stream.held.release()
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()
    #expect(store.state.selection == .worktree(createdWorktree.id))
  }

  @Test func aReloadCannotPublishAWorktreeThatFailsDuringTheCopy() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree, createdWorktree])
    fixture.stream.holdsBeforeFinish.setValue(true)
    fixture.stream.failure.setValue(GitClientError.commandFailed(command: "wt sw", message: "copy failed"))
    var state = makeState(repositories: [repository])
    state.selection = .worktree(mainWorktree.id)
    let store = fixture.makeStore(initialState: state)

    await store.send(create(requestID: UUID(), name: .explicit(createdWorktree.name)))
    await fixture.stream.held.waitUntilEntered()
    let pendingID = store.state.pendingWorktrees[0].id
    await store.send(.selectWorktree(pendingID))
    await store.send(.reloadRepositories(animated: false))
    await store.receive(\.repositoriesLoaded)
    #expect(store.state.selection == .worktree(pendingID))
    #expect(store.state.repositories[id: repository.id]?.worktrees[id: createdWorktree.id] == nil)

    let main = mainWorktree
    fixture.listed.setValue([main])
    fixture.stream.held.release()
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()
    #expect(store.state.pendingWorktrees.isEmpty)
    #expect(store.state.selection == .worktree(mainWorktree.id))
    #expect(store.state.repositories[id: repository.id]?.worktrees[id: createdWorktree.id] == nil)
  }

  /// A project add captured the old list before the creation. Applying it even once
  /// sends a prune that closes the first tab in the middle of its setup script.
  @Test(arguments: [false, true])
  func anAddCannotPruneANewWorktreeBeforeItsDeferredReload(remotePoll: Bool) async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree, createdWorktree])
    var state = makeState(repositories: [repository])
    state.isOpeningRepositories = true
    let store = fixture.makeStore(initialState: state)
    let requestID = UUID()

    await store.send(create(requestID: requestID, name: .explicit(createdWorktree.name)))
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.receive(\.reloadRepositories)
    #expect(store.state.needsReloadAfterOpen)
    #expect(store.state.pendingSetupScriptWorktreeIDs.contains(createdWorktree.id))

    if remotePoll {
      // A poll carries the local state through the same action, but does not replace the add.
      await store.send(
        .repositoriesLoaded(
          Array(store.state.repositories), failures: [], roots: state.repositoryRoots, animated: true,
          readRepositoryIDs: [RemoteRepositoryFixtures.location("/srv/other").id]))
      #expect(store.state.isOpeningRepositories)
      #expect(created(requestID, in: store)?.isLoaded == false)
    }
    await store.send(
      .repositoryManagement(.openRepositoriesFinished([repository], failures: [], roots: state.repositoryRoots)))
    #expect(store.state.repositories[id: repository.id]?.worktrees[id: createdWorktree.id] != nil)
    #expect(store.state.pendingSetupScriptWorktreeIDs.contains(createdWorktree.id))
    #expect(created(requestID, in: store)?.isLoaded == false)
    await store.receive(\.repositoryManagement.openRepositoriesFinished)
    await store.finish()
    #expect(store.state.pendingSetupScriptWorktreeIDs.contains(createdWorktree.id))
    #expect(created(requestID, in: store)?.isLoaded == true)
    #expect(!store.state.isOpeningRepositories)
    #expect(!store.state.needsReloadAfterOpen)
  }

  /// A project removal ends during an add, and its load replaces the load of the add. That
  /// load read the list before the creation ended. It must not clear the deferred reload of
  /// the creation, nor drop the new worktree and close its first tab.
  @Test func aRemovalLoadDuringAnAddCannotDropANewWorktree() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    var state = makeState(repositories: [repository])
    state.isOpeningRepositories = true
    let store = fixture.makeStore(initialState: state)
    let requestID = UUID()
    fixture.holdsNextList.setValue(true)

    await store.send(.repositoryManagement(.repositoryEntryRemoved))
    await fixture.listHeld.waitUntilEntered()
    await store.send(create(requestID: requestID, name: .explicit(createdWorktree.name)))
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.receive(\.reloadRepositories)
    #expect(store.state.needsReloadAfterOpen)

    // Git lists the worktree now; the held read has the list from before.
    let listed = [createdWorktree, mainWorktree]
    fixture.listed.setValue(listed)
    fixture.listHeld.release()
    await store.receive(\.repositoriesLoaded)
    #expect(store.state.repositories[id: repository.id]?.worktrees[id: createdWorktree.id] != nil)
    #expect(store.state.pendingSetupScriptWorktreeIDs.contains(createdWorktree.id))
    #expect(store.state.isOpeningRepositories)
    #expect(created(requestID, in: store)?.isLoaded == false)

    // The new read lists the worktree, and it ends the add.
    await store.receive(\.repositoriesLoaded)
    await store.finish()
    #expect(store.state.repositories[id: repository.id]?.worktrees[id: createdWorktree.id] != nil)
    #expect(store.state.pendingSetupScriptWorktreeIDs.contains(createdWorktree.id))
    #expect(created(requestID, in: store)?.isLoaded == true)
    #expect(!store.state.isOpeningRepositories)
    #expect(!store.state.needsReloadAfterOpen)
  }

  /// A load that started after the creation is applied as it is.
  @Test func aLoadThatStartedAfterACreationIsApplied() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))

    await store.send(create(requestID: UUID(), name: .explicit(createdWorktree.name)))
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.receive(\.repositoriesLoaded)
    await store.finish()
    #expect(store.state.worktreeCreationGeneration == 1)
    #expect(store.state.lastWorktreeCreationGenerations[repository.id] == 1)

    let main = mainWorktree
    fixture.listed.setValue([main])
    await store.send(.reloadRepositories(animated: false))
    await store.receive(\.repositoriesLoaded)
    await store.finish()
    #expect(store.state.repositories[id: repository.id]?.worktrees[id: createdWorktree.id] == nil)
  }

  // MARK: - One creation for a branch name

  /// Two callers ask for the same branch. The second request is refused while the first one
  /// runs, also after the first caller gave up, so git never gets a second creation of the
  /// branch and no cleanup of a loser can remove the worktree of the winner.
  @Test func aSecondCreationOfTheSameBranchIsRefusedWhileTheFirstRuns() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let first = UUID()
    fixture.stream.holdsBeforeFinish.setValue(true)

    await store.send(create(requestID: first, name: .explicit("Topic")))
    await fixture.stream.held.waitUntilEntered()
    let second = UUID()
    await store.send(create(requestID: second, name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    #expect(store.state.backgroundWorktreeCreationOutcomes[second] == .failed(.branchAlreadyExists, outputTail: []))

    // The first caller disconnects. Its creation still holds the name.
    await store.send(.worktreeCreation(.backgroundCreationOutcomeConsumed(first)))
    let third = UUID()
    await store.send(create(requestID: third, name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    #expect(store.state.backgroundWorktreeCreationOutcomes[third] == .failed(.branchAlreadyExists, outputTail: []))

    fixture.stream.held.release()
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()

    #expect(fixture.stream.requests.value.map(\.name) == ["Topic"])
    #expect(fixture.removedWorktrees.value.isEmpty)
    #expect(fixture.delegates.value.filter { $0 == .worktreeCreated }.count == 1)
    #expect(store.state.repositories[id: repository.id]?.worktrees[id: createdWorktree.id] != nil)
    #expect(store.state.worktreeCreationReservations.isEmpty)
    #expect(store.state.pendingWorktrees.isEmpty)
  }

  /// A failed creation holds its name until its cleanup ends: the cleanup removes the
  /// worktree at its destination on its branch, and a new creation of the branch must not
  /// put its worktree there before that.
  @Test func aNameStaysHeldUntilTheCleanupOfAFailedCreationEnds() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.stream.failure.setValue(GitClientError.commandFailed(command: "wt sw", message: "boom"))
    fixture.holdsNextList.setValue(true)
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))

    await store.send(create(requestID: UUID(), name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await fixture.listHeld.waitUntilEntered()
    #expect(store.state.pendingWorktrees.isEmpty)

    let second = UUID()
    await store.send(create(requestID: second, name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    #expect(store.state.backgroundWorktreeCreationOutcomes[second] == .failed(.branchAlreadyExists, outputTail: []))
    #expect(fixture.stream.requests.value.count == 1)

    fixture.listHeld.release()
    await store.receive(\.worktreeCreation.creationCleanupFinished)
    await store.finish()
    #expect(store.state.worktreeCreationReservations.isEmpty)

    // The name is free again.
    fixture.stream.failure.setValue(nil)
    let listed = [createdWorktree, mainWorktree]
    fixture.listed.setValue(listed)
    await store.send(create(requestID: UUID(), name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()
    #expect(fixture.stream.requests.value.count == 2)
    #expect(store.state.worktreeCreationReservations.isEmpty)
  }

  /// A name that Prowl made for a running creation is held as a name that a caller gave.
  @Test func aGeneratedNameIsHeldForLaterCreations() async throws {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    fixture.stream.holdsBeforeFinish.setValue(true)

    await store.send(create(requestID: UUID()))
    await fixture.stream.held.waitUntilEntered()
    let generated = try #require(fixture.stream.requests.value.first?.name)
    let second = UUID()
    await store.send(create(requestID: second, name: .explicit(generated.uppercased())))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)

    #expect(store.state.backgroundWorktreeCreationOutcomes[second] == .failed(.branchAlreadyExists, outputTail: []))
    #expect(fixture.stream.requests.value.count == 1)
    fixture.stream.held.release()
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()
    #expect(store.state.worktreeCreationReservations.isEmpty)
  }

  // MARK: - What a failed creation leaves

  /// `git worktree add -b` makes the branch before it refuses a destination that is a file or
  /// a folder that is not empty. A local creation refuses such a destination before git runs.
  @Test func aDestinationThatIsNotAnEmptyFolderFailsBeforeGitRuns() async throws {
    let parent = FileManager.default.temporaryDirectory.appending(
      path: "prowl-background-destination-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: parent) }
    let destination = parent.appending(path: "topic", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    try Data("kept\n".utf8).write(to: destination.appending(path: "file.txt"))
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let placement = WorktreePlacementOverride(path: parent.path(percentEncoded: false))
    let refused = UUID()

    await store.send(create(requestID: refused, name: .explicit("topic"), placement: placement))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()

    guard
      case .failed(.creationFailed(let description), let outputTail, _) =
        store.state.backgroundWorktreeCreationOutcomes[refused]
    else {
      Issue.record(
        "Expected a failed creation, got \(String(describing: store.state.backgroundWorktreeCreationOutcomes[refused]))"
      )
      return
    }
    #expect(description.contains("is not an empty folder"))
    #expect(outputTail.isEmpty)
    #expect(fixture.stream.requests.value.isEmpty)
    #expect(fixture.branchStartPoints.value.isEmpty)
    #expect(fixture.deletedBranches.value.isEmpty)
    #expect(FileManager.default.fileExists(atPath: destination.appending(path: "file.txt").path(percentEncoded: false)))
    #expect(store.state.worktreeCreationReservations.isEmpty)

    // Git can check out a branch in an empty folder.
    try FileManager.default.removeItem(at: destination.appending(path: "file.txt"))
    await store.send(create(requestID: UUID(), name: .explicit("topic"), placement: placement))
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()
    #expect(fixture.stream.requests.value.map(\.name) == ["topic"])
  }

  /// `git branch` made the branch in this attempt, then `wt` failed (for example in the copy
  /// of files). The cleanup deletes the branch with `git update-ref -d` at the commit that the
  /// attempt made it at, and then removes the upstream config that `git branch` set. `wt`
  /// gets the destination also for the default placement, because it checks out a branch
  /// that exists only at a given path.
  @Test func theCleanupDeletesTheBranchThatTheCreationMade() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.stream.failure.setValue(GitClientError.commandFailed(command: "wt sw", message: "copy failed"))
    // Only the exact ref of the branch keeps it.
    fixture.checkedOutRefs.setValue(["refs/heads/main", "refs/heads/topic-old", "topic"])
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.receive(\.worktreeCreation.creationCleanupFinished)
    await store.finish()

    let request = fixture.stream.requests.value.first
    #expect(request?.directoryOverride == request?.baseDirectory.appending(path: "topic", directoryHint: .isDirectory))
    #expect(fixture.branchStartPoints.value == ["origin/main"])
    #expect(fixture.deletionRequests.value == ["topic at 1111111111111111111111111111111111111111"])
    #expect(fixture.deletedBranches.value == ["topic"])
    #expect(fixture.branchTips.value.isEmpty)
    #expect(fixture.branchConfigs.value.isEmpty)
    guard case .failed(_, _, let keptBranch) = store.state.backgroundWorktreeCreationOutcomes[requestID] else {
      Issue.record("Expected a failed outcome")
      return
    }
    #expect(keptBranch == nil)
    #expect(store.state.worktreeCreationReservations.isEmpty)

    // A creation from the Mac has the same cleanup.
    await store.send(
      .worktreeCreation(
        .createWorktreeInRepository(
          repositoryID: repository.id, nameSource: .explicit("other"), baseRefSource: .repositorySetting,
          fetchRemote: false)))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()
    #expect(fixture.deletedBranches.value == ["topic", "other"])
  }

  /// Another tool makes the branch after the checks of the creation (the review of PR 1252):
  /// that no branch had the name when the creation read the branches is no proof that the
  /// creation made it. `git branch` refuses the name, so the creation fails with
  /// `BRANCH_ALREADY_EXISTS` before `wt` runs, and the cleanup does not delete the branch.
  /// The validation found no such branch, so the attempt cannot tell whose branch it is: the
  /// failure names it, with the error of git.
  @Test func aBranchThatAnotherToolMadeAfterTheChecksIsNotDeleted() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.anotherToolMakesTheBranch.setValue(true)
    // `wt` stops for a branch that exists without a worktree.
    fixture.stream.failure.setValue(
      GitClientError.commandFailed(command: "wt sw", message: "branch exists without worktree: 'topic'"))
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()

    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID]
        == .failed(
          .branchAlreadyExists,
          outputTail: [
            "Git command failed: git branch topic origin/main", "stderr:",
            "fatal: a branch named 'topic' already exists",
          ],
          keptBranch: "topic"))
    #expect(fixture.stream.requests.value.isEmpty)
    #expect(fixture.deletedBranches.value.isEmpty)
    #expect(store.state.worktreeCreationReservations.isEmpty)
  }

  /// `git branch` can fail after it wrote the ref: with `.git/config.lock` held, it cannot
  /// write the upstream config and exits 1 (the review of PR 1252). A branch with the name
  /// then exists: the failure is `BRANCH_ALREADY_EXISTS`, with the error of git and the
  /// branch that can remain, and nothing is deleted.
  @Test func aGitBranchThatFailsAfterItWroteTheRefNamesTheBranch() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.branchCreationFailure.setValue(
      GitClientError.commandFailed(
        command: "git branch topic origin/main",
        message: "stderr:\nerror: could not lock config file .git/config: File exists"))
    fixture.localBranchNamesAfterFirstRead.setValue(["topic"])
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()

    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID]
        == .failed(
          .branchAlreadyExists,
          outputTail: [
            "Git command failed: git branch topic origin/main", "stderr:",
            "error: could not lock config file .git/config: File exists",
          ],
          keptBranch: "topic"))
    #expect(fixture.stream.requests.value.isEmpty)
    #expect(fixture.deletionRequests.value.isEmpty)
    #expect(fixture.deletedBranches.value.isEmpty)
    #expect(store.state.worktreeCreationReservations.isEmpty)
  }

  /// `git branch` failed, and the branches cannot be read after it: the attempt cannot tell
  /// whether git wrote the branch, so the failure names it, with the error of git.
  @Test func aGitBranchFailureWithoutTheBranchesAfterItNamesTheBranch() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.branchCreationFailure.setValue(
      GitClientError.commandFailed(command: "git branch topic origin/main", message: "stderr:\nerror: boom"))
    fixture.failsLaterBranchReads.setValue(true)
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()

    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID]
        == .failed(
          .creationFailed("Git command failed: git branch topic origin/main\nstderr:\nerror: boom"), outputTail: [],
          keptBranch: "topic"))
    #expect(fixture.stream.requests.value.isEmpty)
    #expect(fixture.deletionRequests.value.isEmpty)
  }

  /// Git refused `git branch` for another reason than a name that exists: the creation
  /// failed, and git made no branch, so there is nothing to clean up.
  @Test func aRefusedGitBranchIsACreationFailureWithoutACleanup() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.branchCreationFailure.setValue(
      GitClientError.commandFailed(command: "git branch topic origin/main", message: "stderr:\nfatal: no space"))
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()

    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID]
        == .failed(
          .creationFailed("Git command failed: git branch topic origin/main\nstderr:\nfatal: no space"), outputTail: [])
    )
    #expect(fixture.stream.requests.value.isEmpty)
    #expect(fixture.deletedBranches.value.isEmpty)
    #expect(fixture.removedWorktrees.value.isEmpty)
  }

  /// The connection drops after `git branch` was sent: git can have made the branch. The
  /// creation does not know that it owns the branch, so it keeps it and names it.
  @Test func aBranchWhoseCreationIsNotConfirmedIsKeptAndNamed() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.branchCreationFailure.setValue(RemoteRepositoryHostError.connection(.unreachable))
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()

    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID]
        == .failed(
          .creationFailed(RemoteRepositoryHostError.connection(.unreachable).localizedDescription), outputTail: [],
          keptBranch: "topic"))
    #expect(fixture.stream.requests.value.isEmpty)
    #expect(fixture.deletedBranches.value.isEmpty)
    #expect(store.state.worktreeCreationReservations.isEmpty)
  }

  /// The branch got a commit after the creation made it: it is not at the commit that the
  /// creation made it at, so the cleanup keeps it, and the failure names it.
  @Test func aBranchThatMovedAfterTheCreationMadeItIsKeptAndNamed() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.stream.failure.setValue(GitClientError.commandFailed(command: "wt sw", message: "boom"))
    fixture.movedBranchTip.setValue("9999999999999999999999999999999999999999")
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.receive(\.worktreeCreation.creationCleanupFinished)
    await store.finish()

    #expect(fixture.deletedBranches.value.isEmpty)
    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID]
        == .failed(
          .creationFailed("Git command failed: wt sw\nboom"),
          outputTail: ["Preparing worktree (new branch 'swift-otter')", "fatal: boom"], keptBranch: "topic"))
  }

  /// Another tool puts a commit on the branch after the checks of the cleanup and just
  /// before its deletion (the review of PR 1252). `git update-ref -d` with the old value
  /// refuses a branch that is not at the commit any more, so the branch and the commit stay,
  /// and the failure names the branch. `git branch -D` would delete it.
  @Test func aBranchThatMovesJustBeforeItsDeletionIsKeptAndNamed() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.stream.failure.setValue(GitClientError.commandFailed(command: "wt sw", message: "boom"))
    fixture.tipAtDeletion.setValue("9999999999999999999999999999999999999999")
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.receive(\.worktreeCreation.creationCleanupFinished)
    await store.finish()

    #expect(fixture.deletedBranches.value.isEmpty)
    #expect(fixture.branchTips.value == ["topic": "9999999999999999999999999999999999999999"])
    #expect(fixture.branchConfigs.value == ["topic"])
    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID]
        == .failed(
          .creationFailed("Git command failed: wt sw\nboom"),
          outputTail: ["Preparing worktree (new branch 'swift-otter')", "fatal: boom"], keptBranch: "topic"))
  }

  /// The cleanup keeps a branch that a worktree has checked out, a protected name, and a
  /// branch when it cannot read the worktrees: it does not ask git to delete it.
  @Test(arguments: [KeptBranchCase.checkedOut, .protectedName, .failedWorktreeRead])
  func theCleanupKeepsABranchThatItCannotProveIsFree(_ keptCase: KeptBranchCase) async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.stream.failure.setValue(GitClientError.commandFailed(command: "wt sw", message: "boom"))
    var name = "topic"
    switch keptCase {
    case .checkedOut: fixture.checkedOutRefs.setValue(["refs/heads/main", "refs/heads/topic"])
    case .protectedName: name = "master"
    case .failedWorktreeRead: fixture.failsCheckedOutRead.setValue(true)
    }
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, name: .explicit(name)))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.receive(\.worktreeCreation.creationCleanupFinished)
    await store.finish()

    #expect(fixture.deletionRequests.value.isEmpty)
    #expect(fixture.deletedBranches.value.isEmpty)
    #expect(fixture.branchTips.value[name] == "1111111111111111111111111111111111111111")
    #expect(fixture.branchConfigs.value == [name])
    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID]
        == .failed(
          .creationFailed("Git command failed: wt sw\nboom"),
          outputTail: ["Preparing worktree (new branch 'swift-otter')", "fatal: boom"], keptBranch: name))
  }

  nonisolated enum KeptBranchCase: Sendable, CustomTestStringConvertible {
    case checkedOut, protectedName, failedWorktreeRead
    var testDescription: String {
      switch self {
      case .checkedOut: "checked out"
      case .protectedName: "protected name"
      case .failedWorktreeRead: "failed worktree read"
      }
    }
  }

  /// Another tool makes a branch with the name just after the cleanup deleted the branch of
  /// the attempt. The `branch.<name>` config can be of that branch now, so it stays.
  @Test func theConfigStaysForABranchWithTheNameThatExistsAgain() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.stream.failure.setValue(GitClientError.commandFailed(command: "wt sw", message: "boom"))
    fixture.anotherToolRemakesTheBranch.setValue(true)
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.receive(\.worktreeCreation.creationCleanupFinished)
    await store.finish()

    #expect(fixture.deletedBranches.value == ["topic"])
    #expect(fixture.branchTips.value == ["topic": "8888888888888888888888888888888888888888"])
    #expect(fixture.branchConfigs.value == ["topic"])
    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID]
        == .failed(
          .creationFailed("Git command failed: wt sw\nboom"),
          outputTail: ["Preparing worktree (new branch 'swift-otter')", "fatal: boom"]))
  }

  /// The caller must not get the failure while the cleanup still removes the worktree: a
  /// retry at once would find the folder or the branch of the failed attempt.
  @Test func aFailedBackgroundCreationAnswersAfterItsCleanup() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.stream.failure.setValue(GitClientError.commandFailed(command: "wt sw", message: "boom"))
    fixture.holdsNextList.setValue(true)
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await fixture.listHeld.waitUntilEntered()
    #expect(store.state.backgroundWorktreeCreationOutcomes[requestID] == nil)
    #expect(fixture.deletedBranches.value.isEmpty)

    fixture.listHeld.release()
    await store.receive(\.worktreeCreation.creationCleanupFinished)
    #expect(fixture.deletedBranches.value == ["topic"])
    #expect(
      store.state.backgroundWorktreeCreationOutcomes[requestID]
        == .failed(
          .creationFailed("Git command failed: wt sw\nboom"),
          outputTail: ["Preparing worktree (new branch 'swift-otter')", "fatal: boom"]))
    await store.finish()
  }

  /// A caller that gave up during the cleanup gets no outcome.
  @Test func aFailureAfterTheCallerGaveUpIsNotKept() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.stream.failure.setValue(GitClientError.commandFailed(command: "wt sw", message: "boom"))
    fixture.holdsNextList.setValue(true)
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, name: .explicit("topic")))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await fixture.listHeld.waitUntilEntered()
    await store.send(.worktreeCreation(.backgroundCreationOutcomeConsumed(requestID)))
    fixture.listHeld.release()
    await store.receive(\.worktreeCreation.creationCleanupFinished)
    await store.finish()

    #expect(store.state.backgroundWorktreeCreationOutcomes.isEmpty)
    #expect(store.state.awaitedBackgroundWorktreeCreationIDs.isEmpty)
  }

  // MARK: - Selection after a failure

  /// The person moved to another worktree while the creation ran. The failure changes no
  /// selection, so the app gets no selection change (which would reset the Run Script prompt).
  @Test func aFailureDoesNotReportTheSelectionThatThePersonMadeMeanwhile() async {
    let other = makeWorktree(id: "\(repoRoot)-worktrees/other", name: "other")
    let fixture = Fixture(created: createdWorktree, listed: [other, mainWorktree])
    fixture.stream.failure.setValue(GitClientError.commandFailed(command: "wt sw", message: "boom"))
    fixture.stream.holdsBeforeFinish.setValue(true)
    var state = makeState(repositories: [makeRepository(worktrees: [other, mainWorktree])])
    state.selection = .worktree(mainWorktree.id)
    let store = fixture.makeStore(initialState: state)

    await store.send(create(requestID: UUID()))
    await fixture.stream.held.waitUntilEntered()
    await store.send(.selectWorktree(other.id))
    fixture.delegates.setValue([])
    fixture.stream.held.release()
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()

    #expect(store.state.selection == .worktree(other.id))
    #expect(!fixture.delegates.value.contains(.selectedWorktreeChanged))
  }

  /// The person selected the pending row. The failure removes the row and restores the
  /// selection from before the creation: that is a selection change, and the app gets it once.
  @Test func aFailureReportsTheSelectionThatItRestoredFromThePendingRow() async {
    let fixture = Fixture(created: createdWorktree, listed: [mainWorktree])
    fixture.stream.failure.setValue(GitClientError.commandFailed(command: "wt sw", message: "boom"))
    fixture.stream.holdsBeforeFinish.setValue(true)
    var state = makeState(repositories: [repository])
    state.selection = .worktree(mainWorktree.id)
    let store = fixture.makeStore(initialState: state)

    await store.send(create(requestID: UUID()))
    await fixture.stream.held.waitUntilEntered()
    await store.send(.selectWorktree(store.state.pendingWorktrees[0].id))
    fixture.delegates.setValue([])
    fixture.stream.held.release()
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()

    #expect(store.state.selection == .worktree(mainWorktree.id))
    #expect(fixture.delegates.value.filter { $0 == .selectedWorktreeChanged }.count == 1)
  }

  // MARK: - A branch from HEAD

  /// Without a base ref the branch starts at `HEAD`. A repository without a commit has no
  /// `HEAD` commit: that is a base ref that names no commit, not a failure of git.
  @Test func aBranchFromHeadNeedsACommitAtHead() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    fixture.automaticBaseRef.setValue(nil)
    fixture.commitIDs.setValue([:])
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let refused = UUID()

    await store.send(create(requestID: refused))
    await store.receive(\.worktreeCreation.createRandomWorktreeFailed)
    await store.finish()

    #expect(
      store.state.backgroundWorktreeCreationOutcomes[refused] == .failed(.baseRefNotFound("HEAD"), outputTail: []))
    #expect(fixture.calls.value == ["commit HEAD"])
    #expect(fixture.stream.requests.value.isEmpty)

    // With a commit at `HEAD`, the branch starts at that commit, as `wt` started it.
    fixture.commitIDs.setValue(["HEAD": "2222222222222222222222222222222222222222"])
    let created = UUID()
    await store.send(create(requestID: created))
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()

    #expect(fixture.branchStartPoints.value == ["2222222222222222222222222222222222222222"])
    #expect(fixture.stream.requests.value.map(\.baseRef) == [""])
    #expect(self.created(created, in: store)?.baseRef == "")
  }

  // MARK: - Evidence that the worktree is loaded

  /// A refresh of one remote repository sends a load that carries each other repository
  /// as the state has it. That is no evidence that git lists the new worktree.
  @Test func aLoadThatDidNotReadTheRepositorySettlesNothing() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    var state = makeState(repositories: [makeRepository(worktrees: [createdWorktree, mainWorktree])])
    let requestID = UUID()
    state.awaitedBackgroundWorktreeCreationIDs = [requestID]
    state.backgroundWorktreeCreationOutcomes[requestID] = .created(
      .init(worktree: createdWorktree, repositoryID: repository.id, baseRef: "", fetchFailure: nil))
    let store = fixture.makeStore(initialState: state)

    await store.send(
      .repositoriesLoaded(
        Array(store.state.repositories), failures: [], roots: store.state.repositoryRoots, animated: false,
        readRepositoryIDs: ["ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/other"]))
    #expect(created(requestID, in: store)?.isLoaded == false)

    await store.send(.reloadRepositories(animated: false))
    await store.receive(\.repositoriesLoaded)
    await store.finish()
    #expect(created(requestID, in: store)?.isLoaded == true)
  }

  /// A reload keeps a remote repository as the state has it, and a poll can have removed
  /// the worktree from the state while the load ran. The worktree must be in the state.
  @Test func aKeptRemoteRepositoryWithoutTheWorktreeSettlesNothing() async {
    let root = RemoteRepositoryFixtures.location("/srv/app")
    let main = Worktree(name: "main", detail: "", location: root, repositoryLocation: root)
    let added = Worktree(
      name: "swift-otter", detail: "", location: RemoteRepositoryFixtures.location("/srv/app-worktrees/swift-otter"),
      repositoryLocation: root)
    let current = Repository(location: root, name: "app", worktrees: [main])
    let snapshot = Repository(location: root, name: "app", worktrees: [added, main])
    var state = makeState(repositories: [current])
    let requestID = UUID()
    state.awaitedBackgroundWorktreeCreationIDs = [requestID]
    state.backgroundWorktreeCreationOutcomes[requestID] = .created(
      .init(worktree: added, repositoryID: current.id, baseRef: "", fetchFailure: nil))
    let fixture = Fixture(created: createdWorktree, listed: [])
    let store = fixture.makeStore(initialState: state)

    await store.send(
      .repositoriesLoaded(
        [snapshot], failures: [], roots: [root], animated: false, reusedRemoteRepositoryIDs: [current.id]))
    await store.finish()

    #expect(store.state.repositories[id: current.id]?.worktrees.count == 1)
    #expect(created(requestID, in: store)?.isLoaded == false)
  }

  /// The text for a CLI caller: a failed git command with its output, not the localized
  /// sentence of the alert.
  @Test func theDescriptionOfAFailedGitCommandIsTheCommandAndItsOutput() {
    let failed = GitClientError.commandFailed(command: "git fetch origin", message: "stderr:\nfatal: no route")
    #expect(
      RepositoriesFeature.worktreeCreationErrorDescription(failed)
        == "Git command failed: git fetch origin\nstderr:\nfatal: no route")
    #expect(
      RepositoriesFeature.worktreeCreationErrorDescription(
        RemoteWorktreeCreationError(
          underlying: GitClientError.commandFailed(command: "wt sw", message: ""), addedPath: nil))
        == "Git command failed: wt sw")
    #expect(
      RepositoriesFeature.worktreeCreationErrorDescription(RepositoryHostError.hostProfileMissing(UUID()))
        == "The host of this remote project is missing.")
  }

  // MARK: - Helpers

  nonisolated struct BranchCase: Sendable, CustomTestStringConvertible {
    let name: String
    let isValid: Bool
    let branches: Set<String>
    let failure: WorktreeCreationFailure

    var testDescription: String { "'\(name)' -> \(failure)" }
  }

  private func create(
    requestID: UUID,
    repositoryID: Repository.ID? = nil,
    name: RepositoriesFeature.WorktreeCreationNameSource = .random,
    base: RepositoriesFeature.WorktreeCreationBaseRefSource = .repositorySetting,
    fetch: Bool = false,
    placement: WorktreePlacementOverride = WorktreePlacementOverride()
  ) -> RepositoriesFeature.Action {
    .worktreeCreation(
      .createWorktreeInRepository(
        repositoryID: repositoryID ?? repository.id, nameSource: name, baseRefSource: base, fetchRemote: fetch,
        placement: placement, origin: .background(requestID)))
  }

  private func created(
    _ requestID: UUID, in store: TestStoreOf<RepositoriesFeature>
  ) -> WorktreeCreationOutcome.Created? {
    guard case .created(let created) = store.state.backgroundWorktreeCreationOutcomes[requestID] else { return nil }
    return created
  }

  private func makeWorktree(id: String, name: String) -> Worktree {
    Worktree(
      id: id, name: name, detail: "detail", workingDirectory: URL(fileURLWithPath: id),
      repositoryRootURL: URL(fileURLWithPath: repoRoot))
  }

  private func makeRepository(worktrees: [Worktree]) -> Repository {
    Repository(
      id: repoRoot, rootURL: URL(fileURLWithPath: repoRoot), name: "repo",
      worktrees: IdentifiedArray(uniqueElements: worktrees))
  }

  private func makeState(repositories: [Repository]) -> RepositoriesFeature.State {
    var state = RepositoriesFeature.State()
    state.repositories = IdentifiedArray(uniqueElements: repositories)
    state.repositoryRoots = repositories.map(\.location)
    state.isInitialLoadComplete = true
    state.snapshotPersistencePhase = .active
    return state
  }
}

/// Git in memory for one repository, and a record of what the reducer asked and sent.
private final class Fixture: Sendable {
  enum Delegate: Equatable, Sendable {
    case repositoriesChanged
    case selectedWorktreeChanged
    case worktreeCreated
    case other
  }

  /// The creation stream: it prints `lines`, then fails with `failure` or gives the worktree.
  final class Stream: Sendable {
    let lines = LockIsolated(["Preparing worktree (new branch 'swift-otter')", "fatal: boom"])
    let failure = LockIsolated<GitClientError?>(nil)
    let holdsBeforeFinish = LockIsolated(false)
    let held = HeldLookup()
    let requests = LockIsolated<[GitWorktreeCreateRequest]>([])
  }

  let stream = Stream()
  let listed: LockIsolated<[Worktree]>
  let failsWorktreeList = LockIsolated(false)
  let isValidBranchName = LockIsolated(true)
  let localBranchNames = LockIsolated<Set<String>>([])
  /// The branches from the second read on; nil keeps `localBranchNames`.
  let localBranchNamesAfterFirstRead = LockIsolated<Set<String>?>(nil)
  /// Each read of the branches after the first fails.
  let failsLaterBranchReads = LockIsolated(false)
  let branchReads = LockIsolated(0)
  /// The commit of each ref that names one.
  let commitIDs = LockIsolated(["origin/main": "1111111111111111111111111111111111111111"])
  /// The base ref that the repository gives a creation without one; nil when it has none.
  let automaticBaseRef = LockIsolated<String?>("origin/main")
  /// The next list of worktrees waits until the test releases `listHeld`.
  let holdsNextList = LockIsolated(false)
  let listHeld = HeldLookup()
  let fetchFailure = LockIsolated<String?>(nil)
  /// The fetches and the commit lookups of base refs, in order.
  let calls = LockIsolated<[String]>([])
  /// The start point of each `git branch` that the reducer ran, in order.
  let branchStartPoints = LockIsolated<[String]>([])
  /// The commit of each branch that `git branch` made, by name.
  let branchTips = LockIsolated<[String: String]>([:])
  /// The commit that each branch has when the cleanup reads it; nil reads `branchTips`.
  let movedBranchTip = LockIsolated<String?>(nil)
  /// The commit that another tool puts on the branch after the checks of the cleanup and
  /// just before its deletion; nil leaves the branch as it is.
  let tipAtDeletion = LockIsolated<String?>(nil)
  /// The branches that `git branch` gave a `branch.<name>` config (an upstream), by name.
  let branchConfigs = LockIsolated<Set<String>>([])
  /// The refs that the worktrees have checked out, as `git worktree list --porcelain` gives
  /// them.
  let checkedOutRefs = LockIsolated<Set<String>>([])
  let failsCheckedOutRead = LockIsolated(false)
  /// Each `git update-ref -d` of the cleanup, as `<name> at <commit>`, also a refused one.
  let deletionRequests = LockIsolated<[String]>([])
  /// Another tool makes a branch with the name, with its own config, just after the deletion.
  let anotherToolRemakesTheBranch = LockIsolated(false)
  /// The error of the next `git branch`; nil makes the branch.
  let branchCreationFailure = LockIsolated<(any Error & Sendable)?>(nil)
  /// Another tool makes the branch once, after the checks of the reducer: at its next
  /// `git branch` or `wt`.
  let anotherToolMakesTheBranch = LockIsolated(false)
  let removedWorktrees = LockIsolated<[Worktree.ID]>([])
  /// The branches that the reducer deleted, with `force`.
  let deletedBranches = LockIsolated<[String]>([])
  let delegates = LockIsolated<[Delegate]>([])
  private let created: Worktree

  init(created: Worktree, listed: [Worktree]) {
    self.created = created
    self.listed = LockIsolated(listed)
  }

  /// The branch that another tool makes now, if it makes one.
  nonisolated func anotherToolActs(on name: String) {
    let acts = anotherToolMakesTheBranch.withValue { acts in
      defer { acts = false }
      return acts
    }
    if acts { localBranchNames.withValue { _ = $0.insert(name.lowercased()) } }
  }

  /// `git branch`: it refuses a name that exists, or fails with `branchCreationFailure`;
  /// else it makes the branch at the commit of `startPoint`.
  nonisolated func makeBranch(_ name: String, at startPoint: String) throws {
    anotherToolActs(on: name)
    if localBranchNames.value.contains(name.lowercased()) {
      throw GitClientError.commandFailed(
        command: "git branch \(name) \(startPoint)", message: "stderr:\nfatal: a branch named '\(name)' already exists")
    }
    if let failure = branchCreationFailure.value { throw failure }
    branchStartPoints.withValue { $0.append(startPoint) }
    let commit = commitIDs.value[startPoint] ?? startPoint
    branchTips.withValue { $0[name] = commit }
    // A remote-tracking start point becomes the upstream.
    if startPoint.hasPrefix("origin/") { branchConfigs.withValue { _ = $0.insert(name) } }
  }

  /// `git update-ref --no-deref -d refs/heads/<name> <commit>`: it deletes the branch only
  /// while it is at `commit`, and it leaves the config of the branch.
  nonisolated func deleteBranch(_ name: String, ifAt commit: String) throws {
    if let tip = tipAtDeletion.value { branchTips.withValue { $0[name] = tip } }
    deletionRequests.withValue { $0.append("\(name) at \(commit)") }
    guard let tip = branchTips.value[name], (movedBranchTip.value ?? tip) == commit else {
      throw GitClientError.commandFailed(
        command: "git update-ref --no-deref -d refs/heads/\(name) \(commit)",
        message: "stderr:\nerror: cannot lock ref 'refs/heads/\(name)': is at another commit")
    }
    branchTips.withValue { $0[name] = nil }
    deletedBranches.withValue { $0.append(name) }
    if anotherToolRemakesTheBranch.value {
      branchTips.withValue { $0[name] = "8888888888888888888888888888888888888888" }
      branchConfigs.withValue { _ = $0.insert(name) }
    }
  }

  /// The commit of a branch that `git branch` made, or of a base ref.
  nonisolated func commitID(of ref: String) -> String? {
    if ref.hasPrefix("refs/heads/"), let tip = branchTips.value[String(ref.dropFirst("refs/heads/".count))] {
      return movedBranchTip.value ?? tip
    }
    calls.withValue { $0.append("commit \(ref)") }
    return commitIDs.value[ref]
  }

  /// The git commands of the cleanup of a branch that a creation made.
  @MainActor
  func installBranchCleanup(in gitClient: inout GitClientDependency) {
    let fixture = self
    gitClient.protectedBranchNames = { _ in ["main", "master"] }
    gitClient.checkedOutBranchRefs = { _ in
      if fixture.failsCheckedOutRead.value {
        throw GitClientError.commandFailed(command: "git worktree list --porcelain", message: "no list")
      }
      return fixture.checkedOutRefs.value
    }
    gitClient.deleteBranchIfAt = { name, commit, _ in try fixture.deleteBranch(name, ifAt: commit) }
    gitClient.removeBranchConfig = { name, _ in
      fixture.branchConfigs.withValue { _ = $0.remove(name) }
    }
  }

  @MainActor
  func makeStore(initialState: RepositoriesFeature.State) -> TestStoreOf<RepositoriesFeature> {
    let fixture = self
    let created = created
    let roots = initialState.repositories.map { PersistedRepositoryEntry(path: $0.id, kind: $0.kind) }
    let store = TestStore(initialState: initialState) {
      DelegateRecordingRepositoriesFeature { delegate in
        fixture.delegates.withValue {
          switch delegate {
          case .repositoriesChanged: $0.append(.repositoriesChanged)
          case .selectedWorktreeChanged: $0.append(.selectedWorktreeChanged)
          case .worktreeCreated: $0.append(.worktreeCreated)
          default: $0.append(.other)
          }
        }
      }
    } withDependencies: {
      $0.uuid = .incrementing
      $0.repositoryPersistence.loadRepositoryEntries = { roots }
      $0.repositoryPersistence.saveRepositorySnapshot = { _ in }
      $0.repositoryIconDetector.detect = { _ in nil }
      $0.gitClient.localBranchNames = { _ in
        let read = fixture.branchReads.withValue { count in
          count += 1
          return count
        }
        if read > 1, fixture.failsLaterBranchReads.value {
          throw GitClientError.commandFailed(command: "git for-each-ref", message: "no branches")
        }
        if read > 1, let later = fixture.localBranchNamesAfterFirstRead.value { return later }
        return fixture.localBranchNames.value
      }
      $0.gitClient.createBranch = { name, _, startPoint in try fixture.makeBranch(name, at: startPoint) }
      $0.gitClient.isValidBranchName = { _, _ in fixture.isValidBranchName.value }
      $0.gitClient.isBareRepository = { _ in false }
      $0.gitClient.automaticWorktreeBaseRef = { _ in fixture.automaticBaseRef.value }
      $0.gitClient.remoteNames = { _ in ["origin"] }
      $0.gitClient.fetchRemote = { remote, _ in
        fixture.calls.withValue { $0.append("fetch \(remote)") }
        if let message = fixture.fetchFailure.value {
          throw NSError(domain: "git", code: 128, userInfo: [NSLocalizedDescriptionKey: message])
        }
      }
      $0.gitClient.commitID = { ref, _ in fixture.commitID(of: ref) }
      $0.gitClient.ignoredFileCount = { _ in 0 }
      $0.gitClient.untrackedFileCount = { _ in 0 }
      $0.gitClient.pruneWorktrees = { _ in }
      $0.gitClient.removeWorktree = { worktree, _ in
        fixture.removedWorktrees.withValue { $0.append(worktree.id) }
        return worktree.localURL ?? URL(fileURLWithPath: "/")
      }
      // `git branch -D` deletes the branch at any commit.
      $0.gitClient.deleteLocalBranch = { name, _, force in
        if let tip = fixture.tipAtDeletion.value { fixture.branchTips.withValue { $0[name] = tip } }
        fixture.deletedBranches.withValue { $0.append(force ? "\(name) (force)" : name) }
        fixture.branchTips.withValue { $0[name] = nil }
        return .deleted
      }
      fixture.installBranchCleanup(in: &$0.gitClient)
      $0.gitClient.worktrees = { _ in
        let holds = fixture.holdsNextList.withValue { holds in
          defer { holds = false }
          return holds
        }
        // The list as git had it when the read started.
        let listed = fixture.listed.value
        if holds { await fixture.listHeld.hold() }
        if fixture.failsWorktreeList.value {
          throw GitClientError.commandFailed(command: "wt ls", message: "no list")
        }
        return listed
      }
      $0.gitClient.createWorktreeStream = { request in
        fixture.anotherToolActs(on: request.name)
        fixture.stream.requests.withValue { $0.append(request) }
        return AsyncThrowingStream { continuation in
          let task = Task {
            for line in fixture.stream.lines.value {
              continuation.yield(.outputLine(ShellStreamLine(source: .stderr, text: line)))
            }
            if fixture.stream.holdsBeforeFinish.value { await fixture.stream.held.hold() }
            if let failure = fixture.stream.failure.value {
              continuation.finish(throwing: failure)
            } else {
              continuation.yield(.finished(created))
              continuation.finish()
            }
          }
          continuation.onTermination = { _ in task.cancel() }
        }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.timeout = .realWorkTestStoreTimeout
    return store
  }
}

/// The repositories reducer, with a record of each delegate action that it sends.
private struct DelegateRecordingRepositoriesFeature: Reducer {
  let record: @Sendable (RepositoriesFeature.Delegate) -> Void

  var body: some Reducer<RepositoriesFeature.State, RepositoriesFeature.Action> {
    Reduce { _, action in
      if case .delegate(let delegate) = action { record(delegate) }
      return .none
    }
    RepositoriesFeature()
  }
}
