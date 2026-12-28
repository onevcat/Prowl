import Foundation
import ProwlCLIShared

nonisolated enum QuestionFailure: Error, Equatable {
  case notFound, conflict, invalidTask, noGiver
}

extension CoordinationMachine {
  /// Delivery and read receipts do not settle the obligation to answer.
  struct Question {
    let id: String
    let asker: String
    let receiver: String
    let state: QuestionReceipt.State
    let replyID: String?
    let parentID: String?

    var receipt: QuestionReceipt { .init(id: id, state: state, parentID: parentID) }

    func withdraw(by agent: String) throws -> QuestionReceipt {
      guard asker == agent else { throw QuestionFailure.notFound }
      guard state == .open || state == .withdrawn else { throw QuestionFailure.conflict }
      return QuestionReceipt(id: id, state: .withdrawn, parentID: parentID)
    }

    func reply(by agent: String) throws -> QuestionReceipt {
      guard receiver == agent else { throw QuestionFailure.notFound }
      let late = state == .withdrawn || state == .noAnswer
      return QuestionReceipt(
        id: id, state: late ? state : .answered, parentID: parentID, sentAsMessage: late ? true : nil)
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
        "SELECT asker, receiver, state, reply_id, parent_id FROM questions WHERE id = ?", [id]
      ).first
    else { throw QuestionFailure.notFound }
    guard let state = QuestionReceipt.State(rawValue: row[2]) else { throw Failure.invalidRecord }
    return .init(
      id: id, asker: row[0], receiver: row[1], state: state, replyID: row[3].isEmpty ? nil : row[3],
      parentID: row[4].isEmpty ? nil : row[4])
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

  private func child(of id: String) throws -> CoordinationMachine.Question? {
    let row = try database.run("SELECT id FROM questions WHERE parent_id != '' AND parent_id = ?", [id]).first
    return try row.map { try question(id: $0[0]) }
  }

  /// Only the first hop uses the named task. Every further hop must follow a
  /// real delegation link to a task still held by the previous giver.
  private func destination(
    for original: CoordinationMachine.Question, item: InboxItem
  ) throws -> (String, InboxItem.TaskVersion) {
    guard let version = item.task, let snapshot = try dispatch(id: version.id),
      let task = snapshot.binding?.task, task.assignment == version.assignment, task.decision == nil,
      snapshot.record.state == .pending || snapshot.record.state == .completed
    else { throw QuestionFailure.noGiver }
    var target = version
    var giver = task.giverAgentID
    if original.parentID != nil {
      guard let key = task.serves, let parent = try dispatch(id: key),
        let holder = parent.binding, holder.agentID == original.receiver,
        let upstream = holder.task, upstream.decision == nil,
        parent.record.state == .pending || parent.record.state == .completed
      else { throw QuestionFailure.noGiver }
      target = .init(id: key, assignment: upstream.assignment, submission: upstream.number)
      giver = upstream.giverAgentID
    }
    guard let giver, inboxPane(for: giver) != nil, giver != original.receiver else {
      throw QuestionFailure.noGiver
    }
    var ancestor: CoordinationMachine.Question? = original
    while let current = ancestor {
      guard current.asker != giver else { throw QuestionFailure.noGiver }
      ancestor = try current.parentID.map { try question(id: $0) }
    }
    return (giver, target)
  }

  func forwardQuestion(id: String, by agent: String, sender: String) throws -> QuestionReceipt {
    let original = try question(id: id)
    guard original.receiver == agent else { throw QuestionFailure.notFound }
    if let existing = try child(of: id) { return existing.receipt }
    guard original.state == .open else { throw QuestionFailure.conflict }
    guard let (header, file) = try inboxEntry(id: id, for: agent) else { throw Failure.invalidRecord }
    let (giver, version) = try destination(for: original, item: header)
    let receipt = QuestionReceipt(id: UUID().uuidString, state: .open, parentID: id)
    var item = InboxItem(
      id: receipt.id, kind: .question, sender: sender, senderAgentID: agent, wake: true, task: version)
    item.question = receipt
    let body = try readBody(file)
    try database.transaction {
      try database.run(
        """
        INSERT INTO questions(id, asker, receiver, task_id, state, reply_id, parent_id)
        VALUES (?, ?, ?, ?, 'open', '', ?)
        """, [item.id, agent, giver, version.id, id])
      try clearNudge(id)
      try event("question.forwarded", id: item.id, actor: Self.actor)
      try insertInbox(item, for: giver, name: file, actor: Self.actor)
    }
    offerQuestion(.init(recipient: giver, item: item, body: body))
    return receipt
  }

  func remindQuestion(_ id: String, _ save: (_ item: String) throws -> Void) throws -> TaskNotice {
    let original = try question(id: id)
    guard let (_, file) = try inboxEntry(id: id, for: original.receiver) else { throw Failure.invalidRecord }
    var item = InboxItem(id: UUID().uuidString, kind: .reminder, sender: "Prowl", wake: true)
    item.question = original.receipt
    let body = try readBody(file)
    try database.transaction {
      try save(item.id)
      try event("question.reminded", id: id, actor: "app")
      try insertInbox(item, for: original.receiver, name: file, actor: "app")
    }
    return TaskNotice(recipient: original.receiver, item: item, body: body)
  }

  func expireQuestion(_ id: String) throws -> TaskNotice {
    let original = try question(id: id)
    var notice: TaskNotice?
    try database.transaction { notice = try setUnanswered(original, actor: "app") }
    guard let notice else { throw Failure.invalidRecord }
    return notice
  }

  private func setUnanswered(_ original: CoordinationMachine.Question, actor: String) throws -> TaskNotice {
    var item = InboxItem(id: UUID().uuidString, kind: .noAnswer, sender: "Prowl", wake: true)
    item.question = .init(id: original.id, state: .noAnswer, parentID: original.parentID)
    try database.run("UPDATE questions SET state = 'no_answer' WHERE id = ?", [original.id])
    try event("question.no_answer", id: original.id, actor: actor)
    try insertInbox(item, for: original.asker, name: "", actor: actor)
    return TaskNotice(recipient: original.asker, item: item, body: "")
  }

  func openQuestions(to agentID: String) throws -> [String] {
    try database.run("SELECT id FROM questions WHERE receiver = ? AND state = 'open' ORDER BY rowid", [agentID])
      .map { $0[0] }
  }

  /// The agent is dismissed: it answers nothing, and it needs no answer. The result has the questions to it.
  func endQuestions(of agentID: String) throws -> [String] {
    let unanswered = try openQuestions(to: agentID)
    var notices: [TaskNotice] = []
    try database.transaction {
      notices = try unanswered.map { try setUnanswered(question(id: $0), actor: Self.actor) }
      // Its forwarded questions are here too.
      for row in try database.run(
        "SELECT id FROM questions WHERE asker = ? AND state = 'open' ORDER BY rowid", [agentID])
      {
        notices += try withdrawChain(from: question(id: row[0]), actor: Self.actor, caller: agentID)
      }
    }
    notices.forEach(offerQuestion)
    return unanswered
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
    let late = receipt.sentAsMessage == true
    var item = InboxItem(
      id: UUID().uuidString, kind: late ? .message : .reply, sender: sender, senderAgentID: agent, wake: true)
    item.question = receipt
    var withdrawals: [TaskNotice] = []
    try writeBody(text) { name in
      try database.run(
        "UPDATE questions SET state = ?, reply_id = ? WHERE id = ? AND reply_id = ''",
        [receipt.state.rawValue, item.id, id])
      try requireChange()
      try event(late ? "question.late" : "question.answered", id: id, actor: Self.actor)
      try insertInbox(item, for: original.asker, name: name, actor: Self.actor)
      if !late {
        if let child = try child(of: id), child.state == .open {
          withdrawals = try withdrawChain(from: child, actor: Self.actor, caller: agent)
        }
      }
    }
    withdrawals.forEach(offerQuestion)
    offerQuestion(TaskNotice(recipient: original.asker, item: item, body: text))
    return receipt
  }

  func withdrawQuestion(id: String, by agent: String) throws -> QuestionReceipt {
    let original = try question(id: id)
    let receipt = try original.withdraw(by: agent)
    if original.state == .open {
      var notices: [TaskNotice] = []
      try database.transaction {
        notices = try withdrawChain(from: original, actor: Self.actor, caller: agent)
      }
      notices.forEach(offerQuestion)
    }
    return receipt
  }

  private func withdrawChain(
    from root: CoordinationMachine.Question, actor: String, caller: String?
  ) throws -> [TaskNotice] {
    var notices: [TaskNotice] = []
    var next: CoordinationMachine.Question? = root
    while let current = next, current.state == .open {
      let id = current.id
      try database.run("UPDATE questions SET state = 'withdrawn' WHERE id = ? AND state = 'open'", [id])
      try requireChange()
      try event("question.withdrawn", id: id, actor: actor)
      next = try child(of: id)
      // The middle agent needs no wake for its own withdrawal.
      if current.asker == caller { continue }
      var item = InboxItem(id: UUID().uuidString, kind: .withdrawal, sender: "Prowl", wake: true)
      item.question = .init(id: id, state: .withdrawn, parentID: current.parentID)
      try insertInbox(item, for: current.asker, name: "", actor: actor)
      notices.append(TaskNotice(recipient: current.asker, item: item, body: ""))
    }
    return notices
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
      if submitting && row[1] != caller { continue }
      // An earlier row may already have withdrawn this entire branch.
      let root = try question(id: row[0])
      notices += try withdrawChain(from: root, actor: actor, caller: caller)
    }
    return notices
  }

  private func inboxOwner(for actor: String) -> String? {
    guard actor.hasPrefix("pane:"), let pane = UUID(uuidString: String(actor.dropFirst(5))) else { return nil }
    return inboxOwner(at: pane)
  }
}
