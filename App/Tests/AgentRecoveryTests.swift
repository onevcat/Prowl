import Clocks
import ConcurrencyExtras
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct AgentRecoveryTests {
  private func assign(_ app: RecordFixture, from giver: UUID, to holder: UUID, notify: Bool = true) throws -> String {
    let book = app.manager.agentRecords
    app.dispatches.liveAgentID = { [weak book] in book?.agentID(surfaceID: $0) }
    return try CoordinationStore.$actor.withValue("pane:" + giver.uuidString) {
      let id = try app.dispatches.issue(taskBody: "review", notify: notify).record.id
      try app.manager.bindAgentDispatch(dispatchID: id, target: app.target(holder))
      return id
    }
  }

  private func recover(_ fixture: RecordFixture, _ id: String, hookOnly: Bool = false) async throws -> UUID {
    let handler = fixture.resumeHandler(profile: fixture.profile()) { pane in
      if hookOnly {
        fixture.manager.agentRecords.hookReported(sessionID: "S1", surfaceID: pane)
      } else {
        fixture.reportExactSession("S1", in: pane)
      }
    }
    try #require(await handler.handle(envelope: RecordFixture.resume(id)).ok)
    return try #require(fixture.launchedPanes.last)
  }

  @Test func countsDistinguishOpenWorkFromHistory() throws {
    let fixture = try RecordFixture()
    let store = fixture.owner
    func add(_ id: String, _ state: String, _ task: String) throws {
      let binding = #"{"agent_id":"worker","task":\#(task)}"#
      _ = try store.database.run(
        "INSERT INTO dispatches(id, created, binding, state, changed, detail, body) VALUES (?, '', ?, ?, '', '', '')",
        [id, binding, state])
    }
    let open = #"{"giverAgentID":"lead","assignment":2}"#
    let decided = #"{"giverAgentID":"lead","assignment":1,"decision":"cancel"}"#
    try add("running", "pending", open)
    try add("lost", "gone", open)
    try add("interrupted", "interrupted", open)
    try add("other", "interrupted", #"{"giverAgentID":"peer","assignment":1}"#)
    try add("result", "completed", #"{"giverAgentID":"lead","notify":true}"#)
    try add("silent", "completed", open)
    try add("cancelled", "interrupted", decided)
    try add("accepted", "completed", #"{"giverAgentID":"lead","notify":true,"decision":"accept"}"#)
    try add("dropped", "abandoned", open)
    try add("legacy", "interrupted", #"{"assignment":1}"#)
    try add("workflow", "interrupted", "null")
    #expect(try store.interruptedTasks(givenBy: "lead").map(\.id) == ["interrupted"])
    #expect(
      try store.recoveryTaskCounts() == [
        "lead": .init(given: 4, held: 0), "peer": .init(given: 1, held: 0), "worker": .init(given: 0, held: 2),
      ])
  }

  @Test(arguments: ["delivered", "closed", "unconfirmed", "beforeRoster"])
  func oneWakeAndSymmetricEvents(result: String) async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let id = try #require(fixture.manager.agentRecords.agentID(surfaceID: worker))
    fixture.reportExactSession("S1", in: worker)
    let queue = fixture.manager.heldMessages
    let task = try assign(fixture, from: giver, to: worker)
    _ = try fixture.owner.ask(id: "question", from: (giver, "lead"), to: id, taskID: nil, text: "Which?")
    fixture.endAgent(in: worker)
    await RecordFixture.settle(clock)
    let pane = try await recover(fixture, id, hookOnly: result == "beforeRoster")
    let calls = LockIsolated<[String]>([])
    queue.attempt = { message in
      let text = message.text
      calls.withValue { $0.append(text) }
      return result == "unconfirmed" ? .discard(cause: HeldMessageQueue.unconfirmedCause) : .delivered
    }
    if result == "closed" || result == "beforeRoster" {
      fixture.endAgent(in: pane)
    } else {
      await queue.flushAll()
      await queue.flushAll()
      let text = try #require(calls.value.first)
      #expect(calls.value.count == 1)
      #expect(text.components(separatedBy: "prowl task read \(task)").count == 2)
      #expect(text.contains("--assignment 2"))
      #expect(text.components(separatedBy: "prowl inbox read question").count == 2)
      #expect(text.hasPrefix("[Prowl] Run prowl inbox read question. [Prowl] Task \(task)."))
      #expect(text.contains(" [Prowl] Still open:"))
    }
    let delivered = result == "delivered"
    #expect(try fixture.events(kinds: "agent.redelivered").count == (delivered ? 2 : 0))
    #expect(try fixture.events(kinds: "agent.redelivery_dropped").count == (delivered ? 0 : 2))
    #expect(try fixture.owner.inboxEntry(id: "question", for: id)?.0.state == (delivered ? .delivered : .queued))
  }

  @Test(arguments: [false, true])
  func anUnreadMessageSharesTheNewAssignmentAndWaitsForANewTurn(notify: Bool) async throws {
    let fixture = try RecordFixture()
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let target = worker.uuidString
    let queue = fixture.manager.heldMessages
    let book = fixture.manager.agentRecords
    let agent = try #require(book.agentID(surfaceID: worker))
    fixture.reportExactSession("S1", in: worker)
    let task = try assign(fixture, from: giver, to: worker, notify: notify)
    let item = InboxItem(id: "note", kind: .message, sender: "peer", wake: true)
    try fixture.owner.enqueueInbox(item, for: agent, body: "Check this")
    queue.targetChanged(target, state: .working, hookCountsTurns: true)
    book.hookReported(sessionID: "S2", surfaceID: worker)
    let lines = LockIsolated<[String]>([])
    queue.attempt = { message in
      let text = message.text
      lines.withValue { $0.append(text) }
      return .delivered
    }
    await queue.flushAll()
    let first = try #require(lines.value.first)
    #expect(lines.value.count == 1)
    #expect(first.contains("prowl task read " + task))
    #expect(first.contains("--assignment 2"))
    #expect(first.contains("prowl inbox read note"))
    #expect(try fixture.events(kinds: "agent.redelivered").count == 2)

    queue.targetChanged(target, state: .idle, hookCountsTurns: true)
    await queue.flushAll()
    #expect(lines.value == [first])
    queue.targetChanged(target, state: .working, hookCountsTurns: true)
    queue.targetChanged(target, state: .idle, hookCountsTurns: true)
    await queue.flushAll()
    #expect(lines.value == [first, InboxPointer.line(["note"])])
    #expect(try fixture.events(kinds: "agent.redelivered").count == 2)
  }

  @Test(arguments: [false, true], ["flush", "close", "beforeRoster"])
  func aReadSubmissionAndQuestionAreRecheckedAfterADraft(resolve: Bool, action: String) async throws {
    let fixture = try RecordFixture()
    let lead = try fixture.launch()
    fixture.reportExactSession("S1", in: lead)
    let agent = try #require(fixture.manager.agentRecords.agentID(surfaceID: lead))
    let worker = try fixture.launch()
    let task = try assign(fixture, from: lead, to: worker)
    _ = try fixture.dispatches.answerTask(
      id: task, caller: worker, assignment: 1, outcome: .succeeded, summary: "ok")
    _ = try fixture.owner.ask(id: "q1", from: (worker, "peer"), to: agent, taskID: nil, text: "Which?")
    let inbox = try fixture.owner.unreadInbox(for: agent)
    try #require(inbox.count == 2)
    for item in inbox { _ = try fixture.owner.readInbox(id: item.id, for: agent) }
    fixture.endAgent(in: lead)
    let pane = try await recover(fixture, agent, hookOnly: action == "beforeRoster")
    let queue = fixture.manager.heldMessages
    await queue.flushAll()
    if resolve {
      let accept = TaskInput(action: .accept, id: task, assignment: 1, submission: 1)
      _ = try fixture.dispatches.reviewTask(accept, caller: pane)
      _ = try fixture.owner.replyToQuestion(id: "q1", by: agent, sender: "lead", text: "Yes")
    }
    if action != "flush" {
      try #require(fixture.state.closeSurface(id: pane, confirmation: .skip))
      #expect(try fixture.events(kinds: "agent.redelivery_dropped").count == (resolve ? 0 : 1))
      return
    }
    let lines = LockIsolated<[String]>([])
    queue.attempt = { message in
      let text = message.text
      if message.target == pane.uuidString { lines.withValue { $0.append(text) } }
      return .delivered
    }
    await queue.flushAll()
    #expect(try fixture.owner.unreadInbox(for: agent).isEmpty)
    #expect(lines.value.count == (resolve ? 0 : 1))
    guard !resolve else { return }
    let line = try #require(lines.value.first)
    #expect(line.contains("prowl task read \(task)"))
    #expect(line.contains("assignment 1") && line.contains("submission 1"))
    #expect(line.contains("prowl inbox read q1"))
    #expect(!line.contains("Which?"))
  }

  @Test(arguments: [false, true], [false, true])
  func theGiverSeesItsInterruptedTask(unread: Bool, samePane: Bool) async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let other = try fixture.launch()
    let book = fixture.manager.agentRecords
    let agent = try #require(book.agentID(surfaceID: giver))
    let holder = try #require(book.agentID(surfaceID: worker))
    fixture.reportExactSession("S1", in: giver)
    fixture.reportExactSession("W1", in: worker)
    let task = try assign(fixture, from: giver, to: worker, notify: unread)
    let peer = try fixture.launch()
    fixture.reportExactSession("P1", in: peer)
    let unrelated = try assign(fixture, from: other, to: peer, notify: false)
    fixture.endAgent(in: peer)
    if unread {
      let completed = try assign(fixture, from: giver, to: other)
      _ = try fixture.dispatches.answerTask(
        id: completed, caller: other, assignment: 1, outcome: .succeeded, summary: "ready")
      // Finish collecting the original notice while delivery is held. Otherwise that flush
      // can still own the pane when the test tries to deliver the recovery input.
      await fixture.manager.heldMessages.flush(giver.uuidString)
      try #require(fixture.manager.heldMessages.holds(target: giver.uuidString))
    }
    fixture.endAgent(in: worker)
    await RecordFixture.settle(clock)
    try #require(fixture.dispatches.snapshot(dispatchID: task)?.record.state == .interrupted)
    try #require(fixture.dispatches.snapshot(dispatchID: unrelated)?.record.state == .interrupted)
    let pane: UUID
    if samePane {
      book.hookReported(sessionID: "S2", surfaceID: giver)
      pane = giver
    } else {
      fixture.endAgent(in: giver)
      pane = try await recover(fixture, agent)
    }
    let queue = fixture.manager.heldMessages
    var lines: [String] = []
    queue.attempt = { message in
      if message.target == pane.uuidString { lines.append(message.text) }
      return .delivered
    }
    await queue.flushAll()
    await queue.flushAll()
    try #require(lines.count == 1)
    let text = lines[0]
    #expect(text.contains("Interrupted task \(task)"))
    #expect(text.contains("prowl task read \(task)"))
    #expect(text.contains(holder))
    #expect(text.contains("prowl agents --gone"))
    #expect(!text.contains(unrelated))
    #expect(text.contains("prowl inbox read") == unread)
    #expect(try fixture.events(kinds: "agent.redelivered").count == 1)
  }

  @Test(arguments: ["cancel", "move", "resume", "close", "beforeRoster"])
  func recheckInterruptedWorkWhileTheGiverWaits(action: String) async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let book = fixture.manager.agentRecords
    let agent = try #require(book.agentID(surfaceID: giver))
    let holder = try #require(book.agentID(surfaceID: worker))
    fixture.reportExactSession("S1", in: giver)
    fixture.reportExactSession("S1", in: worker)
    let task = try assign(fixture, from: giver, to: worker, notify: false)
    fixture.endAgent(in: worker)
    await RecordFixture.settle(clock)
    try #require(fixture.dispatches.snapshot(dispatchID: task)?.record.state == .interrupted)
    fixture.endAgent(in: giver)
    let pane = try await recover(fixture, agent, hookOnly: action == "beforeRoster")
    let queue = fixture.manager.heldMessages
    await queue.flushAll()
    switch action {
    case "cancel":
      _ = try fixture.dispatches.reviewTask(.init(action: .cancel, id: task, assignment: 1), caller: pane)
    case "move":
      let replacement = try fixture.launch()
      fixture.reportExactSession("W2", in: replacement)
      let move = TaskInput(action: .move, id: task, assignment: 1, destination: replacement.uuidString)
      _ = try fixture.dispatches.reviewTask(
        move, caller: pane,
        moveTarget: { _ in try fixture.manager.currentTaskBinding(fixture.target(replacement)) },
        checkReturn: { _ in })
      fixture.endAgent(in: replacement)
      await RecordFixture.settle(clock)
      try #require(fixture.dispatches.snapshot(dispatchID: task)?.record.state == .interrupted)
    case "resume":
      _ = try await recover(fixture, holder)
    default:
      try #require(fixture.state.closeSurface(id: pane, confirmation: .skip))
      #expect(try fixture.events(kinds: "agent.redelivery_dropped").count == 1)
      return
    }
    queue.attempt = { message in
      #expect(message.target != pane.uuidString)
      return .delivered
    }
    await queue.flushAll()
    #expect(!queue.holds(target: pane.uuidString))
  }

  @Test func onlyANewExactSessionChangesTheAssignment() async throws {
    let fixture = try RecordFixture()
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let id = try #require(fixture.manager.agentRecords.agentID(surfaceID: worker))
    let task = try assign(fixture, from: giver, to: worker)
    let book = fixture.manager.agentRecords
    fixture.reportExactSession("S1", in: worker)
    book.hookReported(sessionID: "S1", surfaceID: worker)
    #expect(fixture.dispatches.snapshot(dispatchID: task)?.binding?.task?.assignment == 1)
    book.hookReported(sessionID: "S2", surfaceID: worker)
    fixture.reportExactSession("S1", in: worker)
    book.hookReported(sessionID: "S2", surfaceID: worker)
    #expect(try fixture.owner.agent(id: id)?.sessionID == "S2")
    #expect(try fixture.owner.dispatch(id: task)?.binding?.task?.assignment == 2)
    #expect(fixture.dispatches.snapshot(dispatchID: task)?.binding?.task?.assignment == 2)
    let queue = fixture.manager.heldMessages
    let lines = LockIsolated<[String]>([])
    queue.attempt = { message in
      let text = message.text
      lines.withValue { $0.append(text) }
      return .delivered
    }
    await queue.flushAll()
    #expect(lines.value.count == 1)
    #expect(lines.value.first?.contains("--assignment 2") == true)
  }

  @Test func aFailedRenewalRollsBackTheSessionAndEveryVersion() async throws {
    let fixture = try RecordFixture()
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let book = fixture.manager.agentRecords
    let id = try #require(book.agentID(surfaceID: worker))
    fixture.reportExactSession("S1", in: worker)
    let task = try assign(fixture, from: giver, to: worker, notify: false)
    try fixture.execute(
      """
      CREATE TRIGGER refuse BEFORE INSERT ON events WHEN NEW.kind = 'dispatch.renewed'
      BEGIN SELECT RAISE(ABORT, 'failed'); END
      """)
    book.hookReported(sessionID: "S2", surfaceID: worker)
    #expect(try fixture.owner.agent(id: id)?.sessionID == "S1")
    #expect(try fixture.owner.dispatch(id: task)?.binding?.task?.assignment == 1)
    #expect(fixture.dispatches.snapshot(dispatchID: task)?.binding?.task?.assignment == 1)
    #expect(!fixture.manager.heldMessages.holds(target: worker.uuidString))
    try fixture.execute("DROP TRIGGER refuse")
    book.hookReported(sessionID: "S2", surfaceID: worker)
    #expect(try fixture.owner.agent(id: id)?.sessionID == "S2")
    #expect(try fixture.owner.dispatch(id: task)?.binding?.task?.assignment == 2)
    #expect(throws: AgentDispatchStoreError.self) {
      try fixture.dispatches.answerTask(id: task, caller: worker, assignment: 1, outcome: .succeeded, summary: "old")
    }
    #expect(fixture.dispatches.awaitsResumedPointer(task, assignment: 2))
    fixture.manager.heldMessages.attempt = { _ in .delivered }
    await fixture.manager.heldMessages.flushAll()
    #expect(!fixture.dispatches.awaitsResumedPointer(task, assignment: 2))
  }

  @Test(arguments: [false, true])
  func onlyANewTurnCanAdvanceARecoveredQuestion(alreadyNudged: Bool) async throws {
    let fixture = try RecordFixture()
    let sender = try fixture.launch()
    let worker = try fixture.launch()
    let agent = try #require(fixture.manager.agentRecords.agentID(surfaceID: worker))
    fixture.reportExactSession("S1", in: worker)
    _ = try fixture.owner.ask(id: "q", from: (sender, "lead"), to: agent, taskID: nil, text: "When?")
    _ = try fixture.owner.readInbox(id: "q", for: agent)
    if alreadyNudged {
      try fixture.owner.turnEnded(for: agent)
      let notice = try #require(try fixture.owner.unreadInbox(for: agent).first)
      _ = try fixture.owner.readInbox(id: notice.id, for: agent)
    }
    fixture.endAgent(in: worker)
    let pane = try await recover(fixture, agent)
    let queue = fixture.manager.heldMessages
    let target = pane.uuidString
    func hook(_ id: String, at date: Date) {
      queue.hookEndedTurn(target, turn: .init(session: "S1", id: id, hookStartedAt: date), end: .finished)
    }
    let old = Date.distantPast
    hook("pending", at: old)
    queue.attempt = { _ in .delivered }
    await queue.flushAll()
    hook("late", at: old)
    queue.targetChanged(target, state: .idle, hookCountsTurns: true)
    #expect(try fixture.owner.question(id: "q").state == .open)
    #expect(try fixture.events(kinds: "question.reminded").count == (alreadyNudged ? 1 : 0))
    hook("new", at: .distantFuture)
    hook("new", at: .distantFuture)
    #expect(try fixture.events(kinds: "question.reminded").count == 1)
    #expect(try fixture.owner.question(id: "q").state == (alreadyNudged ? .noAnswer : .open))
  }

  @Test func anExcuseDuringADraftKeepsTheSubmissionOutOfTheDigest() async throws {
    let fixture = try RecordFixture()
    let giver = try fixture.launch()
    let holder = try fixture.launch()
    let peer = try fixture.launch()
    fixture.reportExactSession("S1", in: giver)
    let book = fixture.manager.agentRecords
    let agent = try #require(book.agentID(surfaceID: giver))
    let recipient = try #require(book.agentID(surfaceID: peer))
    let task = try assign(fixture, from: giver, to: holder)
    _ = try fixture.dispatches.answerTask(
      id: task, caller: holder, assignment: 1, outcome: .succeeded, summary: "ok")
    let item = try #require(try fixture.owner.unreadInbox(for: agent).first)
    _ = try fixture.owner.readInbox(id: item.id, for: agent)
    book.hookReported(sessionID: "S2", surfaceID: giver)
    let queue = fixture.manager.heldMessages
    await queue.flushAll()
    _ = try fixture.owner.ask(id: "q", from: (giver, "lead"), to: recipient, taskID: task, text: "Why?")
    queue.attempt = { message in
      #expect(message.target != giver.uuidString)
      return .delivered
    }
    await queue.flushAll()
    #expect(!queue.holds(target: giver.uuidString))
  }

  @Test func aCancellationWhileTheDraftIsOpenRemovesTheTaskButKeepsTheQuestion() async throws {
    let fixture = try RecordFixture()
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let book = fixture.manager.agentRecords
    let agent = try #require(book.agentID(surfaceID: worker))
    fixture.reportExactSession("S1", in: worker)
    let task = try assign(fixture, from: giver, to: worker)
    _ = try fixture.owner.ask(id: "q", from: (giver, "lead"), to: agent, taskID: nil, text: "Which?")
    let queue = fixture.manager.heldMessages
    book.hookReported(sessionID: "S2", surfaceID: worker)
    await queue.flushAll()
    _ = try fixture.dispatches.reviewTask(.init(action: .cancel, id: task, assignment: 2), caller: giver)
    var lines: [String] = []
    queue.attempt = { message in
      if message.target == worker.uuidString { lines.append(message.text) }
      return .delivered
    }
    await queue.flushAll()
    #expect(lines.count == 1)
    let line = try #require(lines.first)
    #expect(!line.contains(task))
    #expect(line.contains("prowl inbox read q"))
  }

  @Test func aNewReturnWhileWaitingForTheRosterAlreadyHasItsOwnPointer() async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let agent = try #require(fixture.manager.agentRecords.agentID(surfaceID: worker))
    fixture.reportExactSession("S1", in: worker)
    let task = try assign(fixture, from: giver, to: worker)
    fixture.endAgent(in: worker)
    await RecordFixture.settle(clock)
    let pane = try await recover(fixture, agent, hookOnly: true)
    _ = try fixture.dispatches.answerTask(id: task, caller: pane, assignment: 2, outcome: .succeeded, summary: "ok")
    let request = TaskInput(action: .return, id: task, assignment: 2, submission: 1, reason: "more")
    _ = try fixture.dispatches.reviewTask(request, caller: giver, checkReturn: { _ in })
    let queue = fixture.manager.heldMessages
    let pointer = AgentDispatchPrompt.pointer(id: task, assignment: 3)
    try queue.enqueue(
      .init(id: task, sender: "lead", target: pane.uuidString, text: pointer, isTask: true, assignment: 3))
    fixture.reportExactSession("S1", in: pane)
    var lines: [String] = []
    queue.attempt = { message in
      if message.target == pane.uuidString { lines.append(message.text) }
      return .delivered
    }
    await queue.flushAll()
    #expect(lines == [pointer])
  }

  @Test(arguments: ["delivered", "returned", "overflow"])
  func onlyTheQueuedAssignmentExplainsAWaitTimeout(outcome: String) async throws {
    let fixture = try RecordFixture()
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    fixture.reportExactSession("S1", in: worker)
    let task = try assign(fixture, from: giver, to: worker, notify: false)
    let queue = fixture.manager.heldMessages
    queue.attempt = { _ in .hold }
    queue.hasUnconfirmedInput = { _ in true }
    if outcome == "overflow" {
      for index in 0..<HeldMessageQueue.capacityPerTarget {
        try queue.enqueue(.init(id: "m\(index)", sender: "peer", target: worker.uuidString, text: "first"))
      }
    }
    fixture.manager.agentRecords.hookReported(sessionID: "S2", surfaceID: worker)
    let delivered = try fixture.dispatches.issue(taskBody: "other").record.id
    try fixture.dispatches.bind(
      dispatchID: delivered, binding: try #require(fixture.dispatches.snapshot(dispatchID: task)?.binding))
    let waiter = AgentWaitCommandHandler(
      observeDispatch: { id in
        do { return .success(try fixture.dispatches.observe(dispatchID: id)) } catch { return .failure(.notFound) }
      },
      revalidateDispatch: { fixture.dispatches.revalidate($0) },
      queueReason: { queue.reason(forDispatch: $0, target: $1) }, clock: ImmediateClock())
    func reason(_ id: String) async throws -> DeliveryQueueReason? {
      let reply = await waiter.handle(
        envelope: .init(output: .json, command: .agentsWait(.init(mode: .dispatch, dispatchID: id, timeoutSeconds: 1))))
      let error = try #require(reply.error)
      #expect(error.code == CLIErrorCode.waitTimeout)
      let details = try #require(error.details).decode(as: AgentWaitErrorDetails.self)
      guard case .dispatch(let value) = details else {
        Issue.record("Missing dispatch wait details")
        return nil
      }
      return value.queueReason
    }
    #expect(try await fixture.readTask(task, from: giver).queueReason == .unconfirmedInput)
    #expect(try await reason(delivered) == nil)
    #expect(try await reason(task) == .unconfirmedInput)
    if outcome == "returned" {
      _ = try fixture.dispatches.answerTask(id: task, caller: worker, assignment: 2, outcome: .succeeded, summary: "ok")
      let request = TaskInput(action: .return, id: task, assignment: 2, submission: 1, reason: "more")
      _ = try fixture.dispatches.reviewTask(request, caller: giver, checkReturn: { _ in })
    } else {
      queue.hasUnconfirmedInput = { _ in false }
      #expect(try await reason(task) == nil)
      queue.attempt = { _ in .delivered }
      await queue.flushAll()
      queue.hasUnconfirmedInput = { _ in true }
      #expect(try await fixture.readTask(task, from: giver).status == .delivered)
    }
    #expect(try await reason(task) == nil)
  }
}
