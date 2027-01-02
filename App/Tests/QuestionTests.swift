import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct QuestionTests {
  private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  private let asker = UUID()

  private func open() throws -> CoordinationStore {
    let store = try CoordinationStore(baseDirectory: root)
    store.locateInbox(agentID: "a", at: asker)
    store.locateInbox(agentID: "b", at: UUID())
    _ = try store.ask(id: "q", from: (asker, "Alice"), to: "b", taskID: nil, text: "Which?")
    return store
  }

  @Test func versionSixPreservesAnOpenQuestionAndItsDelivery() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    do {
      let store = try open()
      try store.markInboxDelivered(id: "q", for: "b")
      try store.database.run("ALTER TABLE questions RENAME TO newer")
      try store.database.run(
        """
        CREATE TABLE questions(id TEXT PRIMARY KEY, asker TEXT NOT NULL, receiver TEXT NOT NULL,
          task_id TEXT NOT NULL, state TEXT NOT NULL, reply_id TEXT NOT NULL)
        """)
      try store.database.run("INSERT INTO questions SELECT id, asker, receiver, task_id, state, reply_id FROM newer")
      try store.database.run("DROP TABLE newer")
      try store.database.run("CREATE INDEX open_questions ON questions(task_id) WHERE state = 'open'")
      try store.database.run("DROP TABLE nudges")
      try store.dropMissionTables()
      try store.database.run("PRAGMA user_version = 6")
    }
    let store = try CoordinationStore(baseDirectory: root)
    #expect(try store.database.run("PRAGMA user_version") == [["12"]])
    #expect(try store.question(id: "q").state == .open)
    #expect(try store.unreadInbox(for: "b").first?.state == .delivered)
    #expect(try store.replyToQuestion(id: "q", by: "b", sender: "Bob", text: "Blue").state == .answered)
  }

  @Test(arguments: [false, true]) func versionSevenKeepsTheReminder(isDelivered: Bool) throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let reminder: InboxItem
    do {
      let store = try open()
      try store.turnEnded(for: "b")
      reminder = try #require(try store.unreadInbox(for: "b").first)
      if isDelivered { try store.markInboxDelivered(id: reminder.id, for: "b") }
      try store.database.run("ALTER TABLE questions ADD COLUMN gate_id TEXT NOT NULL DEFAULT ''")
      try store.database.run("ALTER TABLE questions ADD COLUMN reminded INTEGER NOT NULL DEFAULT 0")
      try store.database.run("UPDATE questions SET gate_id = ?", [reminder.id])
      try store.database.run("DROP TABLE nudges")
      try store.dropMissionTables()
      try store.database.run("PRAGMA user_version = 7")
    }
    let store = try CoordinationStore(baseDirectory: root)
    #expect(try store.unreadInbox(for: "b").map(\.id) == [reminder.id])
    try store.turnEnded(for: "b")
    #expect(try store.question(id: "q").state == (isDelivered ? .noAnswer : .open))
  }

  @Test func waitForBothDeliveriesAndTwoDistinctTurns() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try open()
    let target = try #require(store.inboxPane(for: "b")).uuidString
    let queue = HeldMessageQueue(store: store, collect: {})
    var lines: [String] = []
    queue.attempt = {
      lines.append($0.text)
      return .delivered
    }
    store.offerQuestion = { [weak queue] in queue?.offerNotice($0) }
    func turn(clear: Bool = true) {
      queue.targetChanged(target, state: .working)
      queue.targetChanged(target, state: .done) { clear ? .finished : .interrupted }
      queue.targetChanged(target, state: .idle)
    }
    let item = try #require(try store.unreadInbox(for: "b").first)
    #expect(item.kind == .question)
    queue.offerNotice(.init(recipient: "b", item: item, body: "Which?"))
    await queue.flushAll()
    queue.targetChanged(target, state: .working)
    queue.targetChanged(target, state: .blocked)
    queue.targetChanged(target, state: .idle)
    turn(clear: false)
    #expect(try store.unreadInbox(for: "b").first?.id == "q")
    turn()
    let reminder = try #require(try store.unreadInbox(for: "b").first)
    #expect(reminder.kind == .reminder && reminder.question?.id == "q")
    turn()
    #expect(try store.question(id: "q").state == .open)
    await queue.flushAll()
    #expect(lines == [InboxPointer.line(["q"]), InboxPointer.line([reminder.id])])
    queue.targetChanged(target, state: .done)
    #expect(try store.unreadInbox(for: "a").isEmpty)
    turn()
    turn()
    let outcomes = try store.unreadInbox(for: "a")
    #expect(outcomes.count == 1 && outcomes.first?.kind == .noAnswer)
    #expect(try store.unreadInbox(for: "b").isEmpty)
    #expect(try store.readInbox(id: reminder.id, for: "b")?.item.question?.state == .noAnswer)
    for _ in 0..<2 {
      let late = try store.replyToQuestion(id: "q", by: "b", sender: "Bob", text: "Blue")
      #expect(late.state == .noAnswer && late.sentAsMessage == true)
    }
    let mail = try store.unreadInbox(for: "a")
    #expect(mail.map(\.kind) == [.noAnswer, .message])
    #expect(mail.last?.question?.id == "q")
  }

  /// The signals of a runtime with a hook. Items reach the agent at once.
  @MainActor
  private struct HookedPane {
    let queue: HeldMessageQueue
    let target: String

    init(_ store: CoordinationStore) throws {
      target = try #require(store.inboxPane(for: "b")).uuidString
      queue = HeldMessageQueue(store: store, collect: {})
      queue.attempt = { _ in .delivered }
      store.offerQuestion = { [weak queue] in queue?.offerNotice($0) }
    }

    func display(_ state: AgentDisplayState) {
      queue.targetChanged(target, state: state, hookCountsTurns: true)
    }

    func hook(_ id: String, _ end: AgentTurnEnd = .finished, startedAt: Date = .now) {
      queue.hookEndedTurn(target, turn: .init(session: "s", id: id, hookStartedAt: startedAt), end: end)
    }
  }

  /// Claude Code shows `working` until its background shell ends, long after its own turn.
  @Test func aBackgroundShellDoesNotDelayTheReminder() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try open()
    _ = try store.readInbox(id: "q", for: "b")
    let pane = try HookedPane(store)

    pane.display(.working)
    pane.hook("1", .failed)
    #expect(try store.unreadInbox(for: "b").isEmpty)
    pane.hook("2")
    let reminder = try #require(try store.unreadInbox(for: "b").first)
    #expect(reminder.kind == .reminder)
    await pane.queue.flushAll()
    // The same turn again, and the end of the shell.
    pane.hook("2")
    pane.display(.done)
    #expect(try store.question(id: "q").state == .open)
    _ = try store.readInbox(id: reminder.id, for: "b")
    pane.display(.working)
    pane.hook("3")
    #expect(try store.unreadInbox(for: "a").map(\.kind) == [.noAnswer])
  }

  /// The agent can read its reminder before the line comes. Then a person stops the job, and no
  /// turn runs for the reminder.
  @Test func theEndOfAJobAndAnOldHookDoNotCloseAQuestion() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try open()
    let pane = try HookedPane(store)
    pane.display(.working)
    pane.hook("1")
    pane.display(.done)
    pane.display(.working)
    _ = try store.readInbox(id: "q", for: "b")
    pane.hook("2")
    let reminder = try #require(try store.unreadInbox(for: "b").first)
    _ = try store.readInbox(id: reminder.id, for: "b")
    pane.display(.done)
    pane.hook("1")
    #expect(try store.question(id: "q").state == .open)
    pane.hook("3")
    #expect(try store.question(id: "q").state == .noAnswer)
  }

  /// The runtime keeps a line that arrives during a turn, and only the next turn sees it. The hook
  /// of an earlier turn can also arrive after the line.
  @Test(arguments: [false, true]) func theTurnBeforeALineDoesNotCount(isLate: Bool) async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try open()
    _ = try store.withdrawQuestion(id: "q", by: "a")
    let pane = try HookedPane(store)
    pane.display(.working)
    let ended = Date.now
    if !isLate { pane.hook("A") }
    _ = try store.ask(id: "next", from: (asker, "Alice"), to: "b", taskID: nil, text: "Where?")
    await pane.queue.flushAll()
    if isLate { pane.hook("A", startedAt: ended) }
    pane.hook("B")
    #expect(try store.unreadInbox(for: "b").map(\.kind) == [.question])
    pane.hook("C")
    #expect(try store.unreadInbox(for: "b").map(\.kind) == [.reminder])
  }

  /// The display settled, and a line arrived before the hook of the last turn.
  @Test func aLateHookDoesNotCountForALineAtRest() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try open()
    let pane = try HookedPane(store)
    pane.display(.working)
    let ended = Date.now
    pane.display(.done)
    pane.queue.offerNotice(.init(recipient: "b", item: try #require(try store.unreadInbox(for: "b").first), body: ""))
    await pane.queue.flushAll()
    // Also when the agent already read the line in its next turn.
    pane.display(.working)
    _ = try store.readInbox(id: "q", for: "b")
    pane.hook("A", startedAt: ended)
    #expect(try store.unreadInbox(for: "b").isEmpty)
    pane.hook("B")
    #expect(try store.unreadInbox(for: "b").map(\.kind) == [.reminder])
  }

  /// A new question must not delay an old one.
  @Test func aLineDuringATurnHoldsOnlyItsOwnQuestion() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try open()
    _ = try store.readInbox(id: "q", for: "b")
    let pane = try HookedPane(store)
    pane.display(.working)
    _ = try store.ask(id: "next", from: (asker, "Alice"), to: "b", taskID: nil, text: "Where?")
    await pane.queue.flushAll()
    pane.hook("1")
    #expect(Set(try store.unreadInbox(for: "b").map(\.kind)) == [.question, .reminder])
    #expect(try store.unreadInbox(for: "b").first { $0.kind == .reminder }?.question?.id == "q")
  }

  @Test func missingBodyDoesNotRollBackAnotherQuestionsOutcome() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try open()
    _ = try store.ask(id: "other", from: (asker, "Alice"), to: "b", taskID: nil, text: "Where?")
    _ = try store.readInbox(id: "other", for: "b")
    try store.turnEnded(for: "b")
    let reminder = try #require(
      try store.unreadInbox(for: "b").first { $0.kind == .reminder && $0.question?.id == "other" })
    try store.markInboxDelivered(id: reminder.id, for: "b")

    // The first question is due for a reminder, the second for a final outcome.
    try store.markInboxDelivered(id: "q", for: "b")
    try store.clearNudge("q")
    let (_, name) = try #require(try store.inboxEntry(id: "q", for: "b"))
    let body = root.appending(path: "state/coordination-bodies").appending(path: name)
    let saved = body.appendingPathExtension("saved")
    try FileManager.default.moveItem(at: body, to: saved)
    var notices: [TaskNotice] = []
    store.offerQuestion = { notices.append($0) }
    #expect(throws: (any Error).self) { try store.turnEnded(for: "b") }
    #expect(try store.question(id: "q").state == .open)
    #expect(try store.unreadInbox(for: "b").map(\.id) == ["q"])
    #expect(try store.question(id: "other").state == .noAnswer)
    #expect(try store.unreadInbox(for: "a").map(\.kind) == [.noAnswer])
    #expect(notices.map { $0.item.kind } == [.noAnswer])

    try FileManager.default.moveItem(at: saved, to: body)
    try store.turnEnded(for: "b")
    #expect(notices.map { $0.item.kind } == [.noAnswer, .reminder])
    #expect(
      try store.database.run("SELECT kind FROM events WHERE record_id = 'q' AND kind = 'question.reminded'").count == 2)
  }

  @Test func earlyReadCountsAndAFailedOutcomeRollsBack() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    do {
      let store = try open()
      #expect(throws: QuestionFailure.noGiver) { try store.forwardQuestion(id: "q", by: "b", sender: "Bob") }
      _ = try store.readInbox(id: "q", for: "b")
      try store.turnEnded(for: "b")
      let reminder = try #require(try store.unreadInbox(for: "b").first)
      #expect(try store.readInbox(id: reminder.id, for: "b")?.body == "Which?")
      try store.markInboxDelivered(id: reminder.id, for: "b")
      try store.database.run("CREATE TRIGGER refuse BEFORE INSERT ON inbox_items BEGIN SELECT RAISE(ABORT, 'no'); END")
      store.offerQuestion = { _ in Issue.record("Published failed outcome") }
      #expect(throws: SQLiteFailure.self) { try store.turnEnded(for: "b") }
      #expect(try store.question(id: "q").state == .open)
      try store.database.run("DROP TRIGGER refuse")
    }
    let reopened = try CoordinationStore(baseDirectory: root)
    try reopened.turnEnded(for: "b")
    #expect(try reopened.question(id: "q").state == .noAnswer)
    #expect(try reopened.unreadInbox(for: "a").count == 1)
  }

  @Test func onlyReceiverCanAnswerAndRetryDoesNotWakeTwice() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try open()
    var notices: [TaskNotice] = []
    store.offerQuestion = { notices.append($0) }
    #expect(throws: QuestionFailure.notFound) {
      try store.replyToQuestion(id: "q", by: "a", sender: "Alice", text: "No")
    }
    #expect(throws: QuestionFailure.notFound) { try store.withdrawQuestion(id: "q", by: "b") }
    #expect(try store.readInbox(id: "q", for: "b")?.item.question?.state == .open)
    for _ in 0..<2 {
      let result = try store.replyToQuestion(id: "q", by: "b", sender: "Bob", text: "This one")
      #expect(result == QuestionReceipt(id: "q", state: .answered))
    }
    #expect(throws: QuestionFailure.conflict) {
      try store.replyToQuestion(id: "q", by: "b", sender: "Bob", text: "Changed")
    }
    #expect(throws: QuestionFailure.conflict) { try store.withdrawQuestion(id: "q", by: "a") }
    #expect(notices.count == 1)
    let answer = try #require(notices.first)
    #expect(answer.recipient == "a" && answer.item.kind == .reply && answer.item.wake)
    #expect(try store.readInbox(id: answer.item.id, for: "a")?.body == "This one")
    #expect(try store.readInbox(id: "q", for: "b")?.item.question?.state == .answered)
  }

  @Test func withdrawalRetiresThePointerButALateReplyNamesTheQuestion() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try open()
    for _ in 0..<2 {
      #expect(try store.withdrawQuestion(id: "q", by: "a").state == .withdrawn)
    }
    #expect(try store.unreadInbox(for: "b", forDelivery: true).isEmpty)
    #expect(try store.unreadInbox(for: "b").isEmpty)
    #expect(try store.unreadInbox(for: "a").isEmpty)
    let stale = try #require(try store.readInbox(id: "q", for: "b"))
    #expect(stale.item.question?.state == .withdrawn && stale.body == "Which?")
    for _ in 0..<2 {
      #expect(try store.replyToQuestion(id: "q", by: "b", sender: "Bob", text: "Blue").state == .withdrawn)
    }
    let inbox = try store.unreadInbox(for: "a")
    #expect(inbox.count == 1 && inbox.first?.kind == .message && inbox.first?.question?.id == "q")
    #expect(
      try store.database.run("SELECT kind FROM events WHERE kind LIKE 'question.%' ORDER BY sequence")
        == [["question.asked"], ["question.withdrawn"], ["question.late"]])
  }

  @Test func failedReplyRollsBackTheObligationAndDoesNotPublish() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try open()
    store.offerQuestion = { _ in Issue.record("Uncommitted pointer") }
    try store.database.run(
      "CREATE TRIGGER refuse BEFORE INSERT ON inbox_items BEGIN SELECT RAISE(ABORT, 'no'); END")
    #expect(throws: SQLiteFailure.self) {
      try store.replyToQuestion(id: "q", by: "b", sender: "Bob", text: "Blue")
    }
    #expect(try store.question(id: "q").state == .open)
    #expect(try store.unreadInbox(for: "a").isEmpty)
    #expect(try store.database.run("SELECT kind FROM events WHERE kind = 'question.answered'").isEmpty)
  }
}

/// Each prefix stops at a transaction boundary. A question event and its inbox enqueue
/// share a transaction, as do cancellation and withdrawal.
@MainActor
final class QuestionTrace {
  private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  private let lead = UUID()
  private let peer = UUID()
  private var worker: AgentDispatchBinding
  private var ids: [String: String] = [:]
  private var notices: [String: TaskNotice] = [:]
  private var expected: [[String]] = []

  init(worker: AgentDispatchBinding) {
    self.worker = worker
    self.worker.agentID = "worker"
  }

  func play(steps: [[String]], events: [[String]]) async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try await drive(steps: steps, events: events)
    let storage = try CoordinationStore(baseDirectory: root)
    if let job = ids["job"], events.last?.first != "cancelled" {
      expected.append(["dispatch.interrupted", job])
    }
    try check(storage)
    #expect(storage.inboxOwner(at: lead) == nil)
    for notice in notices.values {
      let result = try #require(try storage.readInbox(id: notice.item.id, for: notice.recipient))
      #expect(result.body == notice.body)
      let id = try #require(notice.item.question?.id)
      let state: QuestionReceipt.State
      if expected.contains(["question.answered", id]) {
        state = .answered
      } else if expected.contains(["question.withdrawn", id]) {
        state = .withdrawn
      } else if expected.contains(["question.no_answer", id]) {
        state = .noAnswer
      } else {
        state = .open
      }
      #expect(result.item.question?.state == state)
    }
  }

  private func check(_ storage: CoordinationStore) throws {
    let log = try storage.database.run("SELECT kind, record_id FROM events ORDER BY sequence")
    #expect(log == expected)
  }

  private func send(_ step: [String], kind: String, storage: CoordinationStore) throws -> String {
    if step[0] == "ask" {
      try #require(kind == "question.asked")
      let task = step.count >= 4 ? ids[step[3]] : nil
      try #require(step.count < 4 || task != nil)
      let sender = step.count == 6 ? (worker.surfaceID, step[4]) : (lead, "lead")
      let receiver = step.count == 6 ? step[5] : "worker"
      let receipt = try storage.ask(id: step[1], from: sender, to: receiver, taskID: task, text: step[2])
      #expect(receipt.state == .open)
      return receiver
    }
    let key = try #require(ids[step[2]])
    let original = try storage.question(id: key)
    switch step[0] {
    case "forward":
      try #require(kind == "question.forwarded")
      let receipt = try storage.forwardQuestion(id: key, by: original.receiver, sender: "Peer")
      #expect(receipt.parentID == key)
      try storage.turnEnded(for: original.receiver)
      return "lead"
    case "reply":
      let receipt = try storage.replyToQuestion(
        id: key, by: original.receiver, sender: original.receiver, text: step[3])
      #expect(kind == (receipt.sentAsMessage == true ? "question.late" : "question.answered"))
      #expect(receipt.id == key)
      return original.asker
    default:
      let expires = step[0] == "expire"
      try #require(kind == (expires ? "question.no_answer" : "question.reminded"))
      try storage.turnEnded(for: original.receiver)
      return expires ? original.asker : original.receiver
    }
  }

  private func drive(steps: [[String]], events: [[String]]) async throws {
    let storage = try CoordinationStore(baseDirectory: root)
    let store = AgentDispatchStore(coordination: storage)
    storage.locateInbox(agentID: "lead", at: lead)
    storage.locateInbox(agentID: "peer", at: peer)
    storage.locateInbox(agentID: "worker", at: worker.surfaceID)
    store.liveAgentID = { [weak storage] in storage?.inboxOwner(at: $0) }
    var offered: [TaskNotice] = []
    storage.offerQuestion = { offered.append($0) }
    var position = 0
    for step in steps {
      if position == events.count { break }
      if step == ["permission"] { continue }
      let alias = step[1]
      let event = events[position]
      try #require(event[1] == alias)
      let kind = event[0]
      switch step[0] {
      case "ask", "forward", "remind", "expire", "reply":
        let recipient = try send(step, kind: kind, storage: storage)
        try #require(offered.count == 1)
        let notice = offered.removeFirst()
        #expect(notice.recipient == recipient && notice.item.wake)
        let id = try #require(notice.item.question?.id)
        ids[alias] = notice.item.id
        notices[alias] = notice
        expected.append([kind, id])
        expected.append(["inbox.queued", notice.item.id])
      case "deliver", "read":
        let notice = try #require(notices[alias])
        let id = notice.item.id
        if step[0] == "deliver" {
          try #require(kind == "inbox.delivered")
          let queue = HeldMessageQueue(store: storage, collect: {})
          var lines: [String] = []
          queue.attempt = {
            lines.append($0.text)
            return .delivered
          }
          queue.offerNotice(notice)
          await queue.flushAll()
          #expect(lines == [InboxPointer.line([id])])
        } else {
          try #require(kind == "inbox.read")
          let result = try #require(try storage.readInbox(id: id, for: notice.recipient))
          #expect(result.body == notice.body && result.item.question?.state.rawValue == step[2])
        }
        expected.append([kind, id])
      case "withdraw":
        _ = try storage.withdrawQuestion(id: alias, by: "lead")
        expected.append([kind, alias])
      case "dispatch":
        let id = try store.issue(taskBody: step[2]).record.id
        try CoordinationStore.$actor.withValue("pane:" + lead.uuidString) {
          try store.bind(dispatchID: id, binding: worker)
        }
        ids[alias] = id
        expected.append(["dispatch." + kind, id])
      case "cancel":
        let id = try #require(ids[alias])
        _ = try store.reviewTask(.init(action: .cancel, id: id, assignment: 1), caller: lead)
        expected.append(["dispatch." + kind, id])
        expected.append(["question.withdrawn", step[2]])
        #expect(try storage.unreadInbox(for: "worker").isEmpty)
      default:
        Issue.record("Unexpected question step")
        return
      }
      try check(storage)
      position += 1
    }
    #expect(position == events.count)
  }
}
