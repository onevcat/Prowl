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
    let coordination: CoordinationStore
    let closedPanes: LockIsolated<[UUID]>
    let openPanes: LockIsolated<[MissionCloser.Pane]>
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
  private func makeFixture(
    script: String, dispatch: AgentDispatchStore? = nil, missionsEnabled: Bool = false, simulateMerge: Bool = false
  ) async throws -> Fixture {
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
    let coordination = try CoordinationStore(baseDirectory: URL(filePath: home))
    let closedPanes = LockIsolated<[UUID]>([])
    let openPanes = LockIsolated<[MissionCloser.Pane]>([])
    let revision =
      simulateMerge ? try git(["rev-parse", "HEAD"], in: app).trimmingCharacters(in: .whitespacesAndNewlines) : nil
    let guardClient = MissionWorktreeGuard(
      closer: MissionCloser(
        tasks: dispatch ?? AgentDispatchStore(coordination: coordination), panes: { openPanes.value },
        closePane: { pane in closedPanes.withValue { $0.append(pane) } }),
      missionsEnabled: missionsEnabled)
    let store = Store(initialState: RepositoriesFeature.State()) {
      RepositoriesFeature()
    } withDependencies: {
      $0[MissionWorktreeGuard.self] = guardClient
      $0.terminalClient.hasProtectedPanes = { protectedPanes.value[$0]?.isEmpty == false }
      if let revision {
        $0.gitClient.githubRemoteInfos = { _ in [.init(host: "github.com", owner: "org", repo: "app")] }
        $0.githubCLI.reportQuery = { _, _, _ in Self.mergeResponse(revision) }
      }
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
    coordination.reconsiderMerge = { [weak store] merge in
      Task { @MainActor in store?.send(.reconsiderMerge(merge)) }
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
      store: store, coordination: coordination, closedPanes: closedPanes, openPanes: openPanes,
      handler: WorktreeCommandHandler(environment: environment), repository: repository, main: main,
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

  @Test("merged-while-working", .dependencies, arguments: [MergedWorktreeAction.archive, .delete], [false, true])
  func aMergeCannotRemoveAMissionWorktree(_ action: MergedWorktreeAction, interrupted: Bool) async throws {
    let fixture = try await makeFixture(script: "touch \"\(home)/ran\"")
    let topic = try fixture.worktree("topic")
    let mission = try fixture.coordination.registerMission(
      MissionRegistration(
        id: "team", name: "Test", worktree: topic, parent: .person, seats: [.init(name: "lead", profileID: "p")]))
    try fixture.coordination.bind(#require(mission.lead), to: UUID(), agentID: "lead")
    if interrupted { try fixture.coordination.interruptMissions() }
    let pullRequest = GithubPullRequest(
      number: 1, title: "PR", state: "MERGED", additions: 0, deletions: 0, isDraft: false, reviewDecision: nil,
      mergeable: nil, mergeStateStatus: nil, updatedAt: nil, url: "https://example.com/pull/1", headRefName: topic.name,
      baseRefName: "main", commitsCount: 1, authorLogin: "dev", statusCheckRollup: nil)
    fixture.store.send(.githubIntegration(.setMergedWorktreeAction(action)))
    await fixture.store.send(
      .githubIntegration(
        .repositoryPullRequestsLoaded(
          repositoryID: fixture.repository.id, pullRequestsByWorktreeID: [topic.id: pullRequest]))
    ).finish()
    #expect(fixture.store.state.isWorktreeMerged(topic))
    #expect(!fileManager.fileExists(atPath: "\(home)/ran"))
    #expect(fileManager.fileExists(atPath: "\(topic.location.path)/.git"))
    #expect(fixture.store.state.archivedWorktrees.isEmpty)
    #expect(fixture.store.state.missionProtection == nil)
    #expect(fixture.store.state.alert == nil)
  }

  private nonisolated static func mergeResponse(_ revision: String) -> String {
    """
    {"data":{"target":{"path":"org/app","request":{"number":1,"state":"MERGED","branch":"topic",
    "head":"\(revision)","url":"https://github.com/org/app/pull/1","source":{"path":"org/app"}}}}}
    """
  }

  private func blockedByMission(_ action: MergedWorktreeAction) async throws -> (Fixture, Worktree) {
    let fixture = try await makeFixture(script: "", simulateMerge: true)
    let topic = try fixture.worktree("topic")
    let mission = try fixture.coordination.registerMission(
      .init(
        id: "first", name: "First", worktree: topic, parent: .person,
        seats: [.init(name: "lead", profileID: "p")]))
    try fixture.coordination.bind(#require(mission.lead), to: UUID(), agentID: "first-lead")
    let head = try git(["rev-parse", "HEAD"], in: topic.location.path).trimmingCharacters(
      in: .whitespacesAndNewlines)
    let merged = GithubPullRequest(
      number: 1, title: "PR", state: "MERGED", additions: 1, deletions: 0, isDraft: false,
      reviewDecision: nil,
      mergeable: nil, mergeStateStatus: nil, updatedAt: nil,
      url: "https://github.com/org/app/pull/1",
      headRefName: topic.name, baseRefName: "main", commitsCount: 1, authorLogin: "dev",
      statusCheckRollup: nil,
      headRefOid: head)
    let store = fixture.store
    store.send(.githubIntegration(.setMergedWorktreeAction(action)))
    await store.send(
      .githubIntegration(
        .repositoryPullRequestsLoaded(
          repositoryID: fixture.repository.id, pullRequestsByWorktreeID: [topic.id: merged]))
    ).finish()
    #expect(!store.state.isWorktreeArchived(topic.id))
    #expect(fileManager.fileExists(atPath: topic.location.path))
    return (fixture, topic)
  }

  @Test(.dependencies, arguments: [MergedWorktreeAction.archive, .delete], [false, true])
  func closingTheLastMissionChecksTheBlockedMerge(
    _ action: MergedWorktreeAction, switchAction: Bool
  ) async throws {
    let original: MergedWorktreeAction =
      switchAction ? (action == .delete ? .archive : .delete) : action
    let (fixture, topic) = try await blockedByMission(original)
    let store = fixture.store
    store.send(.githubIntegration(.setMergedWorktreeAction(action)))
    store.send(.worktreeLifecycle(.requestCloseWorktreeMissions([topic.id])))
    let confirmed = try #require(store.state.missionProtection)
    await store.send(.worktreeLifecycle(.closeWorktreeMissions(confirmed))).finish()
    #expect(try fixture.coordination.openMissions().isEmpty)
    await waitUntil(timeout: .seconds(3)) {
      action == .archive
        ? store.state.isWorktreeArchived(topic.id)
        : !self.fileManager.fileExists(atPath: topic.location.path)
    }
    if action == .archive {
      let archive = try #require(store.state.archivedWorktrees.first { $0.id == topic.id })
      let head = try git(["rev-parse", "HEAD"], in: topic.location.path).trimmingCharacters(
        in: .whitespacesAndNewlines)
      #expect(archive.identity?.mergedHead == head)
    }
  }

  @Test(.dependencies, arguments: [false, true], [false, true])
  func aPreviousCloseCannotDeleteAfterAManualClose(newTeam: Bool, lateAnswer: Bool) async throws {
    let (fixture, topic) = try await blockedByMission(.delete)
    let store = fixture.store
    var released: [ReleasedMerge] = []
    fixture.coordination.reconsiderMerge = { released.append($0) }
    store.send(.worktreeLifecycle(.requestCloseWorktreeMissions([topic.id])))
    let first = try #require(store.state.missionProtection)
    await store.send(.worktreeLifecycle(.closeWorktreeMissions(first))).finish()
    let merge = try #require(released.first)
    let check = BlockedMergeCheck(
      release: merge, tree: topic, repository: fixture.repository.id, action: .delete, account: nil)
    if newTeam {
      let mission = try fixture.coordination.registerMission(
        .init(
          id: "second", name: "Second", worktree: topic, parent: .person, seats: [.init(name: "lead", profileID: "p")]))
      try fixture.coordination.bind(#require(mission.lead), to: UUID(), agentID: "second-lead")
    } else {
      let mission = try #require(try fixture.coordination.mission(id: "first"))
      _ = try fixture.coordination.reopenMission(mission, in: topic, actor: "person")
    }
    store.send(.worktreeLifecycle(.archiveWorktreeConfirmed(topic.id, fixture.repository.id)))
    let manual = try #require(store.state.missionProtection)
    #expect(!manual.isRequested)
    await store.send(.worktreeLifecycle(.closeWorktreeMissions(manual))).finish()
    #expect(try fixture.coordination.openMissions().isEmpty)
    #expect(released.count == 1)
    if lateAnswer {
      await store.send(.blockedMergeChecked(check, true)).finish()
    } else {
      await store.send(.reconsiderMerge(merge)).finish()
    }
    #expect(fileManager.fileExists(atPath: topic.location.path))
    #expect(!store.state.isWorktreeArchived(topic.id))
  }

  enum Veto: CaseIterable {
    case manual, disabled, changedSetting, draft, switched, reopened, busy
  }

  @Test(.dependencies, arguments: Veto.allCases)
  func aBlockedMergeCannotOverrideLaterWork(_ veto: Veto) async throws {
    let (fixture, topic) = try await blockedByMission(.delete)
    let store = fixture.store
    var released: [ReleasedMerge] = []
    fixture.coordination.reconsiderMerge = { released.append($0) }
    if veto == .manual {
      store.send(.worktreeLifecycle(.archiveWorktreeConfirmed(topic.id, fixture.repository.id)))
    } else {
      store.send(.worktreeLifecycle(.requestCloseWorktreeMissions([topic.id])))
    }
    let confirmed = try #require(store.state.missionProtection)
    await store.send(.worktreeLifecycle(.closeWorktreeMissions(confirmed))).finish()
    #expect(try fixture.coordination.openMissions().isEmpty)
    #expect(released.count == (veto == .manual ? 0 : 1))
    if let merge = released.first {
      let check = BlockedMergeCheck(
        release: merge, tree: topic, repository: fixture.repository.id, action: .delete, account: nil)
      switch veto {
      case .manual: Issue.record("Manual cleanup must not release a merge")
      case .disabled: store.send(.githubIntegration(.setMergedWorktreeAction(nil)))
      case .changedSetting: store.send(.githubIntegration(.setMergedWorktreeAction(.archive)))
      case .reopened:
        let mission = try #require(try fixture.coordination.mission(id: "first"))
        _ = try fixture.coordination.reopenMission(mission, in: topic, actor: "person")
      case .busy:
        fixture.protectedPanes.setValue([
          topic.id: [.init(id: "pane", tabID: "tab", reasons: [.recentInput])]
        ])
      case .draft:
        try "keep".write(toFile: topic.location.path + "/draft", atomically: true, encoding: .utf8)
      case .switched:
        _ = try git(["switch", "-c", "replacement"], in: topic.location.path)
      }
      if veto == .draft || veto == .switched {
        await store.send(.reconsiderMerge(merge)).finish()
      } else {
        await store.send(.blockedMergeChecked(check, true)).finish()
      }
    }
    #expect(!store.state.isWorktreeArchived(topic.id))
    #expect(fileManager.fileExists(atPath: topic.location.path))
    #expect(store.state.deletingWorktreeIDs.isEmpty)
  }

  @Test(.dependencies) func onlyTheConfirmedTreeClosesAndCleanupNeedsAnotherRequest() async throws {
    let fixture = try await makeFixture(script: "touch \"\(home)/ran\"")
    let topic = try fixture.worktree("topic")
    let other = try fixture.worktree("other")
    let store = fixture.store
    let lead = UUID()
    let child = UUID()
    let role = UUID()
    fixture.openPanes.setValue([lead, child, role].map { MissionCloser.Pane(id: $0) })
    let parent = try fixture.coordination.registerMission(
      .init(
        id: "parent", name: "Parent", worktree: topic, parent: .person, seats: [.init(name: "lead", profileID: "p")]))
    try fixture.coordination.bind(#require(parent.lead), to: lead, agentID: "leader")
    let action = RepositoriesFeature.Action.worktreeLifecycle(
      .deleteWorktreeConfirmed(topic.id, fixture.repository.id, deleteBranch: false))
    store.send(action)
    let original = try #require(store.state.missionProtection)
    let sub = try fixture.coordination.registerMission(
      .init(
        id: "child", name: "Child", worktree: other, parent: .agent(agentID: "leader"),
        seats: [.init(name: "lead", profileID: "p")]))
    try fixture.coordination.bind(#require(sub.lead), to: child, agentID: "worker")
    store.send(.worktreeLifecycle(.closeWorktreeMissions(original)))
    #expect(try fixture.coordination.openMissions().count == 2)
    #expect(fixture.closedPanes.value.isEmpty)
    let updated = try #require(store.state.missionProtection)
    #expect(updated.missions.map(\.id) == ["child", "parent"])
    #expect(updated.isUpdated && !original.isUpdated)
    let launch = try #require(try fixture.coordination.reserve([.pane(detail: "review")], in: "child").first)
    try fixture.coordination.bind(launch, to: role, agentID: nil)
    store.send(.worktreeLifecycle(.closeWorktreeMissions(updated)))
    #expect(fixture.closedPanes.value.isEmpty)
    let current = try #require(store.state.missionProtection)
    store.send(.worktreeLifecycle(.closeWorktreeMissions(current)))
    #expect(fixture.closedPanes.value == [child, role, lead])
    #expect(try fixture.coordination.openMissions().isEmpty)
    #expect(store.state.missionProtection == nil)
    #expect(fileManager.fileExists(atPath: "\(topic.location.path)/.git"))
    #expect(!fileManager.fileExists(atPath: "\(home)/ran"))
    #expect(store.state.deletingWorktreeIDs.isEmpty)
  }

  /// A Mission of the person whose lead sent `outcome`. Nil: the lead still has the brief.
  private func startMission(
    _ id: String, in worktree: Worktree, of fixture: Fixture, outcome: DispatchCompletionOutcome?
  ) throws -> (lead: UUID, brief: String) {
    let lead = UUID()
    let mission = try fixture.coordination.registerMission(
      .init(id: id, name: id, worktree: worktree, parent: .person, seats: [.init(name: "lead", profileID: "p")]))
    try fixture.coordination.bind(#require(mission.lead), to: lead, agentID: "\(id)-lead")
    fixture.openPanes.withValue { $0.append(.init(id: lead)) }
    let tasks = AgentDispatchStore(coordination: fixture.coordination)
    let brief = try tasks.issue(
      .init(missionID: id, isBrief: true, giver: .person, giverAgentID: nil), body: "Ship it"
    ).record.id
    let target = TabTarget(
      worktree: .init(id: "w", name: "w", path: "/w", rootPath: "/w", kind: "git"),
      tab: .init(id: "tab", title: "Tab", selected: true),
      pane: .init(id: lead.uuidString, title: "Pane", cwd: "/w", focused: true))
    try tasks.bind(dispatchID: brief, binding: .init(surfaceID: lead, target: target, evidenceEpoch: UUID()))
    if let outcome {
      _ = try tasks.answerTask(
        id: brief, submitter: tasks.submitter(in: lead), assignment: 1, outcome: outcome, summary: "Shipped",
        isReport: true)
    }
    return (lead, brief)
  }

  private func cleanUp(_ worktree: Worktree, in fixture: Fixture, delete: Bool) -> RepositoriesFeature.Action {
    let repository = fixture.repository.id
    return .worktreeLifecycle(
      delete
        ? .deleteWorktreeConfirmed(worktree.id, repository, deleteBranch: false)
        : .archiveWorktreeConfirmed(worktree.id, repository))
  }

  @Test(.dependencies, arguments: [false, true])
  func aResultWithNoDecisionEndsInTheStepOfTheCleanup(delete: Bool) async throws {
    let fixture = try await makeFixture(script: "")
    let topic = try fixture.worktree("topic")
    let other = try fixture.worktree("other")
    let store = fixture.store
    let first = try startMission("first", in: topic, of: fixture, outcome: .succeeded)
    let second = try startMission("second", in: other, of: fixture, outcome: .succeeded)
    for worktree in [topic, other] { store.send(cleanUp(worktree, in: fixture, delete: delete)) }

    let confirmed = try #require(store.state.missionProtection)
    #expect(confirmed.results.mapValues(\.text) == ["first": "Shipped", "second": "Shipped"])
    #expect(confirmed.nextCleanups.map(\.worktreeID) == [topic.id, other.id])
    #expect(confirmed.nextCleanups.allSatisfy { $0.isDelete == delete })
    let end = store.send(.worktreeLifecycle(.closeWorktreeMissions(confirmed)))
    // The cleanup starts with the close, without a new request.
    let busy = delete ? store.state.deletingWorktreeIDs : store.state.archivingWorktreeIDs
    #expect(busy == [topic.id, other.id])
    #expect(fixture.closedPanes.value == [first.lead, second.lead])
    await end.finish()

    #expect(store.state.missionProtection == nil && store.state.alert == nil)
    for worktree in [topic, other] {
      #expect(store.state.isWorktreeArchived(worktree.id) == !delete)
      #expect(fileManager.fileExists(atPath: worktree.location.path) == !delete)
    }
    #expect(try fixture.coordination.openMissions().isEmpty)
    // The person did not accept it.
    #expect(try fixture.coordination.dispatch(id: first.brief)?.binding?.task?.decision == .cancelled)
  }

  enum OpenWork: CaseIterable {
    case failedResult, noResult, protectedPane, otherTerminal, question, child, otherCleanup, otherClose, onlyTheClose
  }

  @Test(.dependencies, arguments: OpenWork.allCases)
  func otherOpenWorkNeedsANewRequest(_ work: OpenWork) async throws {
    let fixture = try await makeFixture(script: "")
    let topic = try fixture.worktree("topic")
    let other = try fixture.worktree("other")
    let store = fixture.store
    let outcome: DispatchCompletionOutcome? =
      switch work {
      case .noResult: nil
      case .failedResult: .failed
      default: .succeeded
      }
    let team = try startMission("team", in: topic, of: fixture, outcome: outcome)
    switch work {
    case .protectedPane: fixture.openPanes.setValue([.init(id: team.lead, reasons: [.agentActive])])
    case .otherTerminal: fixture.protectedPanes.setValue([topic.id: [Self.busyTerminal]])
    case .question:
      fixture.coordination.locateInbox(agentID: "team-lead", at: team.lead)
      _ = try fixture.coordination.reportQuestion(
        id: "question", kind: .judgment, from: (team.lead, "lead"), taskID: nil, text: "Blue?")
    case .child:
      let child = try fixture.coordination.registerMission(
        .init(
          id: "child", name: "Child", worktree: other, parent: .agent(agentID: "team-lead"),
          seats: [.init(name: "lead", profileID: "p")]))
      try fixture.coordination.bind(#require(child.lead), to: UUID(), agentID: "child-lead")
    case .otherCleanup:
      _ = try startMission("other", in: other, of: fixture, outcome: .succeeded)
      store.send(cleanUp(other, in: fixture, delete: true))
    case .otherClose:
      _ = try startMission("other", in: other, of: fixture, outcome: .succeeded)
      store.send(.worktreeLifecycle(.requestCloseWorktreeMissions([other.id])))
    case .failedResult, .noResult, .onlyTheClose: break
    }
    if work == .onlyTheClose {
      store.send(.worktreeLifecycle(.requestCloseWorktreeMissions([topic.id])))
    } else {
      store.send(cleanUp(topic, in: fixture, delete: false))
    }
    let confirmed = try #require(store.state.missionProtection)
    #expect(confirmed.nextCleanups.isEmpty)
    #expect((confirmed.results["team"] != nil) == (outcome == .succeeded))
    await store.send(.worktreeLifecycle(.closeWorktreeMissions(confirmed))).finish()
    #expect(try fixture.coordination.openMissions().isEmpty)
    for worktree in [topic, other] {
      #expect(!store.state.isWorktreeArchived(worktree.id))
      #expect(fileManager.fileExists(atPath: worktree.location.path))
    }
  }

  /// A pane of no Mission. The archive or the delete of its worktree closes it.
  private nonisolated static let busyTerminal = WorktreeProtectedPane(
    id: UUID().uuidString, tabID: UUID().uuidString, reasons: [.longRunningCommand])

  @Test(.dependencies, arguments: [false, true])
  func aPaneThatIsInUseAgainStopsTheCleanup(ofMission: Bool) async throws {
    let fixture = try await makeFixture(script: "")
    let topic = try fixture.worktree("topic")
    let store = fixture.store
    let team = try startMission("team", in: topic, of: fixture, outcome: .succeeded)
    store.send(cleanUp(topic, in: fixture, delete: true))
    let confirmed = try #require(store.state.missionProtection)
    #expect(!confirmed.nextCleanups.isEmpty)
    // The person types to the lead, or starts a command in another terminal, while the dialog is open.
    if ofMission {
      fixture.openPanes.setValue([.init(id: team.lead, reasons: [.recentInput])])
    } else {
      fixture.protectedPanes.setValue([topic.id: [Self.busyTerminal]])
    }
    await store.send(.worktreeLifecycle(.closeWorktreeMissions(confirmed))).finish()
    let updated = try #require(store.state.missionProtection)
    #expect(updated.isUpdated && updated.nextCleanups.isEmpty)
    #expect(fixture.closedPanes.value.isEmpty)
    #expect(fileManager.fileExists(atPath: topic.location.path))
    // The input is some seconds old now, or the command ended, and the person tries again.
    fixture.openPanes.setValue([.init(id: team.lead)])
    fixture.protectedPanes.setValue([:])
    store.send(cleanUp(topic, in: fixture, delete: true))
    #expect(store.state.missionProtection?.nextCleanups.count == 1)
  }

  enum Change: CaseIterable {
    case branch, folder, closedMission
  }

  @Test(.dependencies, arguments: Change.allCases, [false, true])
  func aChangeOfTheWorktreeNeedsANewRequest(_ change: Change, delete: Bool) async throws {
    let fixture = try await makeFixture(script: "")
    let topic = try fixture.worktree("topic")
    let store = fixture.store
    _ = try startMission("team", in: topic, of: fixture, outcome: .succeeded)
    store.send(cleanUp(topic, in: fixture, delete: delete))
    let confirmed = try #require(store.state.missionProtection)
    switch change {
    case .branch:
      // A checkout in a terminal. The person agreed to delete the first branch, not this one.
      store.send(.worktreeBranchNameLoaded(worktreeID: topic.id, name: "changed"))
    case .folder:
      // Another folder at the same path. The list of the app does not know it.
      try fileManager.moveItem(atPath: topic.location.path, toPath: "\(home)/moved")
      try fileManager.copyItem(atPath: "\(home)/moved", toPath: topic.location.path)
      try fileManager.setAttributes([.creationDate: Date()], ofItemAtPath: topic.location.path)
    case .closedMission:
      // `prowl mission close` in a terminal, then a command in the worktree.
      try fixture.coordination.closeMissions(["team"], actor: "person")
      fixture.protectedPanes.setValue([topic.id: [Self.busyTerminal]])
    }
    await store.send(.worktreeLifecycle(.closeWorktreeMissions(confirmed))).finish()
    #expect(store.state.missionProtection?.error != nil)
    #expect(fixture.closedPanes.value.isEmpty)
    #expect(try fixture.coordination.openMissions().count == (change == .closedMission ? 0 : 1))
    #expect(!store.state.isWorktreeArchived(topic.id))
    #expect(fileManager.fileExists(atPath: topic.location.path))
  }

  @Test(.dependencies) func aScriptThatFailsKeepsTheWorktreeOfTheClosedMission() async throws {
    let fixture = try await makeFixture(script: "exit 3")
    let topic = try fixture.worktree("topic")
    let store = fixture.store
    _ = try startMission("team", in: topic, of: fixture, outcome: .succeeded)
    store.send(cleanUp(topic, in: fixture, delete: false))
    let confirmed = try #require(store.state.missionProtection)
    await store.send(.worktreeLifecycle(.closeWorktreeMissions(confirmed))).finish()
    #expect(try fixture.coordination.openMissions().isEmpty)
    #expect(!store.state.isWorktreeArchived(topic.id) && store.state.archivingWorktreeIDs.isEmpty)
    #expect(store.state.alert != nil)
  }

  @Test(.dependencies) func cleanupWinsUntilTheWorktreeIsAvailableAgain() async throws {
    let fixture = try await makeFixture(script: "")
    let topic = try fixture.worktree("topic")
    let request = MissionRegistration(
      id: "team", name: "Test", worktree: topic, parent: .person, seats: [.init(name: "lead", profileID: "p")])
    var state = fixture.store.state
    let coordination = fixture.coordination
    state.deletingWorktreeIDs.insert(topic.id)
    coordination.worktreeRefusal = { state.missionWorktreeRefusal($0) }
    #expect(throws: MissionRefusal.worktreeBusy("deleting")) { try coordination.registerMission(request) }
    state.deletingWorktreeIDs.removeAll()
    state.archivingWorktreeIDs.insert(topic.id)
    #expect(throws: MissionRefusal.worktreeBusy("archiving")) { try coordination.registerMission(request) }
    state.archivingWorktreeIDs.removeAll()
    state.archivedWorktrees.append(ArchivedWorktree(id: topic.id, archivedAt: Date()))
    #expect(throws: MissionRefusal.worktreeBusy("archived")) { try coordination.registerMission(request) }
    #expect(try coordination.openMissions().isEmpty)
    state.archivedWorktrees.removeAll()
    let saved = try coordination.registerMission(request).mission.worktree
    #expect(state.missionWorktreeRefusal(saved) == nil)
    let unknown = MissionWorktree(id: saved.id, path: saved.path, root: saved.root, branch: saved.branch, created: nil)
    #expect(state.missionWorktreeRefusal(unknown) == .worktreeMissing)
    try fileManager.moveItem(atPath: topic.location.path, toPath: "\(home)/previous")
    try fileManager.createDirectory(atPath: topic.location.path, withIntermediateDirectories: true)
    #expect(state.missionWorktreeRefusal(saved) == .worktreeMissing)
  }

  @Test(.dependencies, arguments: [false, true])
  func anExpiredArchiveKeepsLocalWork(initial: Bool) async throws {
    let fixture = try await makeFixture(script: "")
    let topic = try fixture.worktree("topic")
    let path = topic.location.path
    _ = try git(["update-ref", "refs/remotes/origin/main", "HEAD"], in: path)
    let draft = URL(filePath: path).appending(path: "draft")
    try Data("keep".utf8).write(to: draft)
    let store = fixture.store
    store.send(.archivedWorktreesLoaded([.init(id: topic.id, archivedAt: .distantPast)]))
    let target = ArchivedAutoDeleteTarget(worktreeID: topic.id, repositoryID: fixture.repository.id)
    await store.send(.setArchivedAutoDeletePeriod(.oneDay, initialTargets: initial ? [target] : nil)).finish()
    #expect(store.state.isWorktreeArchived(topic.id))
    #expect(fileManager.fileExists(atPath: draft.path))
    #expect(store.state.archiveHolds[topic.id]?.reason == .changes)
    // An unrelated repository refresh must not recheck this worktree immediately.
    try fileManager.removeItem(at: draft)
    await store.send(.autoDeleteExpiredArchivedWorktrees).finish()
    #expect(store.state.isWorktreeArchived(topic.id))
  }

  @Test(.dependencies, arguments: [false, true])
  func aSquashMergeStillCoversTheArchivedHeadAfterBranchDeletion(extraCommit: Bool) async throws {
    let fixture = try await makeFixture(script: "")
    let topic = try fixture.worktree("topic")
    let path = topic.location.path
    let main = fixture.main.location.path
    try Data("merged".utf8).write(to: URL(filePath: path).appending(path: "source"))
    _ = try git(["add", "source"], in: path)
    _ = try git(["commit", "-qm", "topic change"], in: path)
    let head = try git(["rev-parse", "HEAD"], in: path).trimmingCharacters(in: .whitespacesAndNewlines)
    _ = try git(["update-ref", "refs/remotes/origin/topic", head], in: main)
    _ = try git(["merge", "--squash", "topic"], in: main)
    _ = try git(["commit", "-qm", "squash"], in: main)
    _ = try git(["update-ref", "refs/remotes/origin/main", "HEAD"], in: main)
    _ = try git(["update-ref", "-d", "refs/remotes/origin/topic"], in: main)
    let merged = GithubPullRequest(
      number: 1, title: "PR", state: "MERGED", additions: 1, deletions: 0, isDraft: false, reviewDecision: nil,
      mergeable: nil, mergeStateStatus: nil, updatedAt: nil, url: "https://github.com/org/app/pull/1",
      headRefName: topic.name, baseRefName: "main", commitsCount: 1, authorLogin: "dev", statusCheckRollup: nil,
      headRefOid: head)
    let store = fixture.store
    store.send(.githubIntegration(.setMergedWorktreeAction(.archive)))
    await store.send(
      .githubIntegration(
        .repositoryPullRequestsLoaded(
          repositoryID: fixture.repository.id, pullRequestsByWorktreeID: [topic.id: merged]))
    ).finish()
    let archive = try #require(fixture.savedLists.value.last?.first)
    #expect(archive.identity?.mergedHead == head)
    let saved = try JSONDecoder().decode(ArchivedWorktree.self, from: JSONEncoder().encode(archive))
    #expect(saved == archive)
    if extraCommit { _ = try git(["commit", "-q", "--allow-empty", "-m", "later"], in: path) }
    let expired = ArchivedWorktree(id: saved.id, archivedAt: .distantPast, identity: saved.identity)
    store.send(.archivedWorktreesLoaded([expired]))
    await store.send(.setArchivedAutoDeletePeriod(.oneDay)).finish()
    #expect(store.state.isWorktreeArchived(topic.id) == extraCommit)
    #expect(fileManager.fileExists(atPath: path) == extraCommit)
    if extraCommit { #expect(store.state.archiveHolds[topic.id]?.reason == .unpushed) }
  }

  @Test(.dependencies, arguments: [true, false])
  func anArchiveCannotDeleteADifferentCheckout(replace: Bool) async throws {
    let fixture = try await makeFixture(script: "")
    let topic = try fixture.worktree("topic")
    let path = topic.location.path
    let store = fixture.store
    let revision = try #require(await GitClient.local.archiveRevision(topic))
    let archive = ArchivedWorktree(id: topic.id, archivedAt: .distantPast, identity: .init(topic, revision: revision))
    _ = try git(["update-ref", "refs/remotes/origin/main", "HEAD"], in: path)
    if replace {
      _ = try git(["worktree", "move", path, home + "/previous"], in: fixture.main.location.path)
      _ = try git(["branch", "-m", "previous"], in: home + "/previous")
      _ = try git(["worktree", "add", "-q", "-b", "topic", path], in: fixture.main.location.path)
    } else {
      _ = try git(["switch", "-qc", "different"], in: path)
    }
    store.send(.archivedWorktreesLoaded([archive]))
    await store.send(.setArchivedAutoDeletePeriod(.oneDay)).finish()
    #expect(store.state.isWorktreeArchived(topic.id))
    #expect(store.state.archiveHolds[topic.id] != nil)
    #expect(fileManager.fileExists(atPath: path))
  }

  @Test(.dependencies, arguments: [false, true])
  func aDetachedArchiveRequiresTheSameCommitAndKeepsTheNamesakeBranch(change: Bool) async throws {
    let fixture = try await makeFixture(script: "")
    let topic = try fixture.worktree("topic")
    let path = topic.location.path
    _ = try git(["switch", "--detach", "-q"], in: path)
    let store = fixture.store
    @Shared(.settingsFile) var settings
    $settings.withLock { $0.global.deleteBranchOnAutomaticCleanup = true }
    store.state.$prowlCreatedWorktreeIDs.withLock { $0.append(topic.id) }
    await store.send(.worktreeLifecycle(.archiveWorktreeConfirmed(topic.id, fixture.repository.id))).finish()
    let archive = try #require(fixture.savedLists.value.last?.first)
    let head = try git(["rev-parse", "HEAD"], in: path).trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(archive.identity?.checkout == .detached(head))
    if change { _ = try git(["commit", "-q", "--allow-empty", "-m", "other"], in: path) }
    // Both revisions are pushed, so it is the change of checkout that stops deletion.
    _ = try git(["update-ref", "refs/remotes/origin/main", "HEAD"], in: path)
    store.send(.archivedWorktreesLoaded([.init(id: topic.id, archivedAt: .distantPast, identity: archive.identity)]))
    await store.send(.setArchivedAutoDeletePeriod(.oneDay)).finish()
    #expect(fileManager.fileExists(atPath: path) == change)
    _ = try git(["show-ref", "--verify", "refs/heads/topic"], in: fixture.main.location.path)
    if change { #expect(store.state.archiveHolds[topic.id]?.reason == .replaced) }
  }

  @Test(.dependencies) func mixedCleanupLeavesTheGuardedWorktreeAndSettlesTheSheet() async throws {
    let fixture = try await makeFixture(script: "")
    let topic = try fixture.worktree("topic")
    let other = try fixture.worktree("other")
    _ = try startMission("team", in: topic, of: fixture, outcome: .succeeded)
    let store = fixture.store
    await store.send(.mergedWorktreeCleanup(.requested(fixture.repository.id))).finish()
    for item in [topic, other] {
      store.send(.mergedWorktreeCleanup(.itemSelectionChanged(item.id, true)))
    }
    await store.send(.mergedWorktreeCleanup(.archiveSelected)).finish()
    let cleanup = try #require(store.state.mergedWorktreeCleanup)
    #expect(cleanup.phase == .finished(.archive))
    #expect(cleanup.items[id: other.id]?.outcome == .archived)
    #expect(!store.state.isWorktreeArchived(topic.id))
    #expect(store.state.missionProtection?.missions.map(\.id) == ["team"])
    #expect(store.state.missionProtection?.isRequested == false)
    // The person tries this row again in the sheet.
    #expect(store.state.missionProtection?.results.count == 1)
    #expect(store.state.missionProtection?.nextCleanups.isEmpty == true)
    store.send(.worktreeLifecycle(.dismissMissionProtection))
    store.send(.worktreeLifecycle(.requestCloseWorktreeMissions([topic.id])))
    #expect(store.state.missionProtection?.isRequested == true)
    #expect(try fixture.coordination.openMissions().count == 1)
  }

  @Test(.dependencies) func aFailedOpenWithMissionsOffAllowsOnlyManualCleanup() async throws {
    let fixture = try await makeFixture(script: "touch \"\(home)/ran\"", dispatch: AgentDispatchStore())
    let topic = try fixture.worktree("topic")
    let store = fixture.store
    let repository = fixture.repository.id
    let refusal = try #require(await send(fixture, "topic", force: true).error)
    #expect(refusal.code == CLIErrorCode.worktreeArchiveFailed)
    #expect(refusal.message.contains("open coordination"))
    #expect(refusal.message.contains("cannot check"))

    await store.send(.worktreeLifecycle(.archiveWorktreeConfirmed(topic.id, repository, automatic: true))).finish()
    await store.send(
      .worktreeLifecycle(.deleteWorktreeConfirmed(topic.id, repository, deleteBranch: false, automatic: true))
    ).finish()
    #expect(!fileManager.fileExists(atPath: "\(home)/ran"))
    #expect(fileManager.fileExists(atPath: "\(topic.location.path)/.git"))
    #expect(!store.state.isWorktreeArchived(topic.id))
    #expect(store.state.missionProtection == nil)

    await store.send(.worktreeLifecycle(.archiveWorktreeConfirmed(topic.id, repository))).finish()
    #expect(fileManager.fileExists(atPath: "\(home)/ran"))
    #expect(store.state.isWorktreeArchived(topic.id))
    #expect(store.state.missionProtection == nil)

    let old = ArchivedWorktree(id: topic.id, archivedAt: .distantPast)
    let target = ArchivedAutoDeleteTarget(worktreeID: topic.id, repositoryID: repository)
    store.send(.archivedWorktreesLoaded([old]))
    await store.send(.setArchivedAutoDeletePeriod(.oneDay, initialTargets: [target])).finish()
    await store.send(.autoDeleteExpiredArchivedWorktrees).finish()
    #expect(store.state.isWorktreeArchived(topic.id))
    #expect(fileManager.fileExists(atPath: "\(topic.location.path)/.git"))
    #expect(store.state.missionProtection == nil)
  }

  @Test(.dependencies, arguments: [false, true])
  func anotherOwnerAlwaysBlocksCleanup(missionsEnabled: Bool) async throws {
    let directory = URL(filePath: home).appending(path: "occupied")
    let owner = try CoordinationStore(baseDirectory: directory)
    let dispatch = withExtendedLifetime(owner) { AgentDispatchStore.live(baseDirectory: directory) }
    try #require(dispatch.isStoreOccupied)
    try await expectBlockedCleanup(dispatch, enabled: missionsEnabled, message: "another Prowl instance")
  }

  @Test(.dependencies) func aFailedOpenWithMissionsOnBlocksCleanup() async throws {
    try await expectBlockedCleanup(AgentDispatchStore(), enabled: true, message: "restart Prowl")
  }

  private func expectBlockedCleanup(_ dispatch: AgentDispatchStore, enabled: Bool, message: String) async throws {
    let fixture = try await makeFixture(script: "touch \"\(home)/ran\"", dispatch: dispatch, missionsEnabled: enabled)
    let topic = try fixture.worktree("topic")
    let refusal = try #require(await send(fixture, "topic", force: true).error)
    #expect(refusal.code == CLIErrorCode.worktreeArchiveFailed)
    #expect(refusal.message.localizedCaseInsensitiveContains(message))
    let store = fixture.store
    await store.send(.worktreeLifecycle(.archiveWorktreeConfirmed(topic.id, fixture.repository.id))).finish()
    #expect(store.state.missionProtection?.error?.localizedCaseInsensitiveContains(message) == true)
    #expect(!fileManager.fileExists(atPath: "\(home)/ran"))
    #expect(!store.state.isWorktreeArchived(topic.id))
  }

  @Test(.dependencies) func archiveForceDoesNotOverrideAMission() async throws {
    let fixture = try await makeFixture(script: "touch \"\(home)/ran\"")
    let topic = try fixture.worktree("topic")
    let coordination = fixture.coordination
    let request = MissionRegistration(
      id: "team", name: "Review", worktree: topic, parent: .person, seats: [.init(name: "lead", profileID: "p")])
    _ = try coordination.registerMission(request)
    let result = await send(fixture, "topic", force: true)
    #expect(result.error?.code == CLIErrorCode.worktreeBusy)
    #expect(result.error?.message.contains("team") == true)
    #expect(result.error?.message.contains("Close Missions") == true)
    #expect(result.error?.message.contains("archive or delete") == true)
    #expect(result.error?.message.contains("Missions off") == true)
    #expect(result.error?.message.contains("prowl mission close <id>") == true)
    #expect(
      try #require(result.error?.details).decode(as: WorktreeBusyDetails.self)
        == .init(reason: .mission, missionIDs: ["team"]))
    #expect(!fileManager.fileExists(atPath: "\(home)/ran"))
    #expect(!fixture.store.state.isWorktreeArchived(topic.id))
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
