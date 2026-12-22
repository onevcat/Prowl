import ComposableArchitecture
import ConcurrencyExtras
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import Sharing
import Testing

@testable import Prowl

/// `worktree archive` against the real repositories reducer, real Git, and a real archive
/// script, in temporary folders (docs-ai 013.003).
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct WorktreeArchiveIntegrationTests {
  private let home: String
  private let fileManager = FileManager.default

  init() throws {
    let folder = fileManager.temporaryDirectory.appending(path: "prowl-worktree-archive-\(UUID().uuidString)")
    try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
    var path = folder.path(percentEncoded: false)
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    home = path
  }

  private func git(_ arguments: [String], in directory: String) throws -> String {
    try runFixtureGit(
      ["-c", "user.name=Prowl", "-c", "user.email=prowl@example.com"] + arguments,
      in: URL(filePath: directory, directoryHint: .isDirectory))
  }

  private struct Fixture {
    let store: StoreOf<RepositoriesFeature>
    let handler: WorktreeCommandHandler
    let repository: Repository
    let main: Worktree
    /// The archived lists that the app saved.
    let savedLists: LockIsolated<[[ArchivedWorktree]]>
    /// The worktrees with a terminal state. The archive of the app closes them through the
    /// `repositoriesChanged` delegate; here the test does it.
    let terminalStates: LockIsolated<Set<Worktree.ID>>
    let protectedPanes: LockIsolated<[Worktree.ID: [WorktreeProtectedPane]]>
    /// While true, the save of the archived list does not end.
    let holdsSave: LockIsolated<Bool>
    /// While true, the terminals of an archived worktree stay.
    let holdsTerminals: LockIsolated<Bool>
    /// How many times the handler looked for a result and found none.
    let polls: LockIsolated<Int>

    func worktree(_ name: String) throws -> Worktree {
      try #require(store.state.repositories[id: repository.id]?.worktrees.first { $0.name == name })
    }
  }

  /// A Git repository with the worktrees `topic` and `other`, and the archive `script`.
  private func makeFixture(script: String) async throws -> Fixture {
    let app = "\(home)/code/app"
    try fileManager.createDirectory(atPath: app, withIntermediateDirectories: true)
    _ = try git(["init", "-q", "-b", "main"], in: app)
    _ = try git(["commit", "-q", "--allow-empty", "-m", "start"], in: app)
    for branch in ["topic", "other"] {
      _ = try git(["worktree", "add", "-q", "-b", branch, "\(home)/worktrees/\(branch)"], in: app)
    }
    let standardized = URL(fileURLWithPath: app).standardizedFileURL.path(percentEncoded: false)
    let entry = PersistedRepositoryEntry(path: standardized, kind: .git)
    let entries = [RepositoryEntryNormalizer.normalize([entry]).first ?? entry]
    let savedLists = LockIsolated<[[ArchivedWorktree]]>([])
    let terminalStates = LockIsolated<Set<Worktree.ID>>([])
    let protectedPanes = LockIsolated<[Worktree.ID: [WorktreeProtectedPane]]>([:])
    let holdsSave = LockIsolated(false)
    let holdsTerminals = LockIsolated(false)
    let polls = LockIsolated(0)
    // The app runs the script through the login shell of the person. The test runs the
    // same command without that shell.
    var shell = ShellClient.live
    shell.runLoginStreamImpl = { executable, arguments, directory, _ in
      ShellClient.live.runStream(executable, arguments, directory)
    }
    let scriptShell = shell
    let store = Store(initialState: RepositoriesFeature.State()) {
      RepositoriesFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.date = .constant(Date(timeIntervalSince1970: 1_000_000))
      $0.shellClient = scriptShell
      $0.repositoryPersistence.loadRepositoryEntries = { entries }
      $0.repositoryPersistence.saveRepositoryEntries = { _ in }
      $0.repositoryPersistence.saveRepositorySnapshot = { _ in }
      $0.repositoryPersistence.saveArchivedWorktrees = { archived in
        while holdsSave.value { try? await Task.sleep(for: externalPollInterval) }
        savedLists.withValue { $0.append(archived) }
      }
      $0.repositoryIconDetector.detect = { _ in nil }
    }
    store.send(.loadPersistedRepositories)
    await waitUntil { store.state.snapshotPersistencePhase.hasLoadedLiveRepositories }
    let repository = try #require(store.state.repositories[id: entries[0].path])
    let main = try #require(repository.worktrees.first { $0.isMain })
    @Shared(.repositorySettings(repository.location)) var repositorySettings
    $repositorySettings.withLock { $0.archiveScript = script }
    store.send(.selectWorktree(main.id))

    var environment = WorktreeCommandHandler.Environment(
      isReady: { store.state.snapshotPersistencePhase.hasLoadedLiveRepositories },
      repositories: { WorktreeCommandHandler.repositoryReferences(in: store.state) },
      fetchesBeforeCreation: { false },
      startCreation: { _, _ in },
      outcome: { _ in nil },
      consumeOutcome: { _ in },
      hasTab: { _ in false },
      sleep: {
        polls.withValue { $0 += 1 }
        try? await Task.sleep(for: $0)
      },
      pollInterval: externalPollInterval
    )
    environment.archiveReadiness = { worktreeID, repositoryID in
      store.state.worktreeArchiveReadiness(worktreeID: worktreeID, repositoryID: repositoryID)
    }
    environment.archiveTerminalWork = { .init(protectedPanes: protectedPanes.value[$0] ?? []) }
    environment.startArchive = { requestID, worktreeID, repositoryID in
      store.send(.worktreeLifecycle(.archiveWorktreeInBackground(requestID: requestID, worktreeID, repositoryID)))
    }
    environment.archiveOutcome = { store.state.backgroundWorktreeArchiveOutcomes[$0] }
    environment.consumeArchiveOutcome = { store.send(.worktreeLifecycle(.backgroundArchiveOutcomeConsumed($0))) }
    environment.hasTerminalState = { worktreeID in
      // As the app does after `repositoriesChanged`: an archived worktree keeps no terminal.
      if store.state.isWorktreeArchived(worktreeID), !holdsTerminals.value {
        terminalStates.withValue { _ = $0.remove(worktreeID) }
      }
      return terminalStates.value.contains(worktreeID)
    }
    environment.isArchiveSaved = { worktreeID in savedLists.value.last?.contains { $0.id == worktreeID } == true }
    return Fixture(
      store: store, handler: WorktreeCommandHandler(environment: environment), repository: repository, main: main,
      savedLists: savedLists, terminalStates: terminalStates, protectedPanes: protectedPanes,
      holdsSave: holdsSave, holdsTerminals: holdsTerminals, polls: polls)
  }

  private func send(_ fixture: Fixture, _ worktree: String, force: Bool = false) async -> CommandResponse {
    await fixture.handler.handle(
      envelope: CommandEnvelope(
        output: .json, command: .worktreeArchive(WorktreeArchiveInput(worktree: worktree, force: force))))
  }

  private func payload(_ response: CommandResponse) throws -> WorktreeArchiveCommandPayload {
    #expect(response.ok, "\(String(describing: response.error))")
    return try JSONDecoder().decode(WorktreeArchiveCommandPayload.self, from: try #require(response.data).bytes)
  }

  /// Nothing of a request stays in the state, and the app shows what it showed before.
  private func expectTheMacIsAsItWas(_ fixture: Fixture, sourceLocation: SourceLocation = #_sourceLocation) {
    let state = fixture.store.state
    #expect(state.selection == .worktree(fixture.main.id), sourceLocation: sourceLocation)
    #expect(state.alert == nil, sourceLocation: sourceLocation)
    #expect(state.statusToast == nil, sourceLocation: sourceLocation)
    #expect(state.archivingWorktreeIDs.isEmpty, sourceLocation: sourceLocation)
    #expect(state.backgroundWorktreeArchives.isEmpty, sourceLocation: sourceLocation)
    #expect(state.backgroundWorktreeArchiveOutcomes.isEmpty, sourceLocation: sourceLocation)
    #expect(state.awaitedBackgroundWorktreeArchiveIDs.isEmpty, sourceLocation: sourceLocation)
  }

  @Test("worktree-archive", .dependencies) func anArchivedIDCannotOpenATabAfterRestart() async throws {
    let fixture = try await makeFixture(script: "true")
    let topic = try fixture.worktree("topic")
    let repositoryID = fixture.repository.id
    let entry = PersistedRepositoryEntry(path: repositoryID, kind: .git)

    func expectRefusal(_ state: RepositoriesFeature.State) {
      #expect(state.repositories[id: repositoryID]?.worktrees[id: topic.id] != nil)
      #expect(state.isWorktreeArchived(topic.id))
      let contexts = ListRuntimeSnapshotBuilder.orderedWorktreeContexts(from: state)
      guard case .failure(.notFound) = ProwlApp.resolveCLITabCreationTarget(topic.id, worktrees: contexts) else {
        Issue.record("create tab must refuse the archived ID")
        return
      }
    }

    let initial = ListRuntimeSnapshotBuilder.orderedWorktreeContexts(from: fixture.store.state)
    guard case .success(let target) = ProwlApp.resolveCLITabCreationTarget(topic.id, worktrees: initial) else {
      Issue.record("create tab must accept the ID before the archive")
      return
    }
    #expect(target.worktreeID == topic.id)
    let archived = try payload(await send(fixture, topic.id))
    #expect(archived.worktree.id == topic.id)
    expectRefusal(fixture.store.state)

    // Load the saved list into a new store through the same startup action as the app.
    let saved = try #require(fixture.savedLists.value.last)
    let restarted = Store(initialState: RepositoriesFeature.State()) {
      RepositoriesFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.date = .constant(Date(timeIntervalSince1970: 1_000_000))
      $0.repositoryPersistence.loadRepositoryEntries = { [entry] }
      $0.repositoryPersistence.loadArchivedWorktrees = { saved }
      $0.repositoryIconDetector.detect = { _ in nil }
    }
    restarted.send(.task)
    await waitUntil { restarted.state.snapshotPersistencePhase.hasLoadedLiveRepositories }
    expectRefusal(restarted.state)
  }

  @Test(.dependencies) func archiveRunsTheScriptInTheWorktreeAndArchivesIt() async throws {
    let fixture = try await makeFixture(script: "echo cleaning; pwd > \"\(home)/ran-in-$(basename \"$PWD\")\"")
    let topic = try fixture.worktree("topic")
    fixture.terminalStates.setValue([topic.id])

    let archived = try payload(await send(fixture, "topic"))

    #expect(archived.worktree.id == topic.id)
    #expect(archived.worktree.name == "topic")
    #expect(archived.worktree.rootPath == fixture.repository.id)
    #expect(archived.warnings == nil)
    // The script ran in the folder of the worktree.
    #expect(fileManager.fileExists(atPath: "\(home)/ran-in-topic"))
    #expect(fixture.store.state.isWorktreeArchived(topic.id))
    #expect(fixture.savedLists.value.map { $0.map(\.id) } == [[topic.id]])
    #expect(fixture.terminalStates.value.isEmpty)
    // The worktree and its branch stay on the disk: an archive hides, it does not delete.
    #expect(fileManager.fileExists(atPath: "\(home)/worktrees/topic"))
    expectTheMacIsAsItWas(fixture)

    // A second request is a success with a warning, and runs no script.
    try fileManager.removeItem(atPath: "\(home)/ran-in-topic")
    let again = try payload(await send(fixture, topic.id))
    #expect(again.warnings?.map(\.code) == [.alreadyArchived])
    #expect(!fileManager.fileExists(atPath: "\(home)/ran-in-topic"))
    #expect(fixture.savedLists.value.map { $0.map(\.id) } == [[topic.id]])
    expectTheMacIsAsItWas(fixture)
  }

  /// The first caller left while the save and the close of the terminals of its archive
  /// were in flight. A retry is a success only after both.
  @Test(.dependencies) func aRetryAfterADisconnectWaitsForTheSaveAndTheTerminals() async throws {
    let fixture = try await makeFixture(script: "touch \"\(home)/ran-$(basename \"$PWD\")-$$\"")
    let topic = try fixture.worktree("topic")
    fixture.terminalStates.setValue([topic.id])
    fixture.holdsSave.setValue(true)
    fixture.holdsTerminals.setValue(true)

    let first = Task { await send(fixture, "topic") }
    await waitUntil { fixture.store.state.isWorktreeArchived(topic.id) }
    first.cancel()
    #expect(await first.value.error?.code == CLIErrorCode.worktreeArchiveFailed)
    #expect(fixture.store.state.awaitedBackgroundWorktreeArchiveIDs.isEmpty)

    let answered = LockIsolated(false)
    let retry = Task {
      let response = await send(fixture, "topic")
      answered.setValue(true)
      return response
    }
    func waitForMorePolls() async {
      let polls = fixture.polls.value
      await waitUntil { answered.value || fixture.polls.value >= polls + 10 }
    }
    await waitForMorePolls()
    #expect(!answered.value, "The retry answered before the list was saved")

    fixture.holdsSave.setValue(false)
    await waitUntil { fixture.savedLists.value.map { $0.map(\.id) } == [[topic.id]] }
    await waitForMorePolls()
    #expect(!answered.value, "The retry answered while the terminals of the worktree stayed")

    fixture.holdsTerminals.setValue(false)
    let archived = try payload(await retry.value)
    #expect(archived.warnings?.map(\.code) == [.alreadyArchived])
    #expect(fixture.terminalStates.value.isEmpty)
    // The script ran one time, for the first request.
    let markers = try fileManager.contentsOfDirectory(atPath: home).filter { $0.hasPrefix("ran-topic-") }
    #expect(markers.count == 1)
    expectTheMacIsAsItWas(fixture)
  }

  /// The person removes the repository while the archive script of one of its worktrees
  /// runs. The command ends with an error when the script ends; it reports no success.
  @Test(.dependencies) func aRepositoryThatLeavesDuringTheScriptEndsTheCommandWithAnError() async throws {
    let fixture = try await makeFixture(
      script: "touch \"\(home)/started\"; while [ ! -f \"\(home)/go\" ]; do sleep 0.05; done")
    let topic = try fixture.worktree("topic")

    let command = Task { await send(fixture, "topic") }
    await waitUntil { fileManager.fileExists(atPath: "\(home)/started") }
    // The load after the removal of the repository: the state has no repository any more.
    fixture.store.send(.repositoriesLoaded([], failures: [], roots: [], animated: false))
    #expect(fixture.store.state.repositories.isEmpty)
    fileManager.createFile(atPath: "\(home)/go", contents: nil)
    let response = await command.value

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.targetNotFound)
    #expect(error.message == "The worktree topic is not in Prowl any more.")
    let state = fixture.store.state
    #expect(!state.isWorktreeArchived(topic.id))
    #expect(fixture.savedLists.value.isEmpty)
    #expect(state.alert == nil)
    #expect(state.archivingWorktreeIDs.isEmpty)
    #expect(state.backgroundWorktreeArchives.isEmpty)
    #expect(state.backgroundWorktreeArchiveOutcomes.isEmpty)
    #expect(state.awaitedBackgroundWorktreeArchiveIDs.isEmpty)
  }

  @Test(.dependencies) func aFailedScriptArchivesNothingAndCarriesItsOutput() async throws {
    let fixture = try await makeFixture(script: "echo step one; echo broken >&2; exit 3")
    let topic = try fixture.worktree("topic")
    fixture.terminalStates.setValue([topic.id])

    let response = await send(fixture, "topic")

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.archiveScriptFailed)
    #expect(error.message.contains("exit code 3"), "\(error.message)")
    let details = try #require(error.details).decode(as: WorktreeOutputTailDetails.self)
    #expect(details.exitCode == 3)
    #expect(details.outputTail.contains("step one"), "\(details.outputTail)")
    #expect(details.outputTail.contains("broken"), "\(details.outputTail)")
    #expect(!fixture.store.state.isWorktreeArchived(topic.id))
    #expect(fixture.savedLists.value.isEmpty)
    #expect(fixture.terminalStates.value == [topic.id])
    expectTheMacIsAsItWas(fixture)
  }

  @Test(.dependencies) func refusalsAndProtectionChangeNothing() async throws {
    let fixture = try await makeFixture(script: "touch \"\(home)/ran\"")
    let topic = try fixture.worktree("topic")
    let pane = WorktreeProtectedPane(id: "pane", tabID: "tab", reasons: [.longRunningCommand])
    fixture.protectedPanes.setValue([topic.id: [pane], fixture.main.id: [pane]])
    fixture.terminalStates.setValue([topic.id])

    let main = await send(fixture, "main")
    #expect(main.error?.code == CLIErrorCode.worktreeIsMain)
    let forcedMain = await send(fixture, fixture.main.id, force: true)
    #expect(forcedMain.error?.code == CLIErrorCode.worktreeIsMain)
    let protected = await send(fixture, "topic")
    #expect(protected.error?.code == CLIErrorCode.worktreeProtected)
    #expect(
      try #require(protected.error?.details).decode(as: WorktreeProtectedDetails.self)
        == WorktreeProtectedDetails(panes: [pane]))
    let missing = await send(fixture, "nope")
    #expect(missing.error?.code == CLIErrorCode.targetNotFound)

    #expect(!fileManager.fileExists(atPath: "\(home)/ran"))
    #expect(fixture.store.state.archivedWorktrees.isEmpty)
    #expect(fixture.terminalStates.value == [topic.id])
    expectTheMacIsAsItWas(fixture)

    // `--force` archives the protected worktree.
    let forced = try payload(await send(fixture, "topic", force: true))
    #expect(forced.worktree.id == topic.id)
    #expect(fileManager.fileExists(atPath: "\(home)/ran"))
    #expect(fixture.store.state.isWorktreeArchived(topic.id))
    expectTheMacIsAsItWas(fixture)
  }
}
