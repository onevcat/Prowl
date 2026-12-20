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
@Suite(.dependencies, .dependency(\.continuousClock, ImmediateClock()))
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
    await store.finish()

    guard case .failed(_, let outputTail) = store.state.backgroundWorktreeCreationOutcomes[requestID] else {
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
    #expect(store.state.alert == nil)
  }

  @Test func aBaseRefThatStartsWithADashGoesToGitAsItsCommit() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    fixture.commitIDs.setValue(["--detach": "0123456789abcdef0123456789abcdef01234567"])
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))
    let requestID = UUID()

    await store.send(create(requestID: requestID, base: .explicit("--detach")))
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()

    #expect(fixture.stream.requests.value.map(\.baseRef) == ["0123456789abcdef0123456789abcdef01234567"])
    guard case .created(let created) = store.state.backgroundWorktreeCreationOutcomes[requestID] else {
      Issue.record("Expected a created outcome")
      return
    }
    #expect(created.baseRef == "--detach")
  }

  @Test func aBaseRefWithACommitGoesToGitAsItIs() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    let store = fixture.makeStore(initialState: makeState(repositories: [repository]))

    await store.send(create(requestID: UUID(), base: .explicit("origin/main")))
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()

    #expect(fixture.stream.requests.value.map(\.baseRef) == ["origin/main"])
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

  /// A creation from the Mac is as it was: it selects the row, focuses the first tab, shows
  /// an alert for a failure, makes no check of the base ref, and keeps no outcome.
  @Test func aCreationFromTheMacIsAsItWas() async {
    let fixture = Fixture(created: createdWorktree, listed: [createdWorktree, mainWorktree])
    fixture.commitIDs.setValue([:])
    var state = makeState(repositories: [repository])
    state.selection = .worktree(mainWorktree.id)
    let store = fixture.makeStore(initialState: state)

    await store.send(
      .worktreeCreation(
        .createWorktreeInRepository(
          repositoryID: repository.id, nameSource: .random, baseRefSource: .explicit("origin/gone"),
          fetchRemote: false)))
    #expect(store.state.selection == .worktree(store.state.pendingWorktrees[0].id))
    await store.receive(\.worktreeCreation.createRandomWorktreeSucceeded)
    await store.finish()

    #expect(store.state.selection == .worktree(createdWorktree.id))
    #expect(store.state.pendingTerminalFocusWorktreeIDs.contains(createdWorktree.id))
    #expect(store.state.pendingSetupScriptWorktreeIDs.contains(createdWorktree.id))
    #expect(fixture.calls.value.isEmpty)
    #expect(fixture.stream.requests.value.map(\.baseRef) == ["origin/gone"])
    #expect(store.state.backgroundWorktreeCreationOutcomes.isEmpty)
    #expect(store.state.awaitedBackgroundWorktreeCreationIDs.isEmpty)
    #expect(fixture.delegates.value == [.repositoriesChanged, .selectedWorktreeChanged, .worktreeCreated])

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
    fetch: Bool = false
  ) -> RepositoriesFeature.Action {
    .worktreeCreation(
      .createWorktreeInRepository(
        repositoryID: repositoryID ?? repository.id, nameSource: name, baseRefSource: base, fetchRemote: fetch,
        origin: .background(requestID)))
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
  /// The commit of each ref that names one.
  let commitIDs = LockIsolated(["origin/main": "1111111111111111111111111111111111111111"])
  let fetchFailure = LockIsolated<String?>(nil)
  /// The fetches and the commit lookups, in order.
  let calls = LockIsolated<[String]>([])
  let removedWorktrees = LockIsolated<[Worktree.ID]>([])
  let delegates = LockIsolated<[Delegate]>([])
  private let created: Worktree

  init(created: Worktree, listed: [Worktree]) {
    self.created = created
    self.listed = LockIsolated(listed)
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
      $0.gitClient.localBranchNames = { _ in fixture.localBranchNames.value }
      $0.gitClient.isValidBranchName = { _, _ in fixture.isValidBranchName.value }
      $0.gitClient.isBareRepository = { _ in false }
      $0.gitClient.automaticWorktreeBaseRef = { _ in "origin/main" }
      $0.gitClient.remoteNames = { _ in ["origin"] }
      $0.gitClient.fetchRemote = { remote, _ in
        fixture.calls.withValue { $0.append("fetch \(remote)") }
        if let message = fixture.fetchFailure.value {
          throw NSError(domain: "git", code: 128, userInfo: [NSLocalizedDescriptionKey: message])
        }
      }
      $0.gitClient.commitID = { ref, _ in
        fixture.calls.withValue { $0.append("commit \(ref)") }
        return fixture.commitIDs.value[ref]
      }
      $0.gitClient.ignoredFileCount = { _ in 0 }
      $0.gitClient.untrackedFileCount = { _ in 0 }
      $0.gitClient.pruneWorktrees = { _ in }
      $0.gitClient.removeWorktree = { worktree, _ in
        fixture.removedWorktrees.withValue { $0.append(worktree.id) }
        return worktree.localURL ?? URL(fileURLWithPath: "/")
      }
      $0.gitClient.worktrees = { _ in
        if fixture.failsWorktreeList.value {
          throw GitClientError.commandFailed(command: "wt ls", message: "no list")
        }
        return fixture.listed.value
      }
      $0.gitClient.createWorktreeStream = { request in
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
