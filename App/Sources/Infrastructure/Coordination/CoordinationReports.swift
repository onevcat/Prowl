import Foundation
import ProwlCLIShared

/// The decision of the party above the giver about a task at the return limit.
nonisolated struct ReturnAnswer {
  /// Nil when the person decided.
  let agentID: String?
  let sender: String
  let text: String

  init(_ change: TaskChange, by agentID: String?, sender: String, reason: String?) {
    self.agentID = agentID
    self.sender = sender
    let task = "Task \(change.snapshot.record.id)"
    text =
      switch change.kind {
      case "accepted": "\(task) is accepted. You have no decision to make."
      case "cancelled": "\(task) is cancelled. You have no decision to make."
      default: "\(task) goes back to its holder one more time." + (reason.map { "\nReason: " + $0 } ?? "")
      }
  }
}

nonisolated enum MissionReportFailure: CommandErrorConvertible, Equatable {
  /// The pane is not the pane of the lead of an open Mission.
  case notLead
  /// The pane has no lead of an open Mission and no coordinator.
  case noAsker
  /// The person removed the coordinator, so its question would have no place in the app.
  case removedCoordinator
  /// A coordinator named a task of a Mission. Its question would then hold that Mission.
  case missionTask
  /// The report was not sent.
  case openWork([MissionOpenWorkItem])
  /// The result was not accepted. Nobody can force this check.
  case unsettled([MissionOpenWorkItem])

  var commandError: CommandError {
    switch self {
    case .notLead:
      .init(
        code: CLIErrorCode.missionContextRequired,
        message: "Run this command in the pane of the lead of a Mission that is not closed.")
    case .noAsker:
      .init(
        code: CLIErrorCode.missionContextRequired,
        message: "Run this command in the pane of a coordinator, or of the lead of a Mission that is not closed.")
    case .removedCoordinator:
      .init(
        code: CLIErrorCode.missionContextRequired,
        message: "The person removed this coordinator, so Prowl does not show its questions. Ask in your text.")
    case .missionTask:
      .init(
        code: CLIErrorCode.invalidArgument,
        message: "A question of a coordinator holds no Mission. Leave --task out, and name the task in the text.")
    case .openWork(let items):
      .missionOpenWork(items, advice: "Settle it first. With --force the report is sent, and it lists this work.")
    case .unsettled(let items):
      .missionOpenWork(items, advice: "The result cannot be accepted before this work is settled or cancelled.")
    }
  }
}

extension CommandError {
  nonisolated static func missionOpenWork(_ items: [MissionOpenWorkItem], advice: String) -> CommandError {
    var message = "The Mission has open work: \(items.map(\.text).joined(separator: "; ")). \(advice)"
    if items.contains(where: { $0.kind == .question }) {
      // Nobody else can end it, and these members can be gone.
      message +=
        " A question ends when its receiver answers it, or when its sender withdraws it with"
        + " prowl message --withdraw <question-id>. If both are gone, start one of them again."
    }
    return .init(
      code: CLIErrorCode.missionOpenWork, message: message,
      details: try? RawJSON(encoding: ["open_work": items]))
  }
}

/// A result without a decision. New work in the Mission makes it void.
nonisolated struct VoidResult {
  /// The brief is open again. The new assignment number makes each command for the old result stale.
  let brief: AgentDispatchSnapshot
  /// Nil when the person gave the brief.
  let notice: TaskNotice?

  init?(of brief: AgentDispatchSnapshot, at time: Date) {
    guard case .completed(let id, _, _, let created, _) = brief.record, var binding = brief.binding,
      var task = binding.task, task.decision == nil
    else { return nil }
    let old = InboxItem.TaskVersion(id: id, assignment: task.assignment, submission: task.number)
    task.assignment += 1
    task.assignedAt = time
    task.lastMove = nil
    binding.task = task
    self.brief = .init(record: .pending(id: id, createdAt: created), binding: binding)
    notice = task.giverAgentID.map {
      TaskNotice(
        recipient: $0,
        item: InboxItem(id: UUID().uuidString, kind: .resultVoid, sender: "Prowl", wake: false, task: old), body: "")
    }
  }
}

nonisolated struct MissionProgress: Equatable {
  let time: Date
  let text: String
}

nonisolated struct MissionQuestion {
  /// Nil for the question of a coordinator.
  let missionID: String?
  let receipt: QuestionReceipt
  let isForPerson: Bool
}

/// The lead of a Mission speaks to the party above it (docs-ai 103.032). Above a coordinator is only the person.
extension CoordinationStore {
  /// The person as the receiver of a question. No agent record has this ID, and the person has no turn that
  /// ends, so no reminder and no "no answer" applies.
  nonisolated static let personID = "person"

  func reportQuestion(
    id: String, kind: MissionQuestionKind, from sender: (pane: UUID, label: String), taskID: String?, text: String
  ) throws -> MissionQuestion {
    let (asker, mission) = try askingParty(at: sender.pane)
    // The task excuses its holder while the question is open, so it must have the link when there is no doubt.
    let task = try questionTask(taskID ?? onlyTask(heldBy: asker), askedBy: sender.pane, agentID: asker)
    if mission == nil, let id = task?.id, try dispatch(id: id)?.binding?.task?.mission != nil {
      throw MissionReportFailure.missionTask
    }
    var item = InboxItem(id: id, kind: .question, sender: sender.label, senderAgentID: asker, wake: true, task: task)
    item.missionID = mission?.id
    item.questionKind = kind
    let receiver = kind == .approval ? Self.personID : mission.map { Self.receiverID($0.parent) } ?? Self.personID
    return .init(
      missionID: mission?.id, receipt: try openQuestion(item, from: asker, to: receiver, text: text),
      isForPerson: receiver == Self.personID)
  }

  /// Returns the Mission.
  func reportProgress(from sender: (pane: UUID, label: String), text: String) throws -> String {
    let (lead, mission) = try reportingLead(at: sender.pane)
    var item = InboxItem(
      id: UUID().uuidString, kind: .progress, sender: sender.label, senderAgentID: lead, wake: false)
    item.missionID = mission.id
    try writeBody(text) { name in
      try event("mission.progress", id: mission.id, actor: Self.actor)
      try insertInbox(item, for: Self.receiverID(mission.parent), name: name, actor: Self.actor)
    }
    return mission.id
  }

  func latestProgress(of missionID: String) throws -> MissionProgress? {
    let row = try database.run(
      """
      SELECT e.time, i.body FROM inbox_items i JOIN events e ON e.record_id = i.id AND e.kind = 'inbox.queued'
      WHERE json_extract(i.header, '$.kind') = 'progress' AND json_extract(i.header, '$.mission') = ?
      ORDER BY i.rowid DESC LIMIT 1
      """, [missionID]
    ).first
    guard let row else { return nil }
    guard let time = Double(row[0]) else { throw Failure.invalidRecord }
    return .init(time: Date(timeIntervalSinceReferenceDate: time), text: try readBody(row[1]))
  }

  /// Runs in the transaction that records the start of the new task. The party above cannot decide about a version
  /// that it did not see, so the question about the old one ends. The giver has the notice of the void result.
  func void(_ result: VoidResult) throws -> [TaskNotice] {
    guard let binding = String(data: try JSONEncoder().encode(result.brief.binding), encoding: .utf8) else {
      throw Failure.invalidRecord
    }
    let id = result.brief.record.id
    try database.run(
      """
      UPDATE dispatches SET state = 'pending', binding = ?, changed = ?, detail = '', body = ''
      WHERE id = ? AND state = 'completed'
      """, [binding, String((result.brief.binding?.task?.assignedAt ?? Date()).timeIntervalSinceReferenceDate), id])
    try requireChange()
    try event("dispatch.voided", id: id, actor: Self.actor)
    if let notice = result.notice { try insertInbox(notice.item, for: notice.recipient, name: "", actor: "app") }
    return try returnQuestions(about: id).first.map {
      try withdrawChain(from: $0, actor: Self.actor, caller: result.notice?.recipient)
    } ?? []
  }

  /// The oldest item is first.
  func needsYou() throws -> [NeedsYouItem] {
    let stops = try lostLeadsForThePerson() + gatesForThePerson() + pausesForThePerson()
    return try (questionsForThePerson() + resultsForThePerson() + stops).sorted { $0.time < $1.time }.compactMap {
      var item = $0
      if let id = item.missionID {
        item.missionName = try mission(id: id)?.name
      } else if let asker = try item.agentID.flatMap(asker(agentID:)) {
        guard asker.hasRow else { return nil }
        (item.coordinatorID, item.missionName) = (asker.id, asker.name)
      }
      return item
    }
  }

  /// The person has no inbox to read, so the app shows these.
  func missionNotice(_ notice: TaskNotice) throws -> MissionNotice? {
    let task = try notice.item.task.flatMap { try dispatch(id: $0.id) }?.binding?.task
    guard let mission = try (notice.item.missionID ?? task?.mission).flatMap(mission(id:)) else { return nil }
    // A lead that is gone is an item of the person.
    guard notice.item.kind == .noAction else { return nil }
    return MissionNotice(kind: .noResult, missionName: mission.name, agentID: notice.item.senderAgentID)
  }

  /// The items that wait for a decision. Without the text of the questions. A file that cannot be read must not stop a
  /// command about a different Mission.
  func needsYouWithoutText(in mission: String) throws -> [NeedsYouItem] {
    try (questionsForThePerson(in: mission) + resultsForThePerson(in: mission)).sorted { $0.time < $1.time }
  }

  /// Nil for a question to an agent.
  func questionToPerson(id: String) throws -> (kind: MissionQuestionKind, time: Date)? {
    let row = try database.run(
      """
      SELECT i.header, e.time FROM inbox_items i JOIN events e ON e.record_id = i.id AND e.kind = 'inbox.queued'
      WHERE i.id = ? AND i.agent_id = ?
      """, [id, Self.personID]
    ).first
    guard let row else { return nil }
    guard let time = Double(row[1]) else { throw Failure.invalidRecord }
    let item = try JSONDecoder().decode(InboxItem.self, from: Data(row[0].utf8))
    return (item.questionKind ?? .judgment, Date(timeIntervalSinceReferenceDate: time))
  }

  /// The open questions that this agent asked the person itself before `text`, and that it can pass an answer on for:
  /// no approval, no decision at the return limit, and no question of an agent below it.
  func questionsToPerson(from agentID: String, at pane: UUID, before text: Date) throws -> [String] {
    guard try canAskPerson(at: pane) else { return [] }
    return try database.run(
      "SELECT id FROM questions WHERE receiver = ? AND asker = ? AND state = 'open' AND parent_id = '' ORDER BY rowid",
      [Self.personID, agentID]
    ).map { $0[0] }.filter { id in
      try questionToPerson(id: id).map { $0.kind == .judgment && $0.time < text } == true
    }
  }

  /// An agent in words for the person, at the start of a sentence.
  func title(ofAgent id: String) -> String {
    guard let member = try? missionMember(agentID: id), let mission = try? mission(id: member.missionID) else {
      return "The agent that started this Mission"
    }
    return member.isLead ? "The lead of the Mission “\(mission.name)”" : "The agent \(member.name)"
  }

  func questionText(id: String) throws -> String? {
    try database.run("SELECT body FROM inbox_items WHERE id = ?", [id]).first.map { try readBody($0[0]) }
  }

  /// The open questions of a coordinator to the person that are in no Mission. The oldest is first.
  func questions(ofCoordinator agentID: String) throws -> [String] {
    try questionsForThePerson(from: agentID).filter { $0.missionID == nil }.map(\.id)
  }

  private func questionsForThePerson(in mission: String? = nil, from asker: String? = nil) throws -> [NeedsYouItem] {
    try database.run(
      """
      SELECT q.id, q.asker, e.time, i.header, i.body FROM questions q JOIN inbox_items i ON i.id = q.id
      JOIN events e ON e.record_id = i.id AND e.kind = 'inbox.queued'
      WHERE q.receiver = ?1 AND q.state = 'open' AND (?2 = '' OR json_extract(i.header, '$.mission') = ?2)
        AND (?3 = '' OR q.asker = ?3)
      ORDER BY q.rowid
      """, [Self.personID, mission ?? "", asker ?? ""]
    ).compactMap { row in
      guard let time = Double(row[2]) else { throw Failure.invalidRecord }
      let item = try JSONDecoder().decode(InboxItem.self, from: Data(row[3].utf8))
      var question = NeedsYouItem(
        id: row[0], kind: .question(item.questionKind ?? .judgment), time: Date(timeIntervalSinceReferenceDate: time),
        missionID: item.missionID, agentID: row[1], task: item.task,
        text: mission == nil && asker == nil ? try readBody(row[4]) : "")
      if item.questionKind == .returnLimit, let task = item.task {
        let gate = try task.submission.flatMap { try latestGate(task.id, submission: $0) }
        // Nobody can decide until the gate ends. Then the question is a new item.
        if gate?.isOpen == true { return nil }
        question.attempt = gate?.attempt
        if case .completed(_, let outcome, _, _, _) = try dispatch(id: task.id)?.record { question.outcome = outcome }
      }
      return question
    }
  }

  private func resultsForThePerson(in mission: String? = nil) throws -> [NeedsYouItem] {
    try dispatches(
      where: """
        state = 'completed' AND json_extract(binding, '$.task.isBrief') = 1
          AND json_extract(binding, '$.task.giver') = 'person' AND json_extract(binding, '$.task.decision') IS NULL
          AND EXISTS (SELECT 1 FROM missions WHERE id = json_extract(binding, '$.task.mission') AND state != 'closed')
          AND (?1 = '' OR json_extract(binding, '$.task.mission') = ?1)
        """, [mission ?? ""]
    ).compactMap { item in
      guard case .completed(let id, let outcome, let summary, _, let time) = item.record, let task = item.binding?.task
      else { return nil }
      var result = NeedsYouItem(
        id: id, kind: .result(outcome), time: time, missionID: task.mission, agentID: item.binding?.agentID,
        task: .init(id: id, assignment: task.assignment, submission: task.number), text: summary, outcome: outcome)
      if outcome == .succeeded, let reminder = try task.mission.flatMap(resultReminder) {
        result.isQuiet = reminder.version == result.version && reminder.shown >= ResultReminder.limit
      }
      return result
    }
  }

  /// The Missions of the person that stand still because nobody leads them. A result comes first: with a decision
  /// about it, the Mission can end without its lead.
  func lostLeadsForThePerson() throws -> [NeedsYouItem] {
    try openMissions().compactMap { mission in
      guard mission.parent == .person, [.running, .interrupted].contains(mission.state),
        let lead = try missionMembers(of: mission.id).first(where: \.isLead), lead.state == .gone,
        let agentID = lead.agentID, let loss = try loss(of: lead.id, agentID: agentID),
        try resultsForThePerson(in: mission.id).isEmpty
      else { return nil }
      let facts = try missionFacts(of: mission, needsYou: [])
      guard facts.isLeadGone else { return nil }
      return NeedsYouItem(
        id: mission.id, kind: .leadGone(event: loss.event, facts.recoveries), time: loss.time, missionID: mission.id,
        agentID: nil, task: nil,
        text: String(
          localized: "The Mission does not continue without its lead. A part of the work can be in the worktree."))
    }
  }

  /// The first event after the last session of the member. A resume that fails again is not a new loss.
  private func loss(of memberID: String, agentID: String) throws -> (event: Int, time: Date)? {
    let row = try database.run(
      """
      SELECT sequence, time FROM events
      WHERE record_id = ?1 AND kind IN ('member.gone', 'member.start_failed')
        AND sequence > (SELECT coalesce(max(sequence), 0) FROM events
          WHERE record_id = ?2 AND kind IN ('agent.started', 'agent.resumed', 'agent.restarted'))
      ORDER BY sequence LIMIT 1
      """, [memberID, agentID]
    ).first
    guard let row, let event = Int(row[0]), let time = Double(row[1]) else { return nil }
    return (event, Date(timeIntervalSinceReferenceDate: time))
  }

  // MARK: - The return limit

  /// The open questions about one more return of this task, from the giver up.
  func returnQuestions(about taskID: String) throws -> [CoordinationMachine.Question] {
    try database.run(
      """
      SELECT q.id FROM questions q JOIN inbox_items i ON i.id = q.id
      WHERE q.task_id = ? AND q.state = 'open' AND json_extract(i.header, '$.question_kind') = ? ORDER BY q.rowid
      """, [taskID, MissionQuestionKind.returnLimit.rawValue]
    ).map { try question(id: $0[0]) }
  }

  func askAboutReturn(
    of item: AgentDispatchSnapshot, by giver: String, sender: String, reason: String?
  ) throws -> QuestionReceipt {
    guard let task = item.binding?.task, let above = try partyAbove(giver, isReport: true), above.receiver != giver
    else { throw TaskReviewFailure.limit }
    let id = item.record.id
    var question = InboxItem(
      id: UUID().uuidString, kind: .question, sender: sender, senderAgentID: giver, wake: true,
      task: .init(id: id, assignment: task.assignment, submission: task.number))
    question.missionID = above.missionID ?? task.mission
    question.questionKind = .returnLimit
    var lines = [
      "Task \(id) was returned \(task.returns) times, and its giver does not accept the last result. You decide.", "",
      "Why the giver wants to return it again:", reason ?? "It wants to move the task to a different pane.",
    ]
    for (index, answer) in (task.submissions ?? []).enumerated() {
      lines += ["", "Submission \(index + 1) (\(answer.outcome.rawValue)):", try readBody(answer.body)]
      if let name = answer.returnBody { lines += ["Returned:", try readBody(name)] }
    }
    return try openQuestion(question, from: giver, to: above.receiver, text: lines.joined(separator: "\n"))
  }

  /// The commands are not a part of the text, because the person answers in the app.
  func returnCommands(for questionID: String) throws -> String {
    guard let id = try database.run("SELECT task_id FROM questions WHERE id = ?", [questionID]).first?.first,
      let item = try dispatch(id: id), let task = item.binding?.task, let number = task.number
    else { return "" }
    let attempt = try latestGate(id, submission: number)?.attempt
    let version =
      "\(id) --assignment \(task.assignment) --submission \(number)"
      + (attempt.map { " --attempt \($0)" } ?? "")
    var lines = ["Read the task: prowl task read \(id) --json"]
    if case .completed(_, .succeeded, _, _, _) = item.record {
      lines.append("If the last result is correct: prowl task accept \(version)")
    }
    return
      (lines + [
        "To send it back one more time, pipe your reason to: prowl task return \(version) --reason -",
        "To stop the work: prowl task cancel \(version)",
        "To pass this decision up: prowl message --forward \(questionID)",
      ]).joined(separator: "\n")
  }

  /// Runs in the transaction of the decision. Each agent below the party that decided gets the answer.
  /// The questions above it stay open here, and the decision then withdraws them.
  func answerReturnQuestions(
    about taskID: String, _ answer: ReturnAnswer, name: String, actor: String
  ) throws -> [TaskNotice] {
    let receiver = answer.agentID ?? Self.personID
    let questions = try returnQuestions(about: taskID)
    guard let last = questions.firstIndex(where: { $0.receiver == receiver }) else { return [] }
    return try questions[...last].map { question in
      var item = InboxItem(
        id: UUID().uuidString, kind: .reply, sender: answer.sender, senderAgentID: answer.agentID, wake: true)
      item.question = .init(id: question.id, state: .answered, parentID: question.parentID)
      try database.run(
        "UPDATE questions SET state = 'answered', reply_id = ? WHERE id = ? AND state = 'open'", [item.id, question.id])
      try requireChange()
      try event("question.answered", id: question.id, actor: actor)
      try insertInbox(item, for: question.asker, name: name, actor: actor)
      return TaskNotice(recipient: question.asker, item: item, body: answer.text)
    }
  }

  /// Who gets a question that `agentID` passes on. Nil when the agent has no place in the tree of Missions.
  func partyAbove(_ agentID: String, isReport: Bool) throws -> (receiver: String, missionID: String?)? {
    if let member = try missionMember(agentID: agentID), let mission = try mission(id: member.missionID),
      mission.state != .closed
    {
      if member.isLead { return (Self.receiverID(mission.parent), mission.id) }
      // Only the lead speaks for the Mission.
      return try missionMembers(of: mission.id).first(where: \.isLead)?.agentID.map { ($0, mission.id) }
    }
    // A coordinator is the root of a tree. Its other questions follow the tasks, as they do with no Mission.
    return isReport ? (Self.personID, nil) : nil
  }

  private func reportingLead(at pane: UUID) throws -> (agentID: String, mission: MissionRecord) {
    guard let agentID = inboxOwner(at: pane), let member = try missionMember(agentID: agentID), member.isLead,
      let mission = try mission(id: member.missionID), mission.state != .closed
    else { throw MissionReportFailure.notLead }
    return (agentID, mission)
  }

  /// The lead of an open Mission, or a coordinator.
  func canAskPerson(at pane: UUID) throws -> Bool {
    do {
      _ = try askingParty(at: pane)
      return true
    } catch MissionReportFailure.noAsker {
      return false
    }
  }

  private func askingParty(at pane: UUID) throws -> (agentID: String, mission: MissionRecord?) {
    if case .coordinator = try missionPane(at: pane), let agentID = inboxOwner(at: pane) {
      // Its pane is open, so only a Remove takes away the row.
      guard try asker(agentID: agentID)?.hasRow != false else { throw MissionReportFailure.removedCoordinator }
      return (agentID, nil)
    }
    do {
      return try reportingLead(at: pane)
    } catch MissionReportFailure.notLead {
      throw MissionReportFailure.noAsker
    }
  }

  private func onlyTask(heldBy agentID: String) throws -> String? {
    let rows = try database.run(
      """
      SELECT id FROM dispatches WHERE state = 'pending' AND json_extract(binding, '$.agent_id') = ?
        AND json_extract(binding, '$.task') IS NOT NULL LIMIT 2
      """, [agentID])
    return rows.count == 1 ? rows[0][0] : nil
  }

  static func receiverID(_ parent: MissionParent) -> String {
    switch parent {
    case .person: personID
    case .agent(let id): id
    }
  }
}
