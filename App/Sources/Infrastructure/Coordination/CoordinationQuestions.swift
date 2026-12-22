import Foundation
import ProwlCLIShared

nonisolated enum QuestionFailure: Error, Equatable {
  case notFound, conflict, invalidTask
}

extension CoordinationMachine {
  /// Delivery and read receipts do not settle the obligation to answer.
  struct Question {
    let id: String
    let asker: String
    let receiver: String
    let state: QuestionReceipt.State
    let replyID: String?

    func withdraw(by agent: String) throws -> QuestionReceipt {
      guard asker == agent else { throw QuestionFailure.notFound }
      guard state != .answered else { throw QuestionFailure.conflict }
      return QuestionReceipt(id: id, state: .withdrawn)
    }

    func reply(by agent: String) throws -> QuestionReceipt {
      guard receiver == agent else { throw QuestionFailure.notFound }
      return QuestionReceipt(id: id, state: state == .open ? .answered : state)
    }
  }

  func questionTask(askedBy pane: UUID, agentID: String) throws -> InboxItem.TaskVersion {
    guard let binding = snapshot.binding, let task = binding.task, task.decision == nil,
      snapshot.record.state == .pending || snapshot.record.state == .completed,
      (binding.surfaceID == pane && binding.agentID == agentID)
        || (task.giver == "pane:" + pane.uuidString && task.giverAgentID == agentID)
    else { throw QuestionFailure.invalidTask }
    return .init(id: snapshot.record.id, assignment: task.assignment, submission: task.number)
  }
}

extension CoordinationStore {
  func question(id: String) throws -> CoordinationMachine.Question {
    guard
      let row = try database.run(
        "SELECT asker, receiver, state, reply_id FROM questions WHERE id = ?", [id]
      ).first
    else { throw QuestionFailure.notFound }
    guard let state = QuestionReceipt.State(rawValue: row[2]) else { throw Failure.invalidRecord }
    return .init(id: id, asker: row[0], receiver: row[1], state: state, replyID: row[3].isEmpty ? nil : row[3])
  }

  func ask(
    id: String, from sender: (pane: UUID, label: String), to receiver: String, taskID: String?, text: String
  ) throws -> QuestionReceipt {
    guard let asker = inboxOwner(at: sender.pane), asker != receiver, inboxPane(for: receiver) != nil else {
      throw QuestionFailure.notFound
    }
    let version = try taskID.map { key in
      guard let task = try dispatch(id: key) else { throw QuestionFailure.invalidTask }
      return try CoordinationMachine(snapshot: task).questionTask(askedBy: sender.pane, agentID: asker)
    }
    let receipt = QuestionReceipt(id: id, state: .open)
    var item = InboxItem(id: id, kind: .question, sender: sender.label, senderAgentID: asker, wake: true, task: version)
    item.question = receipt
    try writeBody(text) { name in
      try database.run(
        "INSERT INTO questions(id, asker, receiver, task_id, state, reply_id) VALUES (?, ?, ?, ?, 'open', '')",
        [id, asker, receiver, taskID ?? ""])
      try event("question.asked", id: id, actor: Self.actor)
      try insertInbox(item, for: receiver, name: name, actor: Self.actor)
    }
    offerQuestion(TaskNotice(recipient: receiver, item: item, body: text))
    return receipt
  }

  func replyToQuestion(id: String, by agent: String, sender: String, text: String) throws -> QuestionReceipt {
    let original = try question(id: id)
    let receipt = try original.reply(by: agent)
    if let previous = original.replyID {
      guard let (_, file) = try inboxEntry(id: previous, for: original.asker),
        try readBody(file).utf8.elementsEqual(text.utf8)
      else { throw QuestionFailure.conflict }
      return receipt
    }
    let late = receipt.state == .withdrawn
    var item = InboxItem(
      id: UUID().uuidString, kind: late ? .message : .reply, sender: sender, senderAgentID: agent, wake: true)
    item.question = receipt
    try writeBody(text) { name in
      try database.run(
        "UPDATE questions SET state = ?, reply_id = ? WHERE id = ? AND reply_id = ''",
        [receipt.state.rawValue, item.id, id])
      try requireChange()
      try event(late ? "question.late" : "question.answered", id: id, actor: Self.actor)
      try insertInbox(item, for: original.asker, name: name, actor: Self.actor)
    }
    offerQuestion(TaskNotice(recipient: original.asker, item: item, body: text))
    return receipt
  }

  func withdrawQuestion(id: String, by agent: String) throws -> QuestionReceipt {
    let original = try question(id: id)
    let receipt = try original.withdraw(by: agent)
    if original.state == .open {
      try database.transaction { try markWithdrawn(id, actor: Self.actor) }
    }
    return receipt
  }

  private func markWithdrawn(_ id: String, actor: String) throws {
    try database.run("UPDATE questions SET state = 'withdrawn' WHERE id = ? AND state = 'open'", [id])
    try requireChange()
    try event("question.withdrawn", id: id, actor: actor)
  }

  func withdrawQuestions(taskID: String, actor: String, submitting: Bool = false) throws -> [TaskNotice] {
    try withdrawQuestions(taskID: taskID, actor: actor, agentID: inboxOwner(for: actor), submitting: submitting)
  }

  /// Runs in the task transaction. A submission ends only the submitter's own questions.
  func withdrawQuestions(
    taskID: String, actor: String, agentID caller: String?, submitting: Bool
  ) throws -> [TaskNotice] {
    let rows = try database.run(
      "SELECT id, asker FROM questions WHERE task_id = ? AND state = 'open' ORDER BY rowid", [taskID])
    var notices: [TaskNotice] = []
    for row in rows {
      let id = row[0]
      let asker = row[1]
      if submitting && asker != caller { continue }
      try markWithdrawn(id, actor: actor)
      guard asker != caller else { continue }
      var item = InboxItem(id: UUID().uuidString, kind: .withdrawal, sender: "Prowl", wake: true)
      item.question = QuestionReceipt(id: id, state: .withdrawn)
      // System withdrawals have no user body. The header carries the question ID and result.
      try insertInbox(item, for: asker, name: "", actor: actor)
      notices.append(TaskNotice(recipient: asker, item: item, body: ""))
    }
    return notices
  }

  private func inboxOwner(for actor: String) -> String? {
    guard actor.hasPrefix("pane:"), let pane = UUID(uuidString: String(actor.dropFirst(5))) else { return nil }
    return inboxOwner(at: pane)
  }
}
