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
    #expect(throws: CoordinationStore.Failure.database) {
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
    for (alias, notice) in notices {
      let result = try #require(try storage.readInbox(id: notice.item.id, for: notice.recipient))
      #expect(result.body == notice.body)
      let state: QuestionReceipt.State
      if alias == "answer" || (alias == "color" && ids["answer"] != nil) {
        state = .answered
      } else if expected.contains(["question.withdrawn", notice.item.id]) {
        state = .withdrawn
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

  private func drive(steps: [[String]], events: [[String]]) async throws {
    let storage = try CoordinationStore(baseDirectory: root)
    let store = AgentDispatchStore(coordination: storage)
    storage.locateInbox(agentID: "lead", at: lead)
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
      case "ask", "reply":
        if step[0] == "ask" {
          try #require(kind == "question.asked")
          let task = step.count == 4 ? try #require(ids[step[3]]) : nil
          let receipt = try storage.ask(id: alias, from: (lead, "Lead"), to: "worker", taskID: task, text: step[2])
          #expect(receipt.state == .open)
          expected.append([kind, alias])
        } else {
          try #require(kind == "question.answered")
          let key = try #require(ids[step[2]])
          let receipt = try storage.replyToQuestion(id: key, by: "worker", sender: "Worker", text: step[3])
          #expect(receipt.state == .answered && receipt.id == key)
          expected.append([kind, key])
        }
        try #require(offered.count == 1)
        let notice = offered.removeFirst()
        #expect(notice.recipient == (step[0] == "ask" ? "worker" : "lead") && notice.item.wake)
        #expect(notice.body == (step[0] == "ask" ? step[2] : step[3]))
        ids[alias] = notice.item.id
        notices[alias] = notice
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
