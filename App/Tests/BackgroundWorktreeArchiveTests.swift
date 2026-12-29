import ComposableArchitecture
import ConcurrencyExtras
import DependenciesTestSupport
import Foundation
import IdentifiedCollections
import Sharing
import Testing

@testable import Prowl

/// An archive for a caller that waits (docs-ai 013.003): it runs the archive of the app,
/// reports an outcome, shows no alert and no toast, keeps an alert that shows, and leaves
/// nothing in the state when the caller gives up.
@MainActor
@Suite(.dependencies, .timeLimit(.minutes(1)))
struct BackgroundWorktreeArchiveTests {
  private let repoRoot = "/tmp/prowl-background-archive/repo"
  private var main: Worktree { makeWorktree(id: repoRoot, name: "main") }
  private var topic: Worktree { makeWorktree(id: "\(repoRoot)-worktrees/topic", name: "topic") }
  private var other: Worktree { makeWorktree(id: "\(repoRoot)-worktrees/other", name: "other") }
  private var repository: Repository { makeRepository(worktrees: [topic, other, main]) }

  /// An alert of the person, which a background archive must not close or replace.
  private var alertOfThePerson: AlertState<RepositoriesFeature.Alert> {
    AlertState { TextState("An alert of the person") }
  }

  private func makeLoadedState(selection: Worktree.ID? = nil, script: String? = "make clean")
    -> RepositoriesFeature.State
  {
    var state = RepositoriesFeature.State()
    state.repositories = [repository]
    state.repositoryRoots = [repository.location]
    state.isInitialLoadComplete = true
    state.snapshotPersistencePhase = .active
    state.selection = .worktree(selection ?? main.id)
    state.alert = alertOfThePerson
    if let script {
      @Shared(.repositorySettings(repository.location)) var repositorySettings
      $repositorySettings.withLock { $0.archiveScript = script }
    }
    return state
  }

  private func archive(_ requestID: UUID, _ worktree: Worktree? = nil, repositoryID: Repository.ID? = nil)
    -> RepositoriesFeature.Action
  {
    .worktreeLifecycle(
      .archiveWorktreeInBackground(
        requestID: requestID, (worktree ?? topic).id, repositoryID ?? repository.id))
  }

  @Test func aMissionCannotStartBetweenArchiveAndApply() {
    let feature = RepositoriesFeature()
    for hasScript in [false, true] {
      var state = makeLoadedState(script: hasScript ? "make clean" : "")
      _ = feature.reduceWorktreeLifecycle(state: &state, action: .archiveWorktreeConfirmed(topic.id, repository.id))
      if hasScript {
        _ = feature.reduceWorktreeLifecycle(
          state: &state, action: .archiveScriptSucceeded(worktreeID: topic.id, repositoryID: repository.id))
      }
      #expect(state.archivingWorktreeIDs.contains(topic.id))
    }
  }

  // MARK: - The archive

  @Test func aBackgroundArchiveRunsTheScriptAndKeepsWhatThePersonSees() async {
    let fixture = ArchiveFixture()
    fixture.script.holdsBeforeEnd.setValue(true)
    let store = fixture.makeStore(initialState: makeLoadedState())
    let requestID = UUID()

    await store.send(archive(requestID))
    await fixture.script.held.waitUntilEntered()

    // The row shows the archive script, as for an archive in the app.
    #expect(store.state.archivingWorktreeIDs == [topic.id])
    #expect(store.state.archiveScriptProgressByWorktreeID[topic.id] != nil)
    #expect(store.state.backgroundWorktreeArchiveOutcomes.isEmpty)
    #expect(store.state.alert == alertOfThePerson)

    fixture.script.held.release()
    await store.receive(\.worktreeLifecycle.archiveWorktreeApply)
    await store.finish()

    #expect(store.state.archivedWorktrees.map(\.id) == [topic.id])
    #expect(store.state.archivingWorktreeIDs.isEmpty)
    #expect(store.state.backgroundWorktreeArchiveOutcomes[requestID] == .archived(.init()))
    #expect(store.state.alert == alertOfThePerson)
    #expect(store.state.statusToast == nil)
    #expect(store.state.selection == .worktree(main.id))
    #expect(fixture.script.directories.value == [topic.id])
    #expect(fixture.savedLists.value == [[topic.id]])
    // The terminals close through the same delegate as for an archive in the app.
    #expect(fixture.delegates.value == [.repositoriesChanged])
    #expect(store.state.backgroundWorktreeArchives.isEmpty)

    await store.send(.worktreeLifecycle(.backgroundArchiveOutcomeConsumed(requestID)))
    #expect(store.state.backgroundWorktreeArchiveOutcomes.isEmpty)
    #expect(store.state.awaitedBackgroundWorktreeArchiveIDs.isEmpty)
  }

  /// The outcome says that the worktree is in the archived list. The save ends later, with
  /// no action of its own: the caller reads the saved list (an archive of the app is the same).
  @Test func theOutcomeDoesNotWaitForTheSaveOfTheList() async {
    let fixture = ArchiveFixture()
    fixture.holdsSave.setValue(true)
    let store = fixture.makeStore(initialState: makeLoadedState(script: nil))
    let requestID = UUID()

    await store.send(archive(requestID))
    await store.receive(\.worktreeLifecycle.archiveWorktreeApply)
    await fixture.saveHeld.waitUntilEntered()
    #expect(store.state.backgroundWorktreeArchiveOutcomes[requestID] == .archived(.init()))
    #expect(store.state.archivedWorktrees.map(\.id) == [topic.id])
    #expect(fixture.script.directories.value.isEmpty)
    #expect(fixture.savedLists.value.isEmpty)

    fixture.saveHeld.release()
    await store.finish()
    #expect(fixture.savedLists.value == [[topic.id]])
    #expect(store.state.backgroundWorktreeArchiveOutcomes[requestID] == .archived(.init()))
  }

  /// Two archives close together. Each save writes the whole list in its own effect, so a
  /// save that ends late must not write the older list over the newer one.
  @Test func twoArchivesCloseTogetherKeepBothInTheSavedList() async {
    let fixture = ArchiveFixture()
    fixture.holdsNextSave.setValue(true)
    let store = fixture.makeStore(initialState: makeLoadedState(script: nil))

    await store.send(archive(UUID(), topic))
    await store.receive(\.worktreeLifecycle.archiveWorktreeApply)
    await fixture.nextSaveHeld.waitUntilEntered()
    await store.send(archive(UUID(), other))
    await store.receive(\.worktreeLifecycle.archiveWorktreeApply)
    await waitUntil { fixture.savedLists.value.contains([topic.id, other.id]) }
    // The first save ends after the second one.
    fixture.nextSaveHeld.release()
    await store.finish()

    #expect(store.state.archivedWorktrees.map(\.id) == [topic.id, other.id])
    #expect(fixture.savedLists.value == [[topic.id, other.id]])
  }

  @Test func theArchiveOfTheSelectedWorktreeMovesTheSelectionAsInTheApp() async {
    let fixture = ArchiveFixture()
    let store = fixture.makeStore(initialState: makeLoadedState(selection: topic.id))

    await store.send(archive(UUID()))
    await store.receive(\.worktreeLifecycle.archiveWorktreeApply)
    await store.finish()

    #expect(store.state.selection != .worktree(topic.id))
    #expect(store.state.selection != nil)
    #expect(fixture.delegates.value.filter { $0 == .selectedWorktreeChanged }.count == 1)
    #expect(store.state.alert == alertOfThePerson)
  }

  @Test func aFailedScriptArchivesNothingAndShowsNoAlert() async {
    let fixture = ArchiveFixture()
    fixture.script.lines.setValue((1...25).map { "line \($0)" })
    fixture.script.exitCode.setValue(7)
    let store = fixture.makeStore(initialState: makeLoadedState())
    let requestID = UUID()

    await store.send(archive(requestID))
    await store.receive(\.worktreeLifecycle.archiveScriptFailed)
    await store.finish()

    #expect(
      store.state.backgroundWorktreeArchiveOutcomes[requestID]
        == .failed(.scriptFailed(exitCode: 7), outputTail: (6...25).map { "line \($0)" }))
    #expect(store.state.archivedWorktrees.isEmpty)
    #expect(store.state.archivingWorktreeIDs.isEmpty)
    #expect(store.state.archiveScriptProgressByWorktreeID.isEmpty)
    #expect(store.state.alert == alertOfThePerson)
    #expect(fixture.savedLists.value.isEmpty)
    // No terminal closes: nothing told the app that the repositories changed.
    #expect(fixture.delegates.value.isEmpty)
    #expect(store.state.backgroundWorktreeArchives.isEmpty)
  }

  @Test func anArchivedWorktreeIsASuccessWithoutAScript() async {
    let fixture = ArchiveFixture()
    var state = makeLoadedState()
    state.archivedWorktrees = [ArchivedWorktree(id: topic.id, archivedAt: Date(timeIntervalSince1970: 1))]
    let store = fixture.makeStore(initialState: state)
    let requestID = UUID()

    await store.send(archive(requestID))
    await store.finish()

    #expect(
      store.state.backgroundWorktreeArchiveOutcomes[requestID]
        == .archived(.init(alreadyArchived: true)))
    #expect(fixture.script.directories.value.isEmpty)
    #expect(fixture.savedLists.value.isEmpty)
    #expect(store.state.archivedWorktrees.count == 1)
    #expect(store.state.alert == alertOfThePerson)
  }

  // MARK: - Refusals

  @Test func eachRefusalHasItsReasonAndNoEffect() async {
    let plain = Repository(
      id: "/tmp/prowl-background-archive/notes",
      rootURL: URL(fileURLWithPath: "/tmp/prowl-background-archive/notes"),
      name: "notes", kind: .plain, worktrees: [])
    let leaving = Repository(
      id: "/tmp/prowl-background-archive/leaving",
      rootURL: URL(fileURLWithPath: "/tmp/prowl-background-archive/leaving"), name: "leaving",
      worktrees: [
        Worktree(
          id: "/tmp/prowl-background-archive/leaving-wt", name: "gone", detail: "",
          workingDirectory: URL(fileURLWithPath: "/tmp/prowl-background-archive/leaving-wt"),
          repositoryRootURL: URL(fileURLWithPath: "/tmp/prowl-background-archive/leaving"))
      ])
    var state = makeLoadedState()
    state.repositories.append(plain)
    state.repositories.append(leaving)
    state.removingRepositoryIDs = [leaving.id]
    state.deletingWorktreeIDs = [other.id]
    let fixture = ArchiveFixture()
    let store = fixture.makeStore(initialState: state)
    let cases = [
      Refusal(main.id, repository.id, .mainWorktree),
      Refusal(plain.id, plain.id, .notGitRepository),
      Refusal("\(repoRoot)-worktrees/missing", repository.id, .worktreeNotFound),
      Refusal(topic.id, "/tmp/prowl-background-archive/unknown", .worktreeNotFound),
      Refusal(other.id, repository.id, .deleting),
      Refusal("/tmp/prowl-background-archive/leaving-wt", leaving.id, .repositoryBeingRemoved),
    ]

    for refusal in cases {
      let requestID = UUID()
      #expect(
        store.state.worktreeArchiveReadiness(worktreeID: refusal.worktreeID, repositoryID: refusal.repositoryID)
          == .refused(refusal.failure))
      await store.send(
        .worktreeLifecycle(
          .archiveWorktreeInBackground(requestID: requestID, refusal.worktreeID, refusal.repositoryID)))
      #expect(store.state.backgroundWorktreeArchiveOutcomes[requestID] == .failed(refusal.failure, outputTail: []))
    }
    await store.finish()

    #expect(store.state.worktreeArchiveReadiness(worktreeID: topic.id, repositoryID: repository.id) == .ready)
    #expect(store.state.archivedWorktrees.isEmpty)
    #expect(store.state.archivingWorktreeIDs.isEmpty)
    #expect(store.state.backgroundWorktreeArchives.isEmpty)
    #expect(store.state.alert == alertOfThePerson)
    #expect(fixture.script.directories.value.isEmpty)
    #expect(fixture.delegates.value.isEmpty)
  }

  /// A `worktree create` made the worktree and still waits for its load or its first tab.
  /// An archive then is refused, in the app as for the CLI, and the creation is as it was.
  @Test func aWorktreeThatACreationStillSetsUpIsRefused() async {
    var state = makeLoadedState()
    let creationID = UUID()
    state.awaitedBackgroundWorktreeCreationIDs = [creationID]
    state.backgroundWorktreeCreationOutcomes[creationID] = .created(
      .init(worktree: topic, repositoryID: repository.id, baseRef: "", fetchFailure: nil))
    let fixture = ArchiveFixture()
    let store = fixture.makeStore(initialState: state)
    let requestID = UUID()

    #expect(
      store.state.worktreeArchiveReadiness(worktreeID: topic.id, repositoryID: repository.id) == .refused(.creating))
    await store.send(archive(requestID))
    #expect(store.state.backgroundWorktreeArchiveOutcomes[requestID] == .failed(.creating, outputTail: []))
    await store.send(.worktreeLifecycle(.requestArchiveWorktree(topic.id, repository.id)))
    #expect(store.state.alert == alertOfThePerson)
    // Another worktree of the repository is not held.
    #expect(store.state.worktreeArchiveReadiness(worktreeID: other.id, repositoryID: repository.id) == .ready)
    await store.finish()
    #expect(store.state.archivedWorktrees.isEmpty)
    #expect(fixture.script.directories.value.isEmpty)

    // Once the creation has answered, the archive can start.
    await store.send(.worktreeCreation(.backgroundCreationOutcomeConsumed(creationID)))
    #expect(store.state.worktreeArchiveReadiness(worktreeID: topic.id, repositoryID: repository.id) == .ready)
  }

  // MARK: - Remote worktrees

  /// The app does not run the archive script on a remote host. A background archive
  /// archives without a toast, and says when a script of the repository did not run.
  @Test(arguments: [true, false])
  func aRemoteWorktreeIsArchivedWithoutItsScript(hasScript: Bool) async {
    let root = RemoteRepositoryFixtures.location("/srv/app")
    let remoteMain = Worktree(name: "main", detail: "", location: root, repositoryLocation: root)
    let remoteTopic = Worktree(
      name: "topic", detail: "", location: RemoteRepositoryFixtures.location("/srv/app-worktrees/topic"),
      repositoryLocation: root)
    let remote = Repository(location: root, name: "app", worktrees: [remoteTopic, remoteMain])
    var state = makeLoadedState(script: nil)
    state.repositories = [remote]
    state.repositoryRoots = [root]
    if hasScript {
      @Shared(.repositorySettings(root)) var repositorySettings
      $repositorySettings.withLock { $0.archiveScript = "make clean" }
    }
    let fixture = ArchiveFixture()
    let store = fixture.makeStore(initialState: state)
    let requestID = UUID()

    await store.send(
      .worktreeLifecycle(.archiveWorktreeInBackground(requestID: requestID, remoteTopic.id, remote.id)))
    await store.receive(\.worktreeLifecycle.archiveWorktreeApply)
    await store.finish()

    #expect(
      store.state.backgroundWorktreeArchiveOutcomes[requestID]
        == .archived(.init(skippedArchiveScript: hasScript)))
    #expect(store.state.archivedWorktrees.map(\.id) == [remoteTopic.id])
    #expect(store.state.statusToast == nil)
    #expect(fixture.script.directories.value.isEmpty)
    #expect(store.state.alert == alertOfThePerson)
  }

  // MARK: - The caller gives up

  @Test func anOutcomeThatNobodyWaitsForIsNotKept() async {
    let fixture = ArchiveFixture()
    fixture.script.holdsBeforeEnd.setValue(true)
    let store = fixture.makeStore(initialState: makeLoadedState())
    let requestID = UUID()

    await store.send(archive(requestID))
    await fixture.script.held.waitUntilEntered()
    #expect(store.state.awaitedBackgroundWorktreeArchiveIDs == [requestID])
    await store.send(.worktreeLifecycle(.backgroundArchiveOutcomeConsumed(requestID)))
    fixture.script.held.release()
    await store.receive(\.worktreeLifecycle.archiveWorktreeApply)
    await store.finish()

    // The archive ends as if the caller waited: no alert, the worktree is archived.
    #expect(store.state.archivedWorktrees.map(\.id) == [topic.id])
    #expect(store.state.backgroundWorktreeArchiveOutcomes.isEmpty)
    #expect(store.state.awaitedBackgroundWorktreeArchiveIDs.isEmpty)
    #expect(store.state.backgroundWorktreeArchives.isEmpty)
    #expect(store.state.alert == alertOfThePerson)
  }

  /// The caller left, and the script fails: still no alert for an archive that nobody at
  /// the Mac started.
  @Test func aFailureAfterTheCallerLeftShowsNoAlert() async {
    let fixture = ArchiveFixture()
    fixture.script.holdsBeforeEnd.setValue(true)
    fixture.script.exitCode.setValue(3)
    let store = fixture.makeStore(initialState: makeLoadedState())
    let requestID = UUID()

    await store.send(archive(requestID))
    await fixture.script.held.waitUntilEntered()
    await store.send(.worktreeLifecycle(.backgroundArchiveOutcomeConsumed(requestID)))
    fixture.script.held.release()
    await store.receive(\.worktreeLifecycle.archiveScriptFailed)
    await store.finish()

    #expect(store.state.alert == alertOfThePerson)
    #expect(store.state.backgroundWorktreeArchiveOutcomes.isEmpty)
    #expect(store.state.backgroundWorktreeArchives.isEmpty)
    #expect(store.state.archivedWorktrees.isEmpty)
  }

  // MARK: - One archive for a worktree

  /// A second request, from the CLI or from the app, while the script runs: the script
  /// runs once, and each request keeps its own outcome.
  @Test func aSecondRequestDoesNotRunTheScriptAgain() async {
    let fixture = ArchiveFixture()
    fixture.script.holdsBeforeEnd.setValue(true)
    let store = fixture.makeStore(initialState: makeLoadedState())
    let first = UUID()
    let second = UUID()

    await store.send(archive(first))
    await fixture.script.held.waitUntilEntered()
    await store.send(archive(second))
    #expect(store.state.backgroundWorktreeArchiveOutcomes[second] == .failed(.archiving, outputTail: []))
    #expect(store.state.backgroundWorktreeArchiveOutcomes[first] == nil)
    // The person confirms an archive of the same worktree in the app.
    await store.send(.worktreeLifecycle(.archiveWorktreeConfirmed(topic.id, repository.id)))
    #expect(store.state.backgroundWorktreeArchives[topic.id]?.requestID == first)

    fixture.script.held.release()
    await store.receive(\.worktreeLifecycle.archiveWorktreeApply)
    await store.finish()

    #expect(fixture.script.directories.value == [topic.id])
    #expect(store.state.backgroundWorktreeArchiveOutcomes[first] == .archived(.init()))
    #expect(store.state.backgroundWorktreeArchiveOutcomes[second] == .failed(.archiving, outputTail: []))
    #expect(store.state.archivedWorktrees.map(\.id) == [topic.id])
  }

  /// The archive of the app runs. A request from the CLI is refused, and the failure of
  /// the script is the alert of the app, not the outcome of the request.
  @Test func aSecondRequestWithoutAScriptFindsTheWorktreeArchived() async {
    // Without a script no archiving set holds the worktree. The archive of the first
    // request is in the state before the second request starts, so nothing runs twice.
    let fixture = ArchiveFixture()
    fixture.holdsSave.setValue(true)
    let store = fixture.makeStore(initialState: makeLoadedState(script: nil))
    let first = UUID()
    let second = UUID()

    await store.send(archive(first))
    await store.receive(\.worktreeLifecycle.archiveWorktreeApply)
    await fixture.saveHeld.waitUntilEntered()
    await store.send(archive(second))
    fixture.saveHeld.release()
    await store.finish()

    #expect(store.state.backgroundWorktreeArchiveOutcomes[first] == .archived(.init()))
    #expect(
      store.state.backgroundWorktreeArchiveOutcomes[second]
        == .archived(.init(alreadyArchived: true)))
    #expect(store.state.archivedWorktrees.map(\.id) == [topic.id])
    #expect(fixture.savedLists.value.count == 1)
    #expect(store.state.backgroundWorktreeArchives.isEmpty)
  }

  @Test func anArchiveOfTheAppKeepsItsAlert() async {
    let fixture = ArchiveFixture()
    fixture.script.holdsBeforeEnd.setValue(true)
    fixture.script.exitCode.setValue(7)
    var state = makeLoadedState()
    state.alert = nil
    let store = fixture.makeStore(initialState: state)
    let requestID = UUID()

    await store.send(.worktreeLifecycle(.archiveWorktreeConfirmed(topic.id, repository.id)))
    await fixture.script.held.waitUntilEntered()
    await store.send(archive(requestID))
    #expect(store.state.backgroundWorktreeArchiveOutcomes[requestID] == .failed(.archiving, outputTail: []))
    #expect(store.state.backgroundWorktreeArchives.isEmpty)

    fixture.script.held.release()
    await store.receive(\.worktreeLifecycle.archiveScriptFailed)
    await store.finish()

    #expect(store.state.alert != nil)
    #expect(store.state.backgroundWorktreeArchiveOutcomes[requestID] == .failed(.archiving, outputTail: []))
    #expect(fixture.script.directories.value == [topic.id])
  }

  /// The cleanup sheet archives worktrees in a batch and keeps an outcome for each. An
  /// archive of the CLI and the sheet do not take the outcome of each other.
  @Test func theCleanupSheetAndABackgroundArchiveKeepTheirOwnOutcomes() async {
    let fixture = ArchiveFixture()
    fixture.script.holdsBeforeEnd.setValue(true)
    fixture.script.exitCode.setValue(7)
    var state = makeLoadedState()
    state.mergedWorktreeCleanup = MergedWorktreeCleanup(
      repositoryID: repository.id, repositoryName: repository.name,
      items: [cleanupItem(topic), cleanupItem(other)], deleteBranch: false)
    let store = fixture.makeStore(initialState: state)
    let requestID = UUID()

    // The CLI archives `topic`; then the sheet starts for `topic` and `other`.
    await store.send(archive(requestID))
    await fixture.script.held.waitUntilEntered()
    await store.send(.mergedWorktreeCleanup(.archiveSelected))
    #expect(store.state.mergedWorktreeCleanup?.items[id: topic.id]?.outcome == .skipped)

    // The scripts of `topic` (the CLI) and of `other` (the sheet) fail.
    fixture.script.held.release()
    await store.receive(\.worktreeLifecycle.archiveScriptFailed)
    await store.receive(\.worktreeLifecycle.archiveScriptFailed)
    await store.finish()

    #expect(
      store.state.backgroundWorktreeArchiveOutcomes[requestID] == .failed(.scriptFailed(exitCode: 7), outputTail: []))
    #expect(store.state.mergedWorktreeCleanup?.items[id: topic.id]?.outcome == .skipped)

    // The sheet ran the script for `other`, and it failed there too: that is the outcome
    // of the sheet. A later request of the CLI for `other` runs the script again, and its
    // failure is the outcome of the request; the outcome of the sheet stays.
    let otherOutcome = store.state.mergedWorktreeCleanup?.items[id: other.id]?.outcome
    #expect(otherOutcome != nil && otherOutcome != .skipped)
    let later = UUID()
    await store.send(archive(later, other))
    await store.receive(\.worktreeLifecycle.archiveScriptFailed)
    await store.finish()
    #expect(store.state.mergedWorktreeCleanup?.items[id: other.id]?.outcome == otherOutcome)
    #expect(store.state.backgroundWorktreeArchiveOutcomes[later] == .failed(.scriptFailed(exitCode: 7), outputTail: []))
    // The sheet is an archive of the app, which closed the alert; no failure opened a new one.
    #expect(store.state.alert == nil)
  }

  // MARK: - An archive that cannot end

  /// Another flow removes the worktree while its archive script runs. The result of the
  /// script is dropped, so the waiter gets a failure at once and never waits without an end.
  @Test func aWorktreeThatIsDeletedDuringItsArchiveEndsTheWait() async {
    let fixture = ArchiveFixture()
    fixture.script.holdsBeforeEnd.setValue(true)
    let store = fixture.makeStore(initialState: makeLoadedState())
    let requestID = UUID()

    await store.send(archive(requestID))
    await fixture.script.held.waitUntilEntered()
    await store.send(
      .worktreeLifecycle(
        .worktreeDeleted(
          topic.id, repositoryID: repository.id, selectionWasRemoved: false, nextSelection: nil,
          forceDeleteBranchRequest: nil)))

    #expect(store.state.backgroundWorktreeArchiveOutcomes[requestID] == .failed(.interrupted, outputTail: []))
    #expect(store.state.backgroundWorktreeArchives.isEmpty)

    fixture.script.held.release()
    await store.receive(\.worktreeLifecycle.archiveScriptSucceeded)
    await store.finish()
    #expect(store.state.backgroundWorktreeArchiveOutcomes[requestID] == .failed(.interrupted, outputTail: []))
    #expect(store.state.archivedWorktrees.isEmpty)
    #expect(store.state.alert == alertOfThePerson)
  }

  /// The worktree, or its whole repository, leaves the state while the script runs (a
  /// reload after git removed the worktree, or after the person removed the repository).
  /// The script ends, the archive has no target, and the caller gets a failure: it does
  /// not wait for ever, and it gets no success.
  @Test(arguments: [false, true])
  func aTargetThatLeftTheStateDuringItsArchiveEndsTheWaitWithAFailure(repositoryLeaves: Bool) async {
    let fixture = ArchiveFixture()
    fixture.script.holdsBeforeEnd.setValue(true)
    let store = fixture.makeStore(initialState: makeLoadedState())
    let requestID = UUID()

    await store.send(archive(requestID))
    await fixture.script.held.waitUntilEntered()
    let remaining = repositoryLeaves ? [] : [makeRepository(worktrees: [other, main])]
    await store.send(
      .repositoriesLoaded(remaining, failures: [], roots: remaining.map(\.location), animated: false))
    #expect(store.state.repositories[id: repository.id] == nil || !repositoryLeaves)
    // The script still runs, so the request has no outcome yet.
    #expect(store.state.backgroundWorktreeArchiveOutcomes[requestID] == nil)

    fixture.script.held.release()
    await store.receive(\.worktreeLifecycle.archiveScriptSucceeded)
    await store.receive(\.worktreeLifecycle.archiveWorktreeApply)
    await store.finish()

    #expect(store.state.backgroundWorktreeArchiveOutcomes[requestID] == .failed(.worktreeNotFound, outputTail: []))
    #expect(store.state.backgroundWorktreeArchives.isEmpty)
    #expect(store.state.archivingWorktreeIDs.isEmpty)
    #expect(store.state.archivedWorktrees.isEmpty)
    #expect(fixture.savedLists.value.isEmpty)
    #expect(store.state.alert == alertOfThePerson)
  }

  /// The same, with a script that fails: the failure of the script is the outcome, as for
  /// each failed script. The target that left changes nothing of it.
  @Test func aFailedScriptOfATargetThatLeftTheStateIsTheFailureOfTheScript() async {
    let fixture = ArchiveFixture()
    fixture.script.holdsBeforeEnd.setValue(true)
    fixture.script.exitCode.setValue(3)
    let store = fixture.makeStore(initialState: makeLoadedState())
    let requestID = UUID()

    await store.send(archive(requestID))
    await fixture.script.held.waitUntilEntered()
    await store.send(.repositoriesLoaded([], failures: [], roots: [], animated: false))
    #expect(store.state.repositories.isEmpty)
    #expect(store.state.backgroundWorktreeArchiveOutcomes[requestID] == nil)

    fixture.script.held.release()
    await store.receive(\.worktreeLifecycle.archiveScriptFailed)
    await store.finish()

    #expect(
      store.state.backgroundWorktreeArchiveOutcomes[requestID] == .failed(.scriptFailed(exitCode: 3), outputTail: []))
    #expect(store.state.backgroundWorktreeArchives.isEmpty)
    #expect(store.state.archivingWorktreeIDs.isEmpty)
    #expect(store.state.archivedWorktrees.isEmpty)
    #expect(fixture.savedLists.value.isEmpty)
    #expect(store.state.alert == alertOfThePerson)
  }

  // MARK: - The archive of the app is as it was

  @Test func anArchiveFromTheAppIsAsItWas() async {
    let fixture = ArchiveFixture()
    let store = fixture.makeStore(initialState: makeLoadedState())

    await store.send(.worktreeLifecycle(.archiveWorktreeConfirmed(topic.id, repository.id)))
    await store.receive(\.worktreeLifecycle.archiveWorktreeApply)
    await store.finish()

    // The confirmation of the app closes its alert, and nothing waits for an outcome.
    #expect(store.state.alert == nil)
    #expect(store.state.archivedWorktrees.map(\.id) == [topic.id])
    #expect(store.state.backgroundWorktreeArchiveOutcomes.isEmpty)
    #expect(store.state.backgroundWorktreeArchives.isEmpty)
    #expect(fixture.savedLists.value == [[topic.id]])
    #expect(fixture.script.directories.value == [topic.id])
  }

  // MARK: - Helpers

  private struct Refusal {
    let worktreeID: Worktree.ID
    let repositoryID: Repository.ID
    let failure: WorktreeArchiveFailure

    init(_ worktreeID: Worktree.ID, _ repositoryID: Repository.ID, _ failure: WorktreeArchiveFailure) {
      self.worktreeID = worktreeID
      self.repositoryID = repositoryID
      self.failure = failure
    }
  }

  private func cleanupItem(_ worktree: Worktree) -> MergedWorktreeCleanup.Item {
    MergedWorktreeCleanup.Item(
      id: worktree.id, name: worktree.name, path: worktree.id, pullRequestReference: nil, pullRequestState: nil,
      isMerged: true, isPinned: false, lineChanges: nil, removalCheck: .finished([]), isSelected: true, outcome: nil)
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
}

/// The archive script and the saved list in memory, and a record of the delegates.
private final class ArchiveFixture: Sendable {
  enum Delegate: Equatable, Sendable {
    case repositoriesChanged
    case selectedWorktreeChanged
    case other
  }

  /// The archive script: it prints `lines`, then ends with `exitCode`.
  final class Script: Sendable {
    let lines = LockIsolated<[String]>([])
    let exitCode = LockIsolated<Int32>(0)
    let holdsBeforeEnd = LockIsolated(false)
    let held = HeldLookup()
    /// The folder of each run.
    let directories = LockIsolated<[String]>([])
  }

  let script = Script()
  /// The ids of each saved archived list.
  let savedLists = LockIsolated<[[Worktree.ID]]>([])
  let holdsSave = LockIsolated(false)
  let saveHeld = HeldLookup()
  /// Holds the next save only.
  let holdsNextSave = LockIsolated(false)
  let nextSaveHeld = HeldLookup()
  let delegates = LockIsolated<[Delegate]>([])

  @MainActor
  func makeStore(initialState: RepositoriesFeature.State) -> TestStoreOf<RepositoriesFeature> {
    let fixture = self
    let store = TestStore(initialState: initialState) {
      ArchiveDelegateRecorder { delegate in
        fixture.delegates.withValue {
          switch delegate {
          case .repositoriesChanged: $0.append(.repositoriesChanged)
          case .selectedWorktreeChanged: $0.append(.selectedWorktreeChanged)
          default: $0.append(.other)
          }
        }
      }
    } withDependencies: {
      $0.date = .constant(Date(timeIntervalSince1970: 1_000_000))
      $0.repositoryPersistence.saveArchivedWorktrees = { archived in
        if fixture.holdsSave.value { await fixture.saveHeld.hold() }
        let holdsThisSave = fixture.holdsNextSave.withValue { holds in
          defer { holds = false }
          return holds
        }
        if holdsThisSave { await fixture.nextSaveHeld.hold() }
        // A save that a newer list replaced while it waited writes nothing, as a live save
        // that has not started yet.
        guard !Task.isCancelled else { return }
        fixture.savedLists.withValue { $0.append(archived.map(\.id)) }
      }
      $0.repositoryPersistence.savePinnedWorktreeIDs = { _ in }
      $0.repositoryPersistence.saveWorktreeOrderByRepository = { _ in }
      $0.shellClient.runLoginStreamImpl = { _, _, directory, _ in
        fixture.script.directories.withValue { $0.append(directory?.path(percentEncoded: false) ?? "") }
        return AsyncThrowingStream { continuation in
          let task = Task {
            for line in fixture.script.lines.value {
              continuation.yield(.line(ShellStreamLine(source: .stdout, text: line)))
            }
            if fixture.script.holdsBeforeEnd.value { await fixture.script.held.hold() }
            let exitCode = fixture.script.exitCode.value
            if exitCode == 0 {
              continuation.yield(.finished(ShellOutput(stdout: "", stderr: "", exitCode: 0)))
              continuation.finish()
            } else {
              continuation.finish(
                throwing: ShellClientError(command: "bash -lc script", stdout: "", stderr: "", exitCode: exitCode))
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
private struct ArchiveDelegateRecorder: Reducer {
  let record: @Sendable (RepositoriesFeature.Delegate) -> Void

  var body: some Reducer<RepositoriesFeature.State, RepositoriesFeature.Action> {
    Reduce { _, action in
      if case .delegate(let delegate) = action { record(delegate) }
      return .none
    }
    RepositoriesFeature()
  }
}
