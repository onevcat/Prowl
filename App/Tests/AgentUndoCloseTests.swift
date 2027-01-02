import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The undo of a close brings the pane back, and its agent never stopped (docs-ai 069 and 103 A6a).
@MainActor
struct AgentUndoCloseTests {
  private let clock = TestClock()
  private let fixture: RecordFixture

  init() throws { fixture = try RecordFixture(clock: clock) }

  private var book: AgentRecordBook { fixture.manager.agentRecords }
  private var queue: HeldMessageQueue { fixture.manager.heldMessages }
  private var store: CoordinationStore { fixture.owner }

  private func close(_ pane: UUID) { #expect(fixture.state.closeSurface(id: pane, confirmation: .skip)) }
  private func undo() { #expect(fixture.manager.undoClose()) }

  private func reason(_ agentID: String) throws -> AgentRecord.GoneReason? { try store.agent(id: agentID)?.goneReason }

  private func allEvents() throws -> [[String]] { try fixture.events(kinds: "%") }

  @Test func theSameProcessIsTheAgentOfTheRecordAgain() throws {
    let (id, pane) = try fixture.launch(process: getpid())
    for _ in 0..<2 {
      close(pane)
      #expect(try store.agent(id: id)?.state == .gone && book.agentID(surfaceID: pane) == nil)
      undo()
      #expect(book.agentID(surfaceID: pane) == id && store.inboxOwner(at: pane) == id)
    }
    // The redo closes the pane again, and its undo is one more undo.
    #expect(fixture.manager.redoClose())
    #expect(try reason(id) == .paneClosed)
    undo()
    let record = try #require(try store.agent(id: id))
    #expect(record.state == .live && record.sessionID == "S1" && record.lastPane == pane.uuidString)
    let resumed = ["agent.resumed", "app.undo-close", id]
    #expect(try fixture.events(kinds: "agent.resumed") == [resumed, resumed, resumed])

    // From here it is an ordinary agent.
    fixture.report(process: getpid(), in: pane)
    fixture.endAgent(in: pane)
    #expect(try reason(id) == .agentExit)
  }

  enum Process: CaseIterable { case ended, stopped, reusedPID }

  /// Only the reason of the record changes: nobody lost the agent a second time.
  @Test(arguments: Process.allCases)
  func anAgentThatDoesNotRunKeepsItsRecordGone(process kind: Process) async throws {
    let process = try StoppableProcess()
    defer { process.end() }
    let giver = try fixture.launch(process: getpid(), session: "S2")
    let worker = try fixture.launch(process: process.pid)
    let task = try CoordinationStore.$actor.withValue("pane:" + giver.pane.uuidString) {
      try fixture.dispatch("review", to: worker.pane)
    }
    switch kind {
    case .ended, .stopped: break
    case .reusedPID:
      // Prowl saw this pid with another start time.
      let other = AgentRecordBook(store: store, processStartDate: { _ in Date(timeIntervalSince1970: 1) })
      let pane = UUID()
      other.launched(RecordFixture.plan(fixture.profileID), surfaceID: pane, in: RecordFixture.worktree)
      let id = try #require(other.agentID(surfaceID: pane))
      other.noteProcesses([.local(getpid())], surfaceID: pane)
      other.surfaceClosed(pane, isRetained: true)
      other.surfaceRestored(pane)
      #expect(try reason(id) == .agentExit && other.agentID(surfaceID: pane) == nil)
      return
    }
    close(worker.pane)
    await RecordFixture.settle(clock)
    if kind == .ended { process.end() } else { await process.suspend() }
    let events = try allEvents()
    let notices = try store.unreadInbox(for: giver.agentID).map(\.id)
    let lines = queue.messages(for: giver.pane.uuidString).map(\.id)
    #expect(try reason(worker.agentID) == .paneClosed)

    undo()
    #expect(try reason(worker.agentID) == .agentExit && book.agentID(surfaceID: worker.pane) == nil)
    #expect(try allEvents() == events)
    #expect(try store.unreadInbox(for: giver.agentID).map(\.id) == notices)
    #expect(queue.messages(for: giver.pane.uuidString).map(\.id) == lines)
    #expect(try store.dispatch(id: task)?.record.state == .interrupted)
  }

  /// A remote agent is the same case: Prowl has no process to ask.
  @Test func anAgentThatNoProbeSawStaysAsItIs() throws {
    fixture.manager.resolvePane = { [fixture] in fixture.target($0) }
    let pane = try fixture.launch()
    let id = try #require(book.agentID(surfaceID: pane))
    close(pane)
    undo()
    #expect(try reason(id) == .paneClosed && book.agentID(surfaceID: pane) == nil)
  }

  // MARK: - Work

  /// Before the loss settles the task keeps its assignment. Later the giver already knows that it was interrupted.
  @Test(arguments: [false, true])
  func theTasksStayWithTheAgent(isSettled: Bool) async throws {
    let (id, pane) = try fixture.launch(process: getpid())
    let task = try fixture.dispatch("review", to: pane)
    close(pane)
    if isSettled { await RecordFixture.settle(clock) }
    #expect(try store.dispatch(id: task)?.record.state == (isSettled ? .interrupted : .pending))
    undo()
    fixture.report(process: getpid(), in: pane)
    await RecordFixture.settle(clock)

    let assignment = isSettled ? 2 : 1
    let current = try #require(fixture.dispatches.snapshot(dispatchID: task))
    let binding = try #require(current.binding)
    #expect(current.record.state == .pending && binding.agentID == id && binding.task?.assignment == assignment)
    // The evidence of the restored pane counts for the task, so its giver can return it.
    #expect(fixture.manager.canReturnTask(to: binding))
    let lines = queue.messages(for: pane.uuidString).map { $0.recovery?.tasks.map(\.id) }
    #expect(lines == (isSettled ? [[task]] : []))
    #expect(
      try fixture.dispatchEvents(task)
        == [["dispatch.bound", "app"]]
        + (isSettled ? [["dispatch.interrupted", "app.pane-closed"], ["dispatch.resumed", "app.undo-close"]] : []))
    let answer = try fixture.dispatches.answerTask(
      id: task, caller: pane, assignment: assignment, outcome: .succeeded, summary: "reviewed")
    #expect(answer.snapshot.record.state == .completed)
  }

  enum SecondClose: CaseIterable { case beforeTheRoster, beforeTheLine, afterTheLine }

  /// The first undo gave the task a new assignment. A second close before the line of it must not lose that line, and
  /// a second close after it must not repeat it.
  @Test(arguments: SecondClose.allCases)
  func aQuickSecondCloseKeepsTheLineOfTheTask(second: SecondClose) async throws {
    let (_, pane) = try fixture.launch(process: getpid())
    let task = try fixture.dispatch("review", to: pane)
    var lines: [[String]] = []
    queue.attempt = {
      lines.append($0.recovery?.tasks.map { "\($0.id) \($0.assignment)" } ?? [])
      return .delivered
    }
    close(pane)
    await RecordFixture.settle(clock)
    undo()
    #expect(fixture.dispatches.awaitsResumedPointer(task, assignment: 2))
    if second != .beforeTheRoster {
      if second == .beforeTheLine { queue.attempt = { _ in .hold } }
      fixture.report(process: getpid(), in: pane)
      await queue.flush(pane.uuidString)
      #expect(fixture.dispatches.awaitsResumedPointer(task, assignment: 2) == (second == .beforeTheLine))
      queue.attempt = {
        lines.append($0.recovery?.tasks.map { "\($0.id) \($0.assignment)" } ?? [])
        return .delivered
      }
    }
    close(pane)
    undo()
    fixture.report(process: getpid(), in: pane)
    await queue.flush(pane.uuidString)
    await queue.flush(pane.uuidString)
    await RecordFixture.settle(clock)

    #expect(lines == [["\(task) 2"]])
    #expect(!fixture.dispatches.awaitsResumedPointer(task, assignment: 2))
    let current = try #require(fixture.dispatches.snapshot(dispatchID: task))
    #expect(current.record.state == .pending && current.binding?.task?.assignment == 2)
  }

  /// The agent kept its conversation. It gets what came while its pane was closed, and no list of its open work.
  @Test(arguments: [false, true])
  func onlyUnreadItemsGoToTheAgentAgain(hasUnread: Bool) async throws {
    let (id, pane) = try fixture.launch(process: getpid())
    let worker = try fixture.launch(process: getpid(), session: "S2")
    fixture.dispatches.liveAgentID = { [book] in book.agentID(surfaceID: $0) }
    _ = try CoordinationStore.$actor.withValue("pane:" + pane.uuidString) {
      try fixture.dispatch("review", to: worker.pane)
    }
    fixture.endAgent(in: worker.pane)
    await RecordFixture.settle(clock)
    try store.enqueueInbox(.init(id: "old", kind: .message, sender: "peer", wake: true), for: id, body: "old")
    _ = try store.readInbox(id: "old", for: id)
    close(pane)
    if hasUnread {
      try store.enqueueInbox(.init(id: "new", kind: .message, sender: "peer", wake: true), for: id, body: "new")
    }
    #expect(try !store.interruptedTasks(givenBy: id, isResuming: { _ in false }).isEmpty)
    undo()
    #expect(book.awaitingRecovery(in: pane))
    fixture.report(process: getpid(), in: pane)
    #expect(!book.awaitingRecovery(in: pane))

    var lines: [String] = []
    queue.attempt = {
      lines.append($0.text)
      return .delivered
    }
    await queue.flush(pane.uuidString)
    await queue.flush(pane.uuidString)
    #expect(lines == (hasUnread ? [InboxPointer.line(["new"])] : []))
    #expect(try fixture.events(kinds: "agent.redelivery_dropped").isEmpty)
  }

  /// A member belongs to its Mission, which already has the notice about the loss.
  @Test func aMemberStaysGone() throws {
    let (id, pane) = try fixture.launch(process: getpid())
    try AgentRecordTests.makeLead(in: fixture, pane: pane, agentID: id)
    close(pane)
    let events = try allEvents()
    undo()
    #expect(try reason(id) == .paneClosed && book.agentID(surfaceID: pane) == nil)
    #expect(try allEvents() == events)
  }

  // MARK: - Resume

  @Test func anUndoEndsAResumeThatWaitsForTheOldProcess() async throws {
    let (id, pane) = try fixture.launch(process: getpid())
    close(pane)
    let wait = TestClock()
    let handler = fixture.resumeHandler(profile: fixture.profile(), clock: wait)
    let call = Task { await handler.handle(envelope: RecordFixture.resume(id)) }
    await waitUntil { book.isResuming(id) }
    await wait.advance(by: .milliseconds(400))
    undo()
    #expect(book.agentID(surfaceID: pane) == id)
    await waitUntil {
      await wait.advance(by: .milliseconds(200))
      return !book.isResuming(id)
    }
    let response = await call.value
    #expect(try response.error?.details?.decode(as: AgentsResumeErrorDetails.self).reason == "live")
    #expect(fixture.launchedPanes.isEmpty && book.agentID(surfaceID: pane) == id)

    // The roster did not see the agent again yet. That is no proof that it ended.
    let next = await fixture.resumeHandler(profile: fixture.profile()).handle(
      envelope: RecordFixture.resume(id, timeout: 1))
    #expect(try next.error?.details?.decode(as: AgentsResumeErrorDetails.self).reason == "live")
    #expect(fixture.launchedPanes.isEmpty && book.agentID(surfaceID: pane) == id)
  }

  @Test func anUndoDoesNotTakeTheAgentFromItsNewPane() async throws {
    let process = try StoppableProcess()
    defer { process.end() }
    let (id, pane) = try fixture.launch(process: process.pid)
    close(pane)
    process.end()
    let handler = fixture.resumeHandler(profile: fixture.profile()) { fixture.reportExactSession("S1", in: $0) }
    try #require(await handler.handle(envelope: RecordFixture.resume(id)).ok)
    let next = try #require(fixture.launchedPanes.first)
    let events = try allEvents()
    undo()
    #expect(book.agentIDsBySurfaceID == [next: id])
    #expect(try store.agent(id: id)?.lastPane == next.uuidString && allEvents() == events)
  }

  @Test func afterTheTimeForTheUndoTheAgentResumesInANewPane() async throws {
    let process = try StoppableProcess()
    defer { process.end() }
    let (id, pane) = try fixture.launch(process: process.pid)
    close(pane)
    fixture.manager.closeUndoStack.discard { _ in true }
    process.end()
    #expect(!fixture.manager.undoClose())
    book.surfaceRestored(pane)
    #expect(try reason(id) == .paneClosed)
    let handler = fixture.resumeHandler(profile: fixture.profile()) { fixture.reportExactSession("S1", in: $0) }
    #expect(await handler.handle(envelope: RecordFixture.resume(id)).ok)
  }

  // MARK: - Coordinators

  /// The close ended a start that had no session. The row offers a retry, which needs an agent without a session.
  @Test func aStartThatTheCloseEndedKeepsItsWayToTryAgain() throws {
    let (id, pane) = try fixture.launch(process: getpid(), session: nil)
    let request = NewMissionRequest(text: "Fix the bug", profileID: fixture.profileID.uuidString)
    let row = try store.registerCoordinator(request)
    try store.bindCoordinator(row.id, agentID: id)
    close(pane)
    undo()
    fixture.report(process: getpid(), in: pane)
    #expect(try store.coordinator(id: row.id).state == .interrupted && book.agentID(surfaceID: pane) == nil)
    #expect(try store.retryCoordinator(row.id, with: request).state == .starting)
  }

  enum End: CaseIterable { case none, beforeTheClose, whileClosed }

  /// Without an open Mission, the row and the question go away with the pane and come back with it. The person got the
  /// reminder about the question, so the undo gives no second one.
  @Test(arguments: End.allCases)
  func theRowAndTheQuestionComeBack(end: End) throws {
    let process = try StoppableProcess()
    defer { process.end() }
    let (id, pane) = try fixture.launch(process: process.pid, session: nil)
    let row = try store.registerCoordinator(.init(text: "Fix the bug", profileID: fixture.profileID.uuidString))
    try store.bindCoordinator(row.id, agentID: id)
    fixture.report(process: process.pid, in: pane)
    let list = NeedsYouList(store: store, clock: TestClock())
    var reminders: [String] = []
    list.changed = { reminders += $1.map(\.id) }
    list.refresh()
    let question = try store.openQuestion(
      .init(id: "q", kind: .question, sender: "Agent", senderAgentID: id, wake: true), from: id,
      to: CoordinationStore.personID, text: "Blue or red?")
    list.refresh()
    #expect(list.items.map(\.id) == [question.id] && reminders == [question.id])

    if end == .beforeTheClose {
      process.end()
      fixture.endAgent(in: pane)
    }
    close(pane)
    if end == .whileClosed { process.end() }
    list.refresh()
    #expect(try store.listedCoordinators().isEmpty && list.items.isEmpty)
    undo()
    list.refresh()
    #expect(try store.listedCoordinators().map(\.id) == [row.id])
    #expect(list.items.map(\.id) == [question.id] && reminders == [question.id])
    #expect(try store.agent(id: id)?.state == (end == .none ? .live : .gone))
    #expect(try reason(id) == (end == .none ? nil : .agentExit))
  }
}
