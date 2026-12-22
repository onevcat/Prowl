import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct CoordinationStoreTests {
  @Test func restartKeepsReceiptsAndInterruptsPendingWorkOnce() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let completed: AgentDispatchSnapshot
    let pending: String
    do {
      let owner = try CoordinationStore(baseDirectory: root)
      let store = AgentDispatchStore(coordination: owner)
      let id = try store.issue().record.id
      try store.bind(dispatchID: id, binding: binding)
      completed = try store.complete(
        surfaceID: binding.surfaceID, outcome: .succeeded, summary: "done"
      ).snapshot
      pending = try store.issue().record.id
      try store.bind(dispatchID: pending, binding: binding)
      #expect(throws: CoordinationStore.Failure.occupied) {
        try CoordinationStore(baseDirectory: root)
      }
      #expect(store.snapshot(dispatchID: pending)?.record.state == .pending)
    }
    let owner = try CoordinationStore(baseDirectory: root)
    let store = AgentDispatchStore(coordination: owner)
    #expect(store.snapshot(dispatchID: completed.record.id) == completed)
    #expect(store.snapshot(dispatchID: pending)?.record.state == .interrupted)
    let handler = AgentWaitCommandHandler(
      observeDispatch: { id in
        do { return .success(try store.observe(dispatchID: id)) } catch { return .failure(.notFound) }
      },
      revalidateDispatch: { store.revalidate($0) })
    func wait(_ id: String) async -> CommandResponse {
      await handler.handle(
        envelope: CommandEnvelope(
          output: .json,
          command: .agentsWait(AgentWaitInput(mode: .dispatch, dispatchID: id, timeoutSeconds: 1))))
    }
    let success = await wait(completed.record.id)
    #expect(success.ok)
    let failure = await wait(pending)
    #expect(failure.error?.code == CLIErrorCode.dispatchInterrupted)
    let details = try #require(failure.error?.details).decode(as: AgentWaitErrorDetails.self)
    guard case .dispatch(let dispatch) = details else {
      Issue.record("Missing interrupted dispatch")
      return
    }
    #expect(dispatch.record.id == pending)
    #expect(dispatch.record.state == .interrupted)
    #expect(store.pendingSnapshot(surfaceID: binding.surfaceID) == nil)
    #expect(
      try store.abandon(dispatchID: pending, reason: "stop").snapshot.record.state == .abandoned)
    #expect(
      FileManager.default.fileExists(atPath: root.appending(path: "state/coordination.sqlite").path)
    )
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "config").path))
  }

  private let binding = AgentDispatchBinding(
    surfaceID: UUID(),
    target: TabTarget(
      worktree: TabTargetWorktree(
        id: "wt", name: "main", path: "/repo", rootPath: "/repo", kind: "git"),
      tab: TabTargetTab(id: "tab", title: "Tab", selected: true),
      pane: TabTargetPane(id: "pane", title: "Pane", cwd: "/repo", focused: true)),
    evidenceEpoch: UUID())

  @Test func onlyBoundDispatchesSurviveAndFallbackCannotTouchTheOwner() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = AgentDispatchStore.live(baseDirectory: root)
    let owner = try #require(first.coordination)
    let reserved = try first.issue().record.id
    #expect(try owner.dispatch(id: reserved) == nil)
    first.cancelIssuance(dispatchID: reserved)
    let id = try first.issue().record.id
    try first.bind(dispatchID: id, binding: binding)
    let fallback = AgentDispatchStore.live(baseDirectory: root)
    #expect(fallback.coordination == nil)
    #expect(fallback.snapshot(dispatchID: id) == nil)
    let local = try fallback.issue().record.id
    try fallback.bind(dispatchID: local, binding: binding)
    _ = try fallback.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: "local")
    #expect(try owner.dispatch(id: local) == nil)
    #expect(try owner.dispatch(id: id)?.record.state == .pending)
    first.cancelIssuance(dispatchID: id)
    #expect(try owner.dispatch(id: id) == nil)
  }

  @Test func durableReceiptsOutliveTheOldLimitAndReplayCreatesNoEvent() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    var ids: [String] = []
    do {
      let store = AgentDispatchStore.live(baseDirectory: root)
      for index in 0...256 {
        let id = try store.issue().record.id
        ids.append(id)
        try CoordinationStore.$actor.withValue("pane:parent") { try store.bind(dispatchID: id, binding: binding) }
        let result = try store.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: String(index))
        #expect(!result.replayed)
      }
      let retry = try store.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: "256")
      #expect(retry.replayed)
      #expect(store.snapshot(dispatchID: ids[0])?.record.state == .completed)
    }
    let database = try CoordinationDatabase(directory: root.appending(path: "state"))
    let events = try database.run("SELECT actor, kind, record_id FROM events ORDER BY sequence")
    #expect(events.count == 514)
    #expect(events.first == ["pane:parent", "dispatch.bound", ids[0]])
    #expect(events.last == ["pane:" + binding.surfaceID.uuidString, "dispatch.completed", ids[256]])
  }

  @Test func migrationPreservesPendingRowsAndRecoveryRunsOnce() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appending(path: "state")
    do {
      let database = try CoordinationDatabase(directory: directory)
      try database.run(
        "CREATE TABLE events(sequence INTEGER PRIMARY KEY, time TEXT, actor TEXT, kind TEXT, record_id TEXT)")
      try database.run(
        """
        CREATE TABLE dispatches(id TEXT PRIMARY KEY, created TEXT, binding TEXT,
          state TEXT, changed TEXT, detail TEXT, body TEXT)
        """
      )
      let encoded = try #require(String(data: JSONEncoder().encode(binding), encoding: .utf8))
      try database.run("INSERT INTO dispatches VALUES ('old', '1', ?, 'pending', '1', '', '')", [encoded])
      try database.run("PRAGMA user_version = 1")
    }
    let message = CoordinationStore.HeldMessage(id: "h1", sender: "s", target: "t", text: "one\ntwo")
    do {
      let store = try CoordinationStore(baseDirectory: root)
      try store.hold(message)
      #expect(try store.dispatch(id: "old")?.record.state == .interrupted)
    }
    do {
      // A restored pane is a new surface: the next owner drops what still waits (A2).
      let store = try CoordinationStore(baseDirectory: root)
      #expect(try store.heldMessages().isEmpty)
      let delivered = CoordinationStore.HeldMessage(id: "h2", sender: "s", target: "t", text: "three")
      try store.hold(delivered)
      #expect(try store.heldMessages() == [delivered])
      try store.removeHeldMessage(id: "h2", exit: .delivered)
      try store.removeHeldMessage(id: "h2", exit: .delivered)
      #expect(try store.heldMessages().isEmpty)
    }
    let database = try CoordinationDatabase(directory: directory)
    #expect(try database.run("PRAGMA user_version") == [["7"]])
    #expect(try database.run("SELECT count(*) FROM agents") == [["0"]])
    #expect(
      try database.run("SELECT kind, actor FROM events ORDER BY sequence") == [
        ["dispatch.interrupted", "app.restart"], ["message.held", "app"], ["message.dropped", "app.restart"],
        ["message.held", "app"], ["message.delivered", "app"],
      ])
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "coordination-bodies").path).isEmpty
    )
  }

  @Test func eventFailureRollsBackTheRowAndBody() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appending(path: "state")
    do {
      let database = try CoordinationDatabase(directory: directory)
      try database.migrate()
      try database.run(
        """
        CREATE TRIGGER fail_event BEFORE INSERT ON events WHEN NEW.kind != 'dispatch.bound'
        BEGIN SELECT RAISE(ABORT, 'event failed'); END
        """)
    }
    do {
      let store = AgentDispatchStore.live(baseDirectory: root)
      let owner = try #require(store.coordination)
      let id = try store.issue().record.id
      try store.bind(dispatchID: id, binding: binding)
      #expect(throws: AgentDispatchStoreError.storageFailed) {
        try store.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: "not saved")
      }
      #expect(store.snapshot(dispatchID: id)?.record.state == .pending)
      #expect(try owner.dispatch(id: id)?.record.state == .pending)
      #expect(throws: CoordinationStore.Failure.database) {
        try owner.hold(.init(id: "h", sender: "s", target: "t", text: "not saved"))
      }
      #expect(try owner.heldMessages().isEmpty)
    }
    let database = try CoordinationDatabase(directory: directory)
    #expect(try database.run("SELECT kind FROM events") == [["dispatch.bound"]])
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "coordination-bodies").path).isEmpty
    )
  }

  @Test func stateCannotRedirectToConfig() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appending(path: "config")
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: root.appending(path: "state"), withDestinationURL: config)
    #expect(throws: WorkflowHistoryError.self) { try CoordinationStore(baseDirectory: root) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: config.path).isEmpty)
  }

  private func rejectUntilRecovery(_ kind: String, in root: URL) throws {
    let database = try CoordinationDatabase(directory: root.appending(path: "state"))
    try database.migrate()
    try database.run(
      """
      CREATE TRIGGER fault BEFORE INSERT ON events
      WHEN NEW.kind = '\(kind)' AND NOT EXISTS (SELECT 1 FROM held_messages WHERE id = 'ready')
      BEGIN SELECT RAISE(ABORT, 'temporary failure'); END
      """)
  }

  private func recover(_ owner: CoordinationStore) throws {
    try owner.hold(.init(id: "ready", sender: "s", target: "t", text: "restored"))
  }

  @Test func failedCloseWakesWaitersAndCanBeRecoveredByID() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    try rejectUntilRecovery("dispatch.gone", in: root)
    let owner = try CoordinationStore(baseDirectory: root)
    let store = AgentDispatchStore(coordination: owner, coalescingClock: YieldingClock())
    let id = try store.issue().record.id
    try store.bind(dispatchID: id, binding: binding)
    let stream = try store.observe(dispatchID: id)
    let surfaceID = binding.surfaceID
    let deadline = TestClock()
    let handler = AgentWaitCommandHandler(
      observeDispatch: { _ in .success(stream) },
      revalidateDispatch: { event in
        // Close only once the waiter has seen the pending record.
        let current = store.revalidate(event)
        if case .snapshot = event { store.surfaceClosed(surfaceID: surfaceID) }
        return current
      },
      clock: deadline)
    let envelope = CommandEnvelope(
      output: .json, command: .agentsWait(.init(mode: .dispatch, dispatchID: id, timeoutSeconds: 5)))
    // Keep the CLI deadline frozen. The bounded test helper still cancels a stuck waiter.
    let task = Task { await handler.handle(envelope: envelope) }
    let result = await advance(deadline, by: .zero, until: task)
    let response = try #require(result)
    #expect(response.error?.code == CLIErrorCode.dispatchFailed)
    let details = try #require(response.error?.details).decode(as: AgentWaitErrorDetails.self)
    guard case .dispatch(let dispatch) = details else {
      Issue.record("Expected a pending dispatch while the result cannot be saved")
      return
    }
    #expect(dispatch.record.id == id)
    #expect(dispatch.record.state == .pending)
    #expect(dispatch.screen == nil)

    let retry = AgentWaitCommandHandler(
      observeDispatch: { id in
        do {
          return .success(try store.observe(dispatchID: id))
        } catch let error as AgentDispatchStoreError {
          return .failure(error)
        } catch {
          return .failure(.notFound)
        }
      },
      revalidateDispatch: { store.revalidate($0) })
    let unavailable = await retry.handle(envelope: envelope)
    #expect(unavailable.error?.code == CLIErrorCode.dispatchFailed)
    #expect(unavailable.error?.details == nil)
    #expect(try owner.dispatch(id: id)?.record.state == .pending)
    try recover(owner)
    let recovered = await retry.handle(envelope: envelope)
    #expect(recovered.error?.code == CLIErrorCode.agentGone)
    #expect(try owner.dispatch(id: id)?.record.state == .gone)
  }

  @Test(arguments: ["gone", "completed", "abandoned"])
  func failedCloseRetriesWithoutOverwritingTheWinner(_ winner: String) async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    try rejectUntilRecovery("dispatch.gone", in: root)
    do {
      let clock = TestClock()
      let owner = try CoordinationStore(baseDirectory: root)
      var stampedClose = false
      let store = AgentDispatchStore(
        coordination: owner,
        now: {
          stampedClose = true
          return Date()
        },
        coalescingClock: clock)
      let id = try store.issue().record.id
      try store.bind(dispatchID: id, binding: binding)
      // The next timestamp and the first write attempt happen in one main-actor turn.
      // A pending row alone cannot tell us whether the fault has fired yet.
      stampedClose = false
      store.surfaceClosed(surfaceID: binding.surfaceID)
      await waitUntil(minimumPolls: 1) {
        await clock.advance(by: .milliseconds(300))
        return stampedClose
      }
      #expect(try owner.dispatch(id: id)?.record.state == .pending)
      try recover(owner)
      if winner == "completed" {
        _ = try store.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: "finished")
      } else if winner == "abandoned" {
        _ = try store.abandon(dispatchID: id, reason: "stop")
      }
      // Give the retry its turn even when another write already won.
      await waitUntil(minimumPolls: 1) {
        await clock.advance(by: .milliseconds(300))
        return store.snapshot(dispatchID: id)?.record.isTerminal == true
      }
      #expect(try owner.dispatch(id: id)?.record.state.rawValue == winner)
    }
    let database = try CoordinationDatabase(directory: root.appending(path: "state"))
    #expect(
      try database.run("SELECT kind FROM events WHERE kind LIKE 'dispatch.%' ORDER BY sequence") == [
        ["dispatch.bound"], ["dispatch." + winner],
      ])
  }

  @Test(arguments: [true, false])
  func failedWorkflowSettlementReleasesThePaneAndPreservesTheNextReceipt(_ delivered: Bool) async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    try rejectUntilRecovery(delivered ? "dispatch.completed" : "dispatch.abandoned", in: root)
    let owner = try CoordinationStore(baseDirectory: root)
    let store = AgentDispatchStore(coordination: owner, coalescingClock: YieldingClock())
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(), agentDispatchStore: store, skipsSurfaceCreationForTesting: true)
    let bridge = LiveWorkflowActivationBridge(terminalManager: manager, resolveTarget: { _ in nil })
    let id = try store.issue().record.id
    try store.bind(dispatchID: id, binding: binding)
    if delivered {
      bridge.completeActivation(dispatchID: id, summary: "first")
    } else {
      bridge.abandonActivation(dispatchID: id, reason: "cancel")
    }
    #expect(store.pendingSnapshot(surfaceID: binding.surfaceID) == nil)
    #expect(try owner.dispatch(id: id)?.record.state == .pending)
    let next = try store.issue().record.id
    try store.bind(dispatchID: next, binding: binding)
    try recover(owner)
    _ = try store.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: "second")
    // There is no suspension before recovery. Wait for the retry to commit, not a timer drain.
    await waitUntil { store.snapshot(dispatchID: id)?.record.isTerminal == true }
    let result = try #require(try owner.dispatch(id: id))
    #expect(result.record.state == (delivered ? .completed : .abandoned))
    let replay = try store.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: "second")
    #expect(replay.replayed)
    #expect(replay.snapshot.record.id == next)
  }

  @Test(arguments: [LifecycleResource.tab, .pane])
  func rejectedBindingCannotBeRestoredWithUndo(_ resource: LifecycleResource) throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    try rejectUntilRecovery("dispatch.bound", in: root)
    let owner = try CoordinationStore(baseDirectory: root)
    let store = AgentDispatchStore(coordination: owner)
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(), agentDispatchStore: store, skipsSurfaceCreationForTesting: true)
    let worktree = Worktree(id: "wt", name: "wt", detail: "wt", workingDirectory: root, repositoryRootURL: root)
    let state = manager.state(for: worktree)
    let tab = try #require(state.createTab())
    let anchor = try #require(state.focusedSurfaceId(in: tab))
    let pane = resource == .tab ? anchor : try state.createSplit(of: anchor, direction: .right, initialInput: nil).get()
    let view = try #require(state.surfaceView(for: pane))
    let id = try store.issue().record.id
    #expect(throws: AgentDispatchStoreError.storageFailed) {
      try store.bind(dispatchID: id, binding: .init(surfaceID: pane, target: binding.target, evidenceEpoch: UUID()))
    }
    state.rollbackProfileLaunch(resource, tabID: tab.rawValue.uuidString, paneID: pane.uuidString)
    store.cancelIssuance(dispatchID: id)
    #expect(!view.isPendingClose)
    #expect(state.surfaceView(for: pane) == nil)
    #expect(!manager.undoClose())
    #expect(store.snapshot(dispatchID: id) == nil)
    #expect(try owner.dispatch(id: id) == nil)
  }

  /// docs-ai 103 A6a: a hook session whose write failed stays pending. The next report writes it
  /// (not the detector's ID), and so does the end of the record.
  @Test func aFailedHookSessionIsWrittenAtTheNextReportAndBeforeTheRecordEnds() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    try rejectUntilRecovery("agent.session", in: root)
    let owner = try CoordinationStore(baseDirectory: root)
    let book = AgentRecordBook(store: owner)
    let worktree = Worktree(
      id: "/tmp/repo/hooks", name: "hooks", detail: "", workingDirectory: URL(fileURLWithPath: "/tmp/repo/hooks"),
      repositoryRootURL: URL(fileURLWithPath: "/tmp/repo"))
    let plan = AgentProfileLaunchPlan(
      profileID: UUID(), profileName: "Reviewer", runtime: .claude,
      invocation: AgentInvocation(executable: "claude", arguments: []), commandEnvironment: [], placement: .tab,
      splitDirection: .right, surfaceEnvironment: [:], dedicatedHome: nil)
    let pane = UUID()
    let closing = UUID()
    book.launched(plan, surfaceID: pane, in: worktree)
    book.launched(plan, surfaceID: closing, in: worktree)
    func session(_ surfaceID: UUID) throws -> String? {
      try owner.agent(id: try #require(book.agentID(surfaceID: surfaceID)))?.sessionID
    }
    func detect(_ session: String, in surfaceID: UUID) {
      book.detected(
        ActiveAgentEntry(
          id: surfaceID, worktreeID: worktree.id, worktreeName: "hooks", workingDirectory: nil,
          tabID: TerminalTabID(rawValue: UUID()), paneTitle: "Agent", surfaceID: surfaceID, paneIndex: 1,
          iconLookupToken: "claude", agent: .claude,
          session: AgentSession(id: session, transcriptPath: nil, source: .processLog, confidence: .exact),
          rawState: .working, displayState: .working, lastChangedAt: Date()))
    }

    book.hookReported(sessionID: "hooked", surfaceID: pane)
    detect("lagging", in: pane)
    #expect(try session(pane) == nil)
    try recover(owner)
    detect("lagging", in: pane)
    #expect(try session(pane) == "hooked")
    // Only now does the hook own the session.
    detect("later", in: pane)
    #expect(try session(pane) == "hooked")

    try owner.removeHeldMessage(id: "ready", exit: .delivered)
    book.hookReported(sessionID: "last-words", surfaceID: closing)
    let agentID = try #require(book.agentID(surfaceID: closing))
    try recover(owner)
    book.surfaceClosed(closing)
    let gone = try #require(try owner.agent(id: agentID))
    #expect(gone.state == .gone && gone.sessionID == "last-words")
  }

  private func temporaryRoot() -> URL {
    FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  }
}

extension CoordinationStoreTests {
  @Test func a3AndStepBindingsSurviveOneRestartWithoutReclaimingThePane() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    do {
      let database = try CoordinationDatabase(directory: root.appending(path: "state"))
      try database.migrate()
      let legacy = try #require(String(data: JSONEncoder().encode(binding), encoding: .utf8))
      try database.run(
        "INSERT INTO dispatches VALUES ('old', '1', json_remove(?, '$.purpose'), 'pending', '1', '', '')",
        [legacy])
      var step = binding
      step.purpose = .workflowStep
      let encoded = try #require(String(data: JSONEncoder().encode(step), encoding: .utf8))
      try database.run("INSERT INTO dispatches VALUES ('step', '2', ?, 'pending', '2', '', '')", [encoded])
    }
    let store = AgentDispatchStore.live(baseDirectory: root)
    let old = try #require(store.snapshot(dispatchID: "old"))
    let step = try #require(store.snapshot(dispatchID: "step"))
    #expect(old.binding?.purpose == .dispatch)
    #expect(step.binding?.purpose == .workflowStep)
    #expect(old.record.state == .interrupted && step.record.state == .interrupted)
    #expect(store.pendingSnapshot(surfaceID: binding.surfaceID) == nil)
    #expect(store.pendingSnapshot(surfaceID: binding.surfaceID, purpose: .workflowStep) == nil)
    #expect(try store.abandon(dispatchID: "step", reason: "retire").snapshot.record.state == .abandoned)
    #expect(try store.abandon(dispatchID: "step", reason: "retire").replayed)
  }

  @Test func aStepCannotAnswerOrEvictAnOrdinaryReceipt() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AgentDispatchStore.live(baseDirectory: root)
    let task = try store.issue().record.id
    try store.bind(dispatchID: task, binding: binding)
    var step = binding
    step.purpose = .workflowStep
    let id = try store.issue().record.id
    try store.bind(dispatchID: id, binding: step)
    #expect(throws: AgentDispatchStoreError.sourceMismatch) {
      try store.complete(dispatchID: id, outcome: .succeeded, summary: "task", callerSurfaceID: step.surfaceID)
    }
    _ = try store.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: "task")
    store.settleWorkflow(dispatchID: id, result: .delivered("step"))
    let replay = try store.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: "task")
    #expect(replay.replayed && replay.snapshot.record.id == task)
    let database = try #require(store.coordination)
    #expect(try database.dispatch(id: id)?.binding?.purpose == .workflowStep)
    #expect(try database.dispatch(id: task)?.binding?.purpose == .dispatch)
  }

  @Test func version2GainsAgentRecordsAndKeepsItsRows() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appending(path: "state")
    do {
      let database = try CoordinationDatabase(directory: directory)
      try database.run(
        "CREATE TABLE events(sequence INTEGER PRIMARY KEY, time TEXT, actor TEXT, kind TEXT, record_id TEXT)")
      try database.run(
        """
        CREATE TABLE dispatches(id TEXT PRIMARY KEY, created TEXT, binding TEXT,
          state TEXT, changed TEXT, detail TEXT, body TEXT)
        """
      )
      try database.run("CREATE TABLE held_messages(id TEXT PRIMARY KEY, sender TEXT, target TEXT, body TEXT)")
      let encoded = try #require(String(data: JSONEncoder().encode(binding), encoding: .utf8))
      try database.run(
        "INSERT INTO dispatches VALUES ('old', '1', ?, 'completed', '2', 'succeeded', ?)", [encoded, ""])
      try database.run("PRAGMA user_version = 2")
    }
    let record = AgentRecord(
      id: "a1", created: Date(timeIntervalSinceReferenceDate: 1), changed: Date(timeIntervalSinceReferenceDate: 1),
      state: .live, profileID: "profile", runtime: "codex",
      worktree: .init(id: "wt", path: "/repo", root: "/repo", branch: "main"), lastPane: "pane")
    do {
      let store = try CoordinationStore(baseDirectory: root)
      try CoordinationStore.$actor.withValue("cli:42") { try store.startAgent(record) }
      try store.updateAgentSession(id: "a1", sessionID: "s1")
      #expect(try store.agents(state: .live).map(\.sessionID) == ["s1"])
      #expect(try store.agents(state: .gone).isEmpty)
    }
    do {
      let store = try CoordinationStore(baseDirectory: root)
      let gone = try #require(try store.agents(state: .gone).first)
      #expect(gone.id == "a1" && gone.goneReason == .restart && gone.sessionID == "s1")
      #expect(gone.worktree == record.worktree && gone.lastPane == "pane" && gone.created == record.created)
      // A gone record is final.
      #expect(throws: CoordinationStore.Failure.invalidRecord) { try store.retireAgent(id: "a1", reason: .agentExit) }
      #expect(throws: CoordinationStore.Failure.invalidRecord) {
        try store.updateAgentSession(id: "a1", sessionID: "s2")
      }
    }
    let database = try CoordinationDatabase(directory: directory)
    #expect(try database.run("PRAGMA user_version") == [["7"]])
    #expect(try database.run("SELECT state FROM dispatches WHERE id = 'old'") == [["completed"]])
    #expect(
      try database.run("SELECT kind, actor FROM events ORDER BY sequence") == [
        ["agent.started", "cli:42"], ["agent.session", "app"], ["agent.gone", "app.restart"],
      ])
  }
}

extension CoordinationStoreTests {
  @Test func taskReceiptsStayAddressableAfterAnotherTaskFinishes() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AgentDispatchStore(coordination: try CoordinationStore(baseDirectory: root))
    let pane = binding.surfaceID
    let firstID = try store.issue(taskBody: "first").record.id
    let secondID = try store.issue(taskBody: "second").record.id
    #expect(firstID != secondID)
    #expect(firstID.range(of: "^j[0-9a-f]{12}$", options: .regularExpression) != nil)
    try store.bind(dispatchID: firstID, binding: binding)
    try store.bind(dispatchID: secondID, binding: binding)
    #expect(store.pendingDispatches(surfaceID: pane).map { $0.record.id } == [firstID, secondID])
    #expect(try store.taskBody(id: firstID, caller: pane) == "first")
    #expect(throws: AgentDispatchStoreError.sourceMismatch) {
      try store.taskBody(id: secondID, caller: UUID())
    }
    func answer(_ id: String, version: Int = 1) throws -> AgentDispatchMutationResult {
      try store.answerTask(id: id, caller: pane, assignment: version, outcome: .succeeded, summary: id)
    }
    #expect(throws: AgentDispatchStoreError.sourceMismatch) { try answer(firstID, version: 2) }
    let first = try answer(firstID)
    #expect(try answer(firstID).replayed)
    #expect(throws: AgentDispatchStoreError.sourceMismatch) {
      try store.complete(surfaceID: pane, outcome: .succeeded, summary: firstID)
    }
    #expect(store.pendingDispatches(surfaceID: pane).map { $0.record.id } == [secondID])
    _ = try answer(secondID)
    #expect(try answer(firstID).snapshot == first.snapshot)
  }
}

extension CoordinationStoreTests {
  @Test(arguments: ["pane", "agent", "restart"])
  func waitReportsTheLossOfAQueuedPointer(_ loss: String) async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let pane = binding.surfaceID.uuidString
    let id: String
    var store: AgentDispatchStore?
    do {
      let live = AgentDispatchStore(coordination: try CoordinationStore(baseDirectory: root))
      let queue = HeldMessageQueue(store: live.coordination, clock: TestClock())
      queue.tasks = live
      id = try live.issue(taskBody: "blocked").record.id
      try live.bind(dispatchID: id, binding: binding)
      try queue.enqueue(
        .init(
          id: id, sender: "driver", target: pane,
          text: AgentDispatchPrompt.pointer(id: id), isTask: true))
      if loss == "pane" {
        live.surfaceClosed(surfaceID: binding.surfaceID)
        queue.targetClosed(pane)
      } else if loss == "agent" {
        queue.targetAgentGone(pane)
      }
      if loss != "restart" { store = live }
    }
    let current = try store ?? AgentDispatchStore(coordination: CoordinationStore(baseDirectory: root))
    let handler = AgentWaitCommandHandler(
      observeDispatch: { key in
        do { return .success(try current.observe(dispatchID: key)) } catch { return .failure(.notFound) }
      },
      revalidateDispatch: { current.revalidate($0) })
    let response = await handler.handle(
      envelope: .init(output: .json, command: .agentsWait(.init(mode: .dispatch, dispatchID: id, timeoutSeconds: 1))))
    #expect(response.error?.code == (loss == "restart" ? CLIErrorCode.dispatchInterrupted : CLIErrorCode.agentGone))
    let details = try #require(response.error?.details).decode(as: AgentWaitErrorDetails.self)
    guard case .dispatch(let value) = details else {
      Issue.record("Expected a dispatch failure")
      return
    }
    #expect(value.record.id == id)
    #expect(value.record.state == (loss == "restart" ? .interrupted : .gone))
  }

  @Test func queuedPointersSkipSettledTasksAndNeverRetryAnUnconfirmedPaste() async throws {
    let store = AgentDispatchStore()
    let queue = HeldMessageQueue(store: nil, clock: TestClock())
    queue.tasks = store
    let pane = binding.surfaceID.uuidString
    func enqueue() throws -> String {
      let id = try store.issue(taskBody: "check").record.id
      try store.bind(dispatchID: id, binding: binding)
      try queue.enqueue(
        .init(id: id, sender: "driver", target: pane, text: AgentDispatchPrompt.pointer(id: id), isTask: true))
      return id
    }
    let first = try enqueue()
    let second = try enqueue()
    _ = try store.abandon(dispatchID: first, reason: "cancelled")
    var attempts: [String] = []
    queue.attempt = { message in
      attempts.append(message.id)
      return .discard(cause: HeldMessageQueue.unconfirmedCause)
    }
    await queue.flush(pane)
    await queue.flush(pane)
    #expect(attempts == [second])
    #expect(!queue.holds(target: pane))
    #expect(store.snapshot(dispatchID: second)?.record.state == .abandoned)
  }

  @Test func failedTaskBindingRollsBackThePromptAndReceipt() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    try rejectUntilRecovery("dispatch.bound", in: root)
    let database = try CoordinationStore(baseDirectory: root)
    let store = AgentDispatchStore(coordination: database)
    let id = try store.issue(taskBody: "not committed").record.id
    #expect(throws: AgentDispatchStoreError.storageFailed) { try store.bind(dispatchID: id, binding: binding) }
    #expect(try database.dispatch(id: id) == nil)
    #expect(store.pendingDispatches(surfaceID: binding.surfaceID).isEmpty)
    let bodies = root.appending(path: "state/coordination-bodies")
    #expect(try FileManager.default.contentsOfDirectory(atPath: bodies.path).isEmpty)
  }

  @Test func taskAnswersRequireTheCurrentHolderAndAssignment() async throws {
    let store = AgentDispatchStore()
    let id = try store.issue(taskBody: "first").record.id
    try store.bind(dispatchID: id, binding: binding)
    let correct = binding.surfaceID
    func answer(from pane: UUID, version: Int) async -> CommandResponse {
      let handler = TaskCommandHandler(store: store, resolveCaller: { _ in .init(worktreeID: "w", surfaceID: pane) })
      return await handler.handle(
        envelope: .init(
          output: .json, command: .task(.init(action: .fail, id: id, assignment: version, summary: "blocked"))),
        context: .init(callerProcessID: 100))
    }
    #expect(await answer(from: UUID(), version: 1).error?.code == CLIErrorCode.dispatchSourceMismatch)
    let stale = await answer(from: correct, version: 2)
    #expect(stale.error?.code == "TASK_STALE_ASSIGNMENT")
    #expect(stale.error?.details != nil)
    #expect(store.snapshot(dispatchID: id)?.record.state == .pending)
    let result = await answer(from: correct, version: 1)
    let payload = try #require(result.data).decode(as: DispatchCompleteCommandPayload.self)
    #expect(payload.receipt.id == id && payload.receipt.outcome == .failed)
    #expect(throws: AgentDispatchStoreError.alreadyCompleted) {
      try store.answerTask(id: id, caller: correct, assignment: 1, outcome: .succeeded, summary: "changed")
    }
  }
}
