import Clocks
import Foundation
import ProwlCLIShared
import SQLite3
import Testing

@testable import Prowl

/// Another process reads the coordination store while Prowl writes to it. A commit needs every
/// reader to release its lock first.
@MainActor
struct CoordinationLockTests {
  private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  private let pane = UUID()
  private let asker = UUID()

  @Test func writeWaitsForAShortRead() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let reader = try Reader(root)
    reader.release(after: .milliseconds(30))
    try store.hold(message("a"))
    #expect(try store.heldMessages().map(\.id) == ["a"])
  }

  @Test func openWaitsLongerThanAWrite() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try CoordinationStore(baseDirectory: root).hold(message("a"))
    let reader = try Reader(root)
    reader.release(after: .milliseconds(400))
    let store = try CoordinationStore(baseDirectory: root)
    #expect(try store.heldMessages().isEmpty)
  }

  @Test func deliveredMessageKeepsItsExitUntilTheReadEnds() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    do {
      let clock = TestClock()
      let queue = HeldMessageQueue(store: try CoordinationStore(baseDirectory: root), clock: clock)
      queue.attempt = { _ in .delivered }
      try queue.enqueue(message("a"))
      let reader = try Reader(root)
      await queue.flush(pane.uuidString)
      #expect(!queue.holds(target: pane.uuidString))
      #expect(queue.isRetrying)
      reader.release()
      await clock.advance(by: HeldMessageQueue.retryInterval)
      for _ in 0..<100 where queue.isRetrying { await Task.yield() }
      #expect(!queue.isRetrying)
    }
    #expect(try eventsAfterRestart() == [["message.held", "app", "a"], ["message.delivered", "app", "a"]])
  }

  /// One lock costs one wait, not one wait for each message.
  @Test func closedPaneWaitsOnceForAllItsMessages() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let ids = (0..<HeldMessageQueue.capacityPerTarget).map(String.init)
    do {
      let queue = HeldMessageQueue(store: try CoordinationStore(baseDirectory: root), clock: TestClock())
      for id in ids { try queue.enqueue(message(id)) }
      let reader = try Reader(root)
      #expect(ContinuousClock().measure { queue.targetClosed(pane.uuidString) } < .seconds(2))
      let start = ContinuousClock.now
      await queue.flushAll()
      #expect(ContinuousClock.now - start < .seconds(2))
      #expect(queue.isRetrying)
      reader.release()
      await queue.flushAll()
      #expect(!queue.isRetrying)
    }
    let exits = try eventsAfterRestart().filter { $0[0] != "message.held" }
    #expect(exits == ids.map { ["message.dropped", HeldMessageQueue.paneClosedCause, $0] })
  }

  @Test func inboxDeliveriesWaitOnceForTheReadToEnd() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    store.locateInbox(agentID: "worker", at: pane)
    let queue = HeldMessageQueue(store: store, clock: TestClock(), collect: {})
    let ids = (0..<HeldMessageQueue.capacityPerTarget).map(String.init)
    for id in ids {
      _ = try queue.enqueueInbox(
        InboxItem(id: id, kind: .message, sender: "s", wake: true), body: "x", target: pane.uuidString,
        recipient: "worker")
    }
    queue.attempt = { _ in .delivered }
    let reader = try Reader(root)
    let start = ContinuousClock.now
    await queue.flushAll()
    await queue.flushAll()
    #expect(ContinuousClock.now - start < .seconds(2))
    #expect(try store.unreadInbox(for: "worker").allSatisfy { $0.state == .queued })
    reader.release()
    await queue.flushAll()
    #expect(try store.unreadInbox(for: "worker").allSatisfy { $0.state == .delivered })
  }

  /// Both the delivery and the turn that ends after it wait for the lock. They must commit in order.
  @Test func questionTurnCountsOnceTheReadEnds() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let queue = try questionQueue(store)
    let reader = try Reader(root)
    await queue.flushAll()
    endTurn(queue)
    endTurn(queue)
    #expect(try store.unreadInbox(for: "b").map(\.state) == [.queued])
    #expect(queue.isRetrying)
    reader.release()
    await queue.flushAll()
    #expect(try store.unreadInbox(for: "b").map(\.kind) == [.reminder])
    #expect(try questionEvents(store) == ["question.asked", "question.reminded"])

    // The delivered reminder now waits for its own turn, which a second lock stops.
    let second = try Reader(root)
    endTurn(queue)
    #expect(try store.question(id: "q").state == .open)
    second.release()
    await queue.flushAll()
    #expect(try store.question(id: "q").state == .noAnswer)
    #expect(try store.unreadInbox(for: "a").map(\.kind) == [.noAnswer])
  }

  @Test func heldQuestionTurnDoesNotOutliveAnAnswer() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let queue = try questionQueue(store)
    await queue.flushAll()
    let reader = try Reader(root)
    endTurn(queue)
    #expect(queue.isRetrying)
    reader.release()
    _ = try store.replyToQuestion(id: "q", by: "b", sender: "Bob", text: "Blue")
    await queue.flushAll()
    #expect(try questionEvents(store) == ["question.asked", "question.answered"])
    #expect(try store.unreadInbox(for: "b").isEmpty)
  }

  /// A read after the turn cannot make that turn count.
  @Test func heldQuestionTurnIgnoresALaterRead() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let queue = try questionQueue(store)
    await queue.flushAll()
    let reader = try Reader(root)
    endTurn(queue)
    reader.release()
    _ = try store.ask(id: "new", from: (asker, "Alice"), to: "b", taskID: nil, text: "Where?")
    _ = try store.readInbox(id: "new", for: "b")
    await queue.flushAll()
    #expect(
      try store.database.run("SELECT record_id FROM events WHERE kind = 'question.reminded'") == [["q"]])
  }

  @Test(arguments: [false, true])
  func delayedInboxRecoveryStaysWithItsLaunch(ends: Bool) async throws {
    let fixture = try RecordFixture()
    let (id, _) = try fixture.goneRecord()
    let book = fixture.manager.agentRecords
    let queue = fixture.manager.heldMessages
    try fixture.owner.enqueueInbox(.init(id: "q", kind: .message, sender: "peer", wake: true), for: id, body: "q")
    let handler = fixture.resumeHandler(profile: fixture.profile()) { pane in
      book.hookReported(sessionID: "S1", surfaceID: pane)
    }
    let response = await handler.handle(envelope: RecordFixture.resume(id))
    try #require(response.ok)
    let pane = try #require(fixture.launchedPanes.first)
    // A pending write holds the recovery behind it until the timer retries.
    let reader = try Reader(fixture.root)
    _ = try fixture.launch()
    fixture.reportExactSession("S1", in: pane)
    fixture.reportExactSession("S1", in: pane)
    #expect(queue.isRetrying)
    #expect(fixture.owner.inboxOwner(at: pane) == nil)
    if ends {
      fixture.endAgent(in: pane)
      fixture.reportExactSession("other", in: pane)
    }
    reader.release()
    var lines: [String] = []
    queue.attempt = { message in
      lines.append(message.text)
      return .delivered
    }
    await queue.flushAll()
    await queue.flushAll()
    #expect(lines == (ends ? [] : [InboxPointer.line(["q"])]))
    #expect(fixture.owner.inboxOwner(at: pane) == (ends ? nil : id))
    #expect(try fixture.events(kinds: "agent.redelivery_dropped").count == (ends ? 1 : 0))
    #expect(try fixture.events(kinds: "inbox.delivered").count == (ends ? 0 : 1))
  }

  @Test func sessionChangesDuringALockDeliverOnlyTheLatestAssignment() async throws {
    let fixture = try RecordFixture()
    let pane = try fixture.launch()
    let book = fixture.manager.agentRecords
    fixture.reportExactSession("S1", in: pane)
    let task = try fixture.dispatch("job", to: pane)
    let reader = try Reader(fixture.root)
    book.hookReported(sessionID: "S2", surfaceID: pane)
    book.hookReported(sessionID: "S3", surfaceID: pane)
    #expect(fixture.dispatches.snapshot(dispatchID: task)?.binding?.task?.assignment == 1)
    reader.release()
    let queue = fixture.manager.heldMessages
    var lines: [String] = []
    queue.attempt = {
      lines.append($0.text)
      return .delivered
    }
    await queue.flushAll()
    await queue.flushAll()
    #expect(try fixture.sessionID() == "S3")
    #expect(fixture.dispatches.snapshot(dispatchID: task)?.binding?.task?.assignment == 3)
    #expect(lines == [AgentDispatchPrompt.pointer(id: task, assignment: 3)])
  }

  @Test func lockedLaunchPublishesOnlyTheCurrentOccupantAfterCommit() async throws {
    let fixture = try RecordFixture()
    let book = fixture.manager.agentRecords
    let queue = fixture.manager.heldMessages
    let reader = try Reader(fixture.root)
    let first = try CoordinationStore.$actor.withValue("caller") { try fixture.launch() }
    book.hookReported(sessionID: "hook", surfaceID: first)
    fixture.reportExactSession("older", in: first)
    book.surfaceClosed(first)
    book.agentEnded(first)
    book.launched(RecordFixture.plan(fixture.profileID), surfaceID: first, in: RecordFixture.worktree)
    fixture.reportExactSession("next", in: first)
    fixture.reportExactSession("next", in: first)
    book.hookReported(sessionID: "changed", surfaceID: first)
    book.hookReported(sessionID: "next", surfaceID: first)
    #expect(queue.isRetrying)
    #expect(book.agentID(surfaceID: first) == nil)
    #expect(book.agentIDsBySurfaceID.isEmpty)
    #expect(fixture.owner.inboxOwner(at: first) == nil)
    #expect(try fixture.events().isEmpty)
    reader.release()
    await queue.flushAll()
    await queue.flushAll()

    let old = try #require(try fixture.owner.agents(state: .gone).first)
    let current = try #require(book.agentID(surfaceID: first))
    #expect(old.goneReason == .paneClosed)
    #expect(old.sessionID == "hook")
    #expect(try book.record(id: current)?.sessionID == "next")
    #expect(fixture.owner.inboxPane(for: old.id) == nil)
    #expect(fixture.owner.inboxOwner(at: first) == current)
    #expect(book.agentIDsBySurfaceID == [first: current])
    #expect(!queue.isRetrying)
    #expect(
      try fixture.events() == [
        ["agent.started", "caller", old.id], ["agent.session", "app", old.id],
        ["agent.gone", "app.pane-closed", old.id], ["agent.started", "app", current],
        ["agent.session", "app", current], ["agent.session", "app", current],
        ["agent.session", "app", current],
      ])
  }

  @Test(arguments: [true, false])
  func lockedRetirementCannotOvertakeResume(endedByCommand: Bool) async throws {
    let fixture = try RecordFixture()
    let pane = try fixture.launch()
    let book = fixture.manager.agentRecords
    let queue = fixture.manager.heldMessages
    let id = try #require(book.agentID(surfaceID: pane))
    book.hookReported(sessionID: "S1", surfaceID: pane)
    let session = endedByCommand ? "S1" : "S2"
    let handler = fixture.resumeHandler(profile: fixture.profile()) { fixture.reportExactSession(session, in: $0) }
    let reader = try Reader(fixture.root)
    if !endedByCommand {
      book.hookReported(sessionID: session, surfaceID: pane)
      fixture.reportExactSession("stale", in: pane)
      book.agentEnded(pane)
    }
    let blocked = await handler.handle(envelope: RecordFixture.resume(id))
    #expect(blocked.error?.code == CLIErrorCode.agentsFailed)
    #expect(queue.isRetrying)
    #expect(fixture.owner.inboxOwner(at: pane) == nil)
    #expect(book.agentID(surfaceID: pane) == nil)
    reader.release()
    // The lock is gone, but the timer has not yet drained the old launch.
    let early = await handler.handle(envelope: RecordFixture.resume(id))
    #expect(early.error?.code == CLIErrorCode.agentsFailed)
    #expect(fixture.launchedPanes.isEmpty)
    await queue.flushAll()
    let gone = try #require(try book.goneRecords()?.first)
    #expect(gone.sessionID == session)
    #expect(gone.goneReason == .agentExit)
    #expect(await handler.handle(envelope: RecordFixture.resume(id)).ok)
    await queue.flushAll()
    let resumed = try #require(fixture.launchedPanes.first)
    #expect(try book.record(id: id)?.state == .live)
    #expect(book.agentIDsBySurfaceID == [resumed: id])
    #expect(try book.record(id: id)?.lastPane == resumed.uuidString)
    #expect(fixture.owner.inboxOwner(at: resumed) == id)
    #expect(fixture.owner.inboxOwner(at: pane) == nil)
    #expect(try fixture.events().map { $0[0] }.suffix(2) == ["agent.gone", "agent.resumed"])
  }

  @Test func aPendingFirstSessionKeepsTheTaskResumableAfterClose() async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let pane = try fixture.launch()
    let agent = try #require(fixture.manager.agentRecords.agentID(surfaceID: pane))
    let task = try fixture.dispatch("review", to: pane)

    // Settle the dispatch before the one-second retry, even on a slow runner.
    fixture.dispatches.pendingWrites.didQueue = {}
    let reader = try Reader(fixture.root)
    fixture.reportExactSession("first", in: pane)
    #expect(fixture.state.closeSurface(id: pane, confirmation: .skip))
    reader.release()
    await RecordFixture.settle(clock)
    let beforeRetry = try #require(try fixture.owner.agent(id: agent))
    #expect(beforeRetry.state == .live && beforeRetry.sessionID == nil)
    #expect(try fixture.owner.dispatch(id: task)?.record.state == .interrupted)

    await fixture.manager.heldMessages.flushAll()
    #expect(try fixture.owner.agent(id: agent)?.sessionID == "first")
    let handler = fixture.resumeHandler(profile: fixture.profile()) { fixture.reportExactSession("first", in: $0) }
    #expect(await handler.handle(envelope: RecordFixture.resume(agent)).ok)
    let resumed = try #require(fixture.launchedPanes.first)
    let moved = try #require(try fixture.owner.dispatch(id: task))
    #expect(moved.record.state == .pending && moved.binding?.surfaceID == resumed)
    #expect(moved.binding?.task?.assignment == 2)
    #expect(
      try fixture.dispatchEvents(task).map { $0[0] } == ["dispatch.bound", "dispatch.interrupted", "dispatch.resumed"])
  }

  /// The close and its undo both wait for the lock. A second close before the end of the lock wins.
  @Test(arguments: [false, true])
  func anUndoWaitsBehindTheWriteOfItsClose(closesAgain: Bool) async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let (agent, pane) = try fixture.launch(process: getpid())
    let task = try fixture.dispatch("review", to: pane)
    fixture.dispatches.pendingWrites.didQueue = {}
    let reader = try Reader(fixture.root)
    #expect(fixture.state.closeSurface(id: pane, confirmation: .skip))
    await RecordFixture.settle(clock)
    #expect(fixture.manager.undoClose())
    #expect(fixture.manager.agentRecords.agentID(surfaceID: pane) == nil)
    if closesAgain { #expect(fixture.state.closeSurface(id: pane, confirmation: .skip)) }
    reader.release()
    await fixture.manager.heldMessages.flushAll()

    #expect(try fixture.owner.agent(id: agent)?.state == (closesAgain ? .gone : .live))
    #expect(fixture.manager.agentRecords.agentID(surfaceID: pane) == (closesAgain ? nil : agent))
    if closesAgain {
      // The last undo still finds the agent.
      await RecordFixture.settle(clock)
      #expect(fixture.manager.undoClose())
      #expect(fixture.manager.agentRecords.agentID(surfaceID: pane) == agent)
    }
    let returned = try #require(try fixture.owner.dispatch(id: task))
    #expect(returned.record.state == .pending && returned.binding?.task?.assignment == 2)
  }

  @Test func lockedCancellationHidesTheTaskAndWithdrawsOnce() async throws {
    let fixture = try RecordFixture()
    let owner = fixture.owner
    let dispatches = fixture.dispatches
    let queue = fixture.manager.heldMessages
    let pane = try fixture.launch()
    let receiver = try fixture.launch()
    let other = try #require(owner.inboxOwner(at: receiver))
    let id = try fixture.dispatch("unseen", to: pane)
    let body = try #require(try owner.dispatch(id: id)?.binding?.task?.body)
    owner.offerQuestion = { _ in }
    _ = try owner.ask(id: "q", from: (pane, "Agent"), to: other, taskID: id, text: "Which?")
    var withdrawals = 0
    var attempts = 0
    owner.offerQuestion = { if $0.item.kind == .withdrawal { withdrawals += 1 } }
    queue.attempt = { _ in
      attempts += 1
      return .delivered
    }
    try queue.enqueue(
      .init(id: id, sender: "driver", target: pane.uuidString, text: AgentDispatchPrompt.pointer(id: id), isTask: true))
    let stream = try dispatches.observe(dispatchID: id)
    #expect(dispatches.subscriberCount(dispatchID: id) == 1)
    let reader = try Reader(fixture.root)
    CoordinationStore.$actor.withValue("caller") { dispatches.cancelIssuance(dispatchID: id) }
    dispatches.cancelIssuance(dispatchID: id)
    #expect(queue.isRetrying)
    withExtendedLifetime(stream) { #expect(dispatches.subscriberCount(dispatchID: id) == 0) }
    #expect(dispatches.pendingDispatches(surfaceID: pane).isEmpty)
    #expect(dispatches.snapshot(dispatchID: id) == nil)
    #expect(try owner.dispatch(id: id) == nil)
    #expect(throws: AgentDispatchStoreError.notFound) { try dispatches.observe(dispatchID: id) }
    #expect(try owner.readBody(body) == "unseen")
    #expect(try owner.question(id: "q").state == .open)
    #expect(withdrawals == 0)
    reader.release()
    #expect(throws: QuestionFailure.invalidTask) {
      try owner.ask(id: "late", from: (pane, "Agent"), to: other, taskID: id, text: "Late")
    }
    let next = try fixture.dispatch("new", to: pane)
    await queue.flushAll()
    await queue.flushAll()
    #expect(!queue.isRetrying)
    #expect(try owner.question(id: "q").state == .withdrawn)
    #expect(withdrawals == 1)
    #expect(attempts == 0)
    #expect(throws: (any Error).self) { try owner.readBody(body) }
    #expect(try fixture.dispatchEvents(id) == [["dispatch.bound", "app"], ["dispatch.cancelled", "caller"]])
    #expect(try owner.database.run("SELECT id FROM dispatches") == [[next]])
    #expect(dispatches.pendingDispatches(surfaceID: pane).map { $0.record.id } == [next])
  }

  @Test func aCancelledDispatchDoesNotBecomeInterruptedOnReopen() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    do {
      let owner = try CoordinationStore(baseDirectory: root)
      let dispatches = AgentDispatchStore(coordination: owner)
      let manager = WorktreeTerminalManager(
        runtime: GhosttyRuntime(), agentDispatchStore: dispatches, skipsSurfaceCreationForTesting: true)
      let id = try dispatches.issue().record.id
      let target = TabTarget(
        worktree: TabTargetWorktree(id: "wt", name: "main", path: "/repo", rootPath: "/repo", kind: "git"),
        tab: TabTargetTab(id: "tab", title: "Tab", selected: true),
        pane: TabTargetPane(id: pane.uuidString, title: "Pane", cwd: "/repo", focused: true))
      try dispatches.bind(dispatchID: id, binding: .init(surfaceID: pane, target: target, evidenceEpoch: UUID()))
      let reader = try Reader(root)
      dispatches.cancelIssuance(dispatchID: id)
      await manager.heldMessages.flushAll()
      #expect(manager.heldMessages.isRetrying)
      reader.release()
      await manager.heldMessages.flushAll()
      #expect(!manager.heldMessages.isRetrying)
    }
    #expect(try eventsAfterRestart().map { $0[0] } == ["dispatch.bound", "dispatch.cancelled"])
  }

  @Test func aRejectedStartDoesNotBlockOtherWrites() async throws {
    let fixture = try RecordFixture()
    try fixture.execute(
      """
      CREATE TRIGGER refuse BEFORE INSERT ON events WHEN NEW.kind = 'agent.started'
      BEGIN SELECT RAISE(ABORT, 'rejected'); END
      """)
    let queue = fixture.manager.heldMessages
    let pane = try fixture.launch()
    let book = fixture.manager.agentRecords
    book.hookReported(sessionID: "ignored", surfaceID: pane)
    #expect(!queue.isRetrying)
    #expect(book.agentID(surfaceID: pane) == nil)
    try fixture.execute("DROP TRIGGER refuse")
    let next = try fixture.launch()
    await queue.flushAll()
    let id = try #require(book.agentID(surfaceID: next))
    #expect(try fixture.events() == [["agent.started", "app", id]])
  }

  @Test func lockedWriteReportsTheSQLiteCode() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let reader = try Reader(root)
    defer { reader.release() }
    let error = #expect(throws: SQLiteFailure.self) { try store.hold(message("a")) }
    #expect(error?.isLock == true)
    #expect(ProwlLogger.errorIdentity(try #require(error)) == "error_domain=SQLite error_code=5")
  }

  /// One question for the agent in `pane`, ready to deliver.
  private func questionQueue(_ store: CoordinationStore) throws -> HeldMessageQueue {
    store.locateInbox(agentID: "a", at: asker)
    store.locateInbox(agentID: "b", at: pane)
    let queue = HeldMessageQueue(store: store, clock: TestClock(), collect: {})
    queue.attempt = { _ in .delivered }
    store.offerQuestion = { [weak queue] in queue?.offerNotice($0) }
    _ = try store.ask(id: "q", from: (asker, "Alice"), to: "b", taskID: nil, text: "Which?")
    return queue
  }

  private func endTurn(_ queue: HeldMessageQueue) {
    queue.targetChanged(pane.uuidString, state: .working)
    queue.targetChanged(pane.uuidString, state: .done)
  }

  private func questionEvents(_ store: CoordinationStore) throws -> [String] {
    try store.database.run("SELECT kind FROM events WHERE kind LIKE 'question.%' ORDER BY sequence").map { $0[0] }
  }

  private func message(_ id: String) -> CoordinationStore.HeldMessage {
    .init(id: id, sender: "s", target: pane.uuidString, text: "x")
  }

  /// The next owner drops every row that is still held, so a lost exit shows as `app.restart`.
  private func eventsAfterRestart() throws -> [[String]] {
    try CoordinationStore(baseDirectory: root).database
      .run("SELECT kind, actor, record_id FROM events ORDER BY sequence")
  }
}

/// A connection in a read transaction, as a second process has it. The folder lock of the store
/// keeps `CoordinationDatabase` out. It opens for writing, although it only reads: in one process,
/// a read-only connection makes the writer fail with an I/O error, not with the lock of a second process.
private nonisolated final class Reader: @unchecked Sendable {
  private let handle: OpaquePointer

  init(_ root: URL) throws {
    var connection: OpaquePointer?
    let path = root.appending(path: "state/coordination.sqlite").path
    guard sqlite3_open_v2(path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let connection,
      sqlite3_exec(connection, "BEGIN; SELECT count(*) FROM events", nil, nil, nil) == SQLITE_OK
    else { throw CocoaError(.fileReadUnknown) }
    handle = connection
  }

  deinit { sqlite3_close(handle) }

  func release() { sqlite3_exec(handle, "ROLLBACK", nil, nil, nil) }

  func release(after delay: DispatchTimeInterval) {
    DispatchQueue.global().asyncAfter(deadline: .now() + delay) { self.release() }
  }
}
