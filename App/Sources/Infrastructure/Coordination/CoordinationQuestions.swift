import Foundation
import ProwlCLIShared

nonisolated enum QuestionFailure: Error, Equatable {
  case notFound, conflict, invalidTask, noGiver
}

extension CoordinationMachine {
  /// Temporary until A5c provides a shared turn identity. A permission prompt
  /// interrupts the observation; only renewed work can finish a turn.
  struct QuestionTurns {
    private var working: Set<String> = []

    mutating func ended(_ target: String, state: AgentDisplayState) -> Bool {
      switch state {
      case .working: working.insert(target)
      case .blocked: clear(target)
      case .done, .idle: return working.remove(target) != nil
      }
      return false
    }

    mutating func clear(_ target: String) { working.remove(target) }
  }

  enum QuestionAction { case remind, noAnswer }

  /// Delivery and read receipts do not settle the obligation to answer.
  struct Question {
    let id: String
    let asker: String
    let receiver: String
    let state: QuestionReceipt.State
    let replyID: String?
    let parentID: String?
    let reminded: Bool

    var receipt: QuestionReceipt { .init(id: id, state: state, parentID: parentID) }

    /// Only delivered obligations without an open child can reach this transition.
    var nextAction: QuestionAction { reminded ? .noAnswer : .remind }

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
        "SELECT asker, receiver, state, reply_id, parent_id, reminded FROM questions WHERE id = ?", [id]
      ).first
    else { throw QuestionFailure.notFound }
    guard let state = QuestionReceipt.State(rawValue: row[2]) else { throw Failure.invalidRecord }
    return .init(
      id: id, asker: row[0], receiver: row[1], state: state, replyID: row[3].isEmpty ? nil : row[3],
      parentID: row[4].isEmpty ? nil : row[4], reminded: row[5] == "1")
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
      try event("question.forwarded", id: item.id, actor: Self.actor)
      try insertInbox(item, for: giver, name: file, actor: Self.actor)
    }
    offerQuestion(.init(recipient: giver, item: item, body: body))
    return receipt
  }

  /// The middle agent's obligation resumes only when the child's outcome reaches it.
  private func resumeParent(of original: CoordinationMachine.Question, after item: InboxItem) throws {
    guard let parent = original.parentID else { return }
    try database.run("UPDATE questions SET gate_id = ? WHERE id = ? AND state = 'open'", [item.id, parent])
  }

  /// The receiver ended a turn. Each obligation whose gate had arrived by then moves one step.
  /// `isSubmitted` names items that the agent has, although their delivery is not committed yet.
  /// `save` runs one obligation, now or after a lock. Each one stands alone: a missing body must
  /// not block a different question.
  func questionTurnEnded(
    for agent: String, canCount: () -> Bool = { true }, isSubmitted: (String) -> Bool = { _ in false },
    save: (_ gate: String, _ write: @escaping () throws -> Void) throws -> Void = { try $1() }
  ) throws {
    let due = try obligations(of: agent).filter { $0.hasArrived || isSubmitted($0.gate) }
    guard !due.isEmpty, canCount() else { return }
    var firstFailure: (any Error)?
    for obligation in due {
      do {
        try save(obligation.gate) { try self.advanceQuestion(obligation, of: agent) }
      } catch {
        if firstFailure == nil { firstFailure = error }
      }
    }
    if let firstFailure { throw firstFailure }
  }

  private struct Obligation {
    let question: String
    /// The item that must reach the receiver before a turn can count.
    let gate: String
    let hasArrived: Bool
  }

  /// Open questions that `agent` must answer. A question with an open child is paused.
  private func obligations(of agent: String) throws -> [Obligation] {
    try database.run(
      """
      SELECT q.id, i.id, json_extract(i.header, '$.state') IN ('delivered', 'read')
      FROM questions q JOIN inbox_items i ON i.id = COALESCE(NULLIF(q.gate_id, ''), q.id)
      WHERE q.receiver = ? AND q.state = 'open'
        AND NOT EXISTS (
          SELECT 1 FROM questions child
          WHERE child.parent_id != '' AND child.parent_id = q.id AND child.state = 'open')
      ORDER BY q.rowid
      """, [agent]
    ).map { Obligation(question: $0[0], gate: $0[1], hasArrived: $0[2] == "1") }
  }

  private func advanceQuestion(_ obligation: Obligation, of agent: String) throws {
    // An answer, a withdrawal or a forward can commit while this write waits for a lock.
    guard
      try obligations(of: agent).contains(where: {
        $0.question == obligation.question && $0.gate == obligation.gate && $0.hasArrived
      })
    else { return }
    var notice: TaskNotice?
    try database.transaction { notice = try advanceQuestion(question(id: obligation.question)) }
    // A failed commit must never publish a pointer.
    if let notice { offerQuestion(notice) }
  }

  private func advanceQuestion(_ original: CoordinationMachine.Question) throws -> TaskNotice {
    let id = original.id
    let reminder = original.nextAction == .remind
    let recipient = reminder ? original.receiver : original.asker
    var item = InboxItem(id: UUID().uuidString, kind: reminder ? .reminder : .noAnswer, sender: "Prowl", wake: true)
    let name: String
    if reminder {
      guard let (_, file) = try inboxEntry(id: id, for: original.receiver) else { throw Failure.invalidRecord }
      name = file
      item.question = original.receipt
      try database.run("UPDATE questions SET gate_id = ? WHERE id = ?", [item.id, id])
    } else {
      name = ""
      item.question = .init(id: id, state: .noAnswer, parentID: original.parentID)
      try database.run("UPDATE questions SET state = 'no_answer' WHERE id = ?", [id])
      try resumeParent(of: original, after: item)
    }
    try event(reminder ? "question.reminded" : "question.no_answer", id: id, actor: "app")
    try insertInbox(item, for: recipient, name: name, actor: "app")
    return TaskNotice(recipient: recipient, item: item, body: reminder ? try readBody(name) : "")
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
        try resumeParent(of: original, after: item)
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
      if current.asker == caller {
        // The middle agent needs no wake for its own withdrawal. An unsent
        // reminder may have left the queue while the child was open.
        if let parent = current.parentID {
          try database.run(
            "UPDATE questions SET gate_id = '' WHERE id = ? AND state = 'open' AND reminded = 0", [parent])
        }
        continue
      }
      var item = InboxItem(id: UUID().uuidString, kind: .withdrawal, sender: "Prowl", wake: true)
      item.question = .init(id: id, state: .withdrawn, parentID: current.parentID)
      try resumeParent(of: current, after: item)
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
