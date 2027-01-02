import Foundation
import ProwlCLIShared

/// What an agent owes to a different party when its turn ends.
nonisolated struct Obligation: Equatable {
  enum Kind: String {
    case question
    /// A task that the agent holds.
    case held
    /// A submission that waits for the decision of the agent.
    case submission
  }

  enum Step {
    case nudge
    /// The agent got its nudge and ended one more turn.
    case report
    case reportFailure
    /// The rule starts again.
    case clear
    case clearFailure
  }

  struct Progress: Equatable {
    var nudge: String?
    var isReported = false
    /// The party above knows that the runtime stopped a turn. A finished turn ends this state.
    var hasFailed = false
  }

  let kind: Kind
  /// The ID of the question or of the task.
  let record: String
  /// A new assignment or submission is a new obligation.
  let version: String
  /// A linked thing of a different party is open.
  let isExcused: Bool
  let progress: Progress?
  /// The agent received or read its nudge.
  let hasNudge: Bool

  func step(after end: AgentTurnEnd, hasNudge: Bool) -> Step? {
    switch end {
    case .interrupted: return nil
    // No turn ended, so nothing counts. But nothing else can wake an agent that has work.
    case .settled: return kind != .question && !isExcused && progress?.nudge == nil ? .nudge : nil
    case .failed:
      return kind == .held && !isExcused && progress?.hasFailed != true ? .reportFailure : nil
    case .finished:
      if isExcused { return progress == nil ? nil : .clear }
      guard let progress, progress.nudge != nil else { return .nudge }
      if hasNudge, !progress.isReported { return .report }
      return progress.hasFailed ? .clearFailure : nil
    }
  }
}

extension CoordinationStore {
  /// The one rule for the tasks that Prowl follows: the giver asked for notices (`--notify`).
  /// Any task can still excuse a different one.
  static let followsTask = "json_extract(d.binding, '$.task.notify') = 1"

  private static let holder = "COALESCE(json_extract(d.binding, '$.agent_id'), '')"

  /// `agent` ended a turn. Each of its obligations moves one step or stays excused.
  /// `counts` is false while a line is on its way to the agent. `waiting` has the items that the
  /// agent did not see. The runtime starts one more turn for them, so only a question that is
  /// not one of them moves. An excuse is valid at each end of a turn.
  /// `isSubmitted` names items that the agent has, although their delivery is not committed yet.
  /// `save` runs one obligation, now or after a lock. Each one stands alone: a missing body must
  /// not block a different obligation.
  func turnEnded(
    for agent: String, _ end: AgentTurnEnd = .finished, hasBackgroundWork: Bool = false,
    counts: Bool = true, except waiting: Set<String> = [], isSubmitted: (String) -> Bool = { _ in false },
    save: (_ id: String, _ write: @escaping () throws -> Void) throws -> Void = { try $1() }
  ) throws {
    guard end != .interrupted else { return }
    var firstFailure: (any Error)?
    let questions = try waiting.compactMap { try inboxEntry(id: $0, for: agent)?.0.question }
    let unseen = Set(questions.flatMap { [$0.id, $0.parentID] })
    for obligation in try obligations(of: agent, hasBackgroundWork: hasBackgroundWork) {
      let hasNudge = obligation.hasNudge || obligation.progress?.nudge.map(isSubmitted) == true
      let isSeen = waiting.isEmpty || obligation.kind == .question && !unseen.contains(obligation.record)
      guard let step = obligation.step(after: end, hasNudge: hasNudge), step == .clear || counts && isSeen
      else { continue }
      do {
        // A turn for a sibling is not an opportunity to act on a paused child's report.
        guard try !holdsObligation(obligation, for: agent) else { continue }
        try save(obligation.record) {
          // The obligation can change while this write waits for a lock.
          let all = try self.obligations(of: agent, hasBackgroundWork: hasBackgroundWork)
          let current = all.first { $0.record == obligation.record && $0.version == obligation.version }
          guard let current, current.progress == obligation.progress,
            try !self.holdsObligation(current, for: agent),
            current.step(after: end, hasNudge: current.hasNudge) == step
          else { return }
          // A failed commit must never publish a pointer.
          let excused = Set(all.filter(\.isExcused).map(\.record))
          if let notice = try self.advance(current, step, of: agent, excused: excused) { self.offerQuestion(notice) }
        }
      } catch {
        if firstFailure == nil { firstFailure = error }
      }
    }
    if let firstFailure { throw firstFailure }
  }

  func obligations(of agent: String, hasBackgroundWork: Bool) throws -> [Obligation] {
    // The agent asked a different one about the task and waits for the reply.
    let asked = """
      EXISTS (SELECT 1 FROM questions q WHERE q.task_id = d.id AND q.asker = ?1 AND q.state = 'open')
      """
    // The same, about a task that serves this one. The giver of that task holds this one, so one level is sufficient.
    let askedBelow = """
      EXISTS (
        SELECT 1 FROM questions q JOIN dispatches s ON s.id = q.task_id
        WHERE json_extract(s.binding, '$.task.serves') = d.id AND q.asker = ?1 AND q.state = 'open')
      """
    return try database.run(
      """
      WITH owed(kind, record, version, excused, position) AS (
        SELECT 'question', q.id, '', EXISTS (
          SELECT 1 FROM questions child
          WHERE child.parent_id != '' AND child.parent_id = q.id AND child.state = 'open'), q.rowid
        FROM questions q WHERE q.receiver = ?1 AND q.state = 'open'
        UNION ALL
        SELECT 'submission', d.id,
          json_extract(d.binding, '$.task.assignment') || '.' || json_array_length(d.binding, '$.task.submissions'),
          \(asked), d.rowid
        FROM dispatches d
        WHERE d.state = 'completed' AND json_extract(d.binding, '$.task.giverAgentID') = ?1
          AND json_extract(d.binding, '$.task.decision') IS NULL AND \(Self.followsTask)
          AND NOT EXISTS (
            SELECT 1 FROM gate_attempts g LEFT JOIN questions q ON q.id = g.notice
            WHERE g.task = d.id AND (g.state IN ('queued','running') OR q.state = 'open'))
        UNION ALL
        SELECT 'held', d.id, json_extract(d.binding, '$.task.assignment'),
          ?2 = '1' OR \(asked) OR \(askedBelow) OR EXISTS (
            SELECT 1 FROM gate_attempts g JOIN dispatches s ON s.id = g.task
            WHERE g.state IN ('queued','running') AND json_extract(s.binding, '$.task.serves') = d.id)
          OR EXISTS (
            SELECT 1 FROM dispatches s
            WHERE s.state = 'pending' AND json_extract(s.binding, '$.task.serves') = d.id
              AND COALESCE(json_extract(s.binding, '$.agent_id'), '') != ?1), d.rowid
        FROM dispatches d WHERE d.state = 'pending' AND \(Self.holder) = ?1 AND \(Self.followsTask)
      )
      SELECT owed.kind, owed.record, owed.version, owed.excused, n.record_id IS NOT NULL,
        COALESCE(n.item_id, ''), COALESCE(n.reported, 0), COALESCE(n.failed, 0),
        COALESCE(json_extract(i.header, '$.state') IN ('delivered', 'read'), 0)
      FROM owed
      LEFT JOIN nudges n ON n.record_id = owed.record AND n.version = owed.version
      LEFT JOIN inbox_items i ON i.id = n.item_id
      ORDER BY owed.kind = 'held', owed.kind, owed.position
      """, [agent, hasBackgroundWork ? "1" : "0"]
    ).map { row in
      guard let kind = Obligation.Kind(rawValue: row[0]) else { throw Failure.invalidRecord }
      return .init(
        kind: kind, record: row[1], version: row[2], isExcused: row[3] == "1",
        progress: row[4] == "1"
          ? .init(nudge: row[5].isEmpty ? nil : row[5], isReported: row[6] == "1", hasFailed: row[7] == "1") : nil,
        hasNudge: row[8] == "1")
    }
  }

  func clearNudge(_ record: String) throws {
    try database.run("DELETE FROM nudges WHERE record_id = ?", [record])
  }

  private func save(_ progress: Obligation.Progress, of obligation: Obligation) throws {
    try database.run(
      "INSERT OR REPLACE INTO nudges(record_id, version, item_id, reported, failed) VALUES (?, ?, ?, ?, ?)",
      [
        obligation.record, obligation.version, progress.nudge ?? "", progress.isReported ? "1" : "0",
        progress.hasFailed ? "1" : "0",
      ])
  }

  private func advance(
    _ obligation: Obligation, _ step: Obligation.Step, of agent: String, excused: Set<String>
  ) throws -> TaskNotice? {
    let id = obligation.record
    var progress = obligation.progress ?? .init()
    let event: String
    var notice: TaskNotice?
    switch step {
    case .clear:
      try clearNudge(id)
      return nil
    case .clearFailure:
      progress.hasFailed = false
      try save(progress, of: obligation)
      return nil
    case .nudge where obligation.kind == .question:
      return try remindQuestion(id) { try self.save(.init(nudge: $0), of: obligation) }
    case .report where obligation.kind == .question:
      return try expireQuestion(id)
    case .nudge:
      let reminder = try taskReminder(id, for: agent)
      progress = .init(nudge: reminder.item.id, isReported: progress.isReported)
      (event, notice) = ("task.nudged", reminder)
    case .report:
      progress.isReported = true
      progress.hasFailed = false
      (event, notice) = ("task.no_action", try taskReport(obligation, failed: false, holder: agent, excused: excused))
      // The person does not see which submission waits, so one notification for the brief is sufficient.
      if obligation.kind == .submission, notice?.recipient == Self.personID,
        let brief = notice?.item.task, try personKnows(brief)
      {
        notice = nil
      }
    case .reportFailure:
      progress.hasFailed = true
      (event, notice) = ("task.turn_failed", try taskReport(obligation, failed: true, holder: agent, excused: excused))
      if notice?.recipient == Self.personID {
        // The person sees the same notification for both reports, so it comes one time.
        if progress.isReported { notice = nil }
        progress.isReported = true
      }
    }
    func commit() throws {
      try save(progress, of: obligation)
      try self.event(event, id: id, actor: "app")
    }
    guard let notice else {
      // No agent above this one needs a report.
      try database.transaction(commit)
      return nil
    }
    try writeBody(notice.body) { name in
      try commit()
      try insertInbox(notice.item, for: notice.recipient, name: name, actor: "app")
    }
    return notice
  }

  /// The person got a report about this assignment of the brief, and its holder gave no work for it since then.
  private func personKnows(_ brief: InboxItem.TaskVersion) throws -> Bool {
    try !database.run(
      """
      SELECT 1 FROM inbox_items i JOIN events e ON e.record_id = i.id AND e.kind = 'inbox.queued'
      WHERE i.agent_id = ?1 AND json_extract(i.header, '$.kind') = 'no_action'
        AND json_extract(i.header, '$.task.id') = ?2
        AND json_extract(i.header, '$.task.assignment') = CAST(?3 AS INTEGER)
        AND CAST(e.time AS REAL) > (
          SELECT coalesce(max(coalesce(json_extract(d.binding, '$.task.assignedAt'), CAST(d.created AS REAL))), 0)
          FROM dispatches d WHERE json_extract(d.binding, '$.task.serves') = ?2)
      LIMIT 1
      """, [Self.personID, brief.id, String(brief.assignment)]
    ).isEmpty
  }

  private func taskReminder(_ id: String, for agent: String) throws -> TaskNotice {
    guard let snapshot = try dispatch(id: id), let task = snapshot.binding?.task else { throw Failure.invalidRecord }
    let item = InboxItem(
      id: UUID().uuidString, kind: .reminder, sender: "Prowl", wake: true,
      task: .init(id: id, assignment: task.assignment, submission: task.number))
    guard case .completed(_, _, let summary, _, _) = snapshot.record else {
      return TaskNotice(
        recipient: agent, item: item, body: NudgeText.held(id: id, task: task))
    }
    guard let answer = task.current, let number = task.number else { throw Failure.invalidRecord }
    let gate = try latestGate(id, submission: number).map { try gatePayload($0) }
    let submission = TaskChange.submissionBody(
      id: id, submission: number, returns: task.returns, answer: answer, summary: summary,
      gate: gate, briefWorktree: snapshot.binding?.briefWorktree)
    return TaskNotice(
      recipient: agent, item: item,
      body: NudgeText.undecided + "\n" + (gate.map { $0.description + "\n" } ?? "") + submission)
  }

  /// The party above a held task is its giver. A submission has one only when it serves a task
  /// that `holder` still holds: then this is the giver of that task, and the notice names it. If
  /// that task is not excused, it makes its own report, and one report is sufficient.
  private func taskReport(
    _ obligation: Obligation, failed: Bool, holder: String, excused: Set<String>
  ) throws -> TaskNotice? {
    let task =
      obligation.kind == .held
      ? "?1" : "(SELECT json_extract(binding, '$.task.serves') FROM dispatches WHERE id = ?1)"
    guard
      let row = try database.run(
        """
        SELECT d.id, json_extract(d.binding, '$.task.assignment'), json_extract(d.binding, '$.surfaceID'),
          coalesce(json_extract(d.binding, '$.task.giverAgentID'), ?3),
          coalesce(json_extract(d.binding, '$.task.isBrief'), 0),
          json_extract(d.binding, '$.task.mission') IS NOT NULL
        FROM dispatches d
        WHERE d.id = \(task) AND d.state = 'pending' AND \(Self.holder) = ?2 AND \(Self.followsTask)
          AND (json_extract(d.binding, '$.task.giverAgentID') IS NOT NULL
            OR json_extract(d.binding, '$.task.giver') = ?4)
        """, [obligation.record, holder, Self.personID, TaskParty.person.stored]
      ).first
    else { return nil }
    guard obligation.kind == .held || excused.contains(row[0]) else { return nil }
    guard let assignment = Int(row[1]) else { throw Failure.invalidRecord }
    var item = InboxItem(
      id: UUID().uuidString, kind: .noAction, sender: "Prowl", senderAgentID: holder, wake: true,
      task: .init(id: row[0], assignment: assignment, submission: nil))
    if obligation.kind == .submission {
      guard let task = try dispatch(id: obligation.record)?.binding?.task else { throw Failure.invalidRecord }
      item.undecided = .init(id: obligation.record, assignment: task.assignment, submission: task.number)
    }
    let cause: NudgeText.Cause =
      if failed { .runtimeError } else if obligation.kind == .held { .noResult } else { .undecided(obligation.record) }
    // A brief stays with the lead of its Mission.
    let receiver: String? = row[4] == "1" ? nil : row[5] == "1" ? "<member>" : "<pane>"
    return TaskNotice(
      recipient: row[3], item: item,
      body: NudgeText.report(cause, id: row[0], assignment: assignment, pane: row[2], receiver: receiver))
  }
}

nonisolated private enum NudgeText {
  enum Cause {
    case noResult
    case undecided(String)
    case runtimeError
  }

  static let undecided = "You ended your turn, and this submission still waits for your decision."

  static func held(id: String, task: AgentDispatchBinding.Assignment) -> String {
    """
    You ended your turn, and you still hold task \(id). Read it with prowl task read \(id).
    \(AgentDispatchPrompt.answer(id: id, task: task))
    To wait for help, ask about the task with prowl message <pane> --ask --task \(id) --text -
    """
  }

  static func report(_ cause: Cause, id: String, assignment: Int, pane: String, receiver: String?) -> String {
    let reason =
      switch cause {
      case .noResult: "Its holder got a reminder and ended one more turn with no result."
      case .undecided(let submission):
        "Its holder got a reminder and ended one more turn with no decision on the submission of task \(submission)."
      case .runtimeError: "The runtime of its holder ended a turn with an error, for example a usage limit."
      }
    let choice =
      receiver.map {
        """
        Then send it a message, give the task to a different agent, or cancel the task:
        prowl task move \(id) --assignment \(assignment) --to \($0)
        """
      } ?? "Then send it a message, or cancel the brief:"
    return """
      Task \(id) is still open. \(reason)
      Look at the holder: prowl read --pane \(pane)
      \(choice)
      prowl task cancel \(id) --assignment \(assignment)
      """
  }
}
