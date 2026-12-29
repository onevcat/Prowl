import Foundation
import ProwlCLIShared

extension CoordinationMachine {
  /// Reading a queued item is legal. A late Enter confirmation must never undo a read.
  static func advance(_ item: InboxItem, to state: InboxItem.State) -> InboxItem? {
    switch (item.state, state) {
    case (.queued, .delivered), (.queued, .read), (.delivered, .read):
      var next = item
      next.state = state
      return next
    default:
      return nil
    }
  }
}

extension CoordinationStore {
  func enqueueInbox(_ item: InboxItem, for agentID: String, body: String) throws {
    try writeBody(body) { name in try insertInbox(item, for: agentID, name: name, actor: Self.actor) }
  }

  func insertInbox(_ item: InboxItem, for agentID: String, name: String, actor: String) throws {
    guard item.state == .queued, !agentID.isEmpty, !item.id.isEmpty else { throw Failure.invalidRecord }
    guard let header = String(data: try JSONEncoder().encode(item), encoding: .utf8) else {
      throw Failure.invalidRecord
    }
    try database.run(
      "INSERT INTO inbox_items(id, agent_id, header, body) VALUES (?, ?, ?, ?)",
      [item.id, agentID, header, name])
    try event("inbox.queued", id: item.id, actor: actor)
  }

  /// Retire the old pointers when the member comes back. A later exit must not revive the first absence.
  /// Keep the original entry for a reader that already has its ID. This is not a read by that agent.
  func retireAbsenceNotices(of agentID: String) throws {
    try database.run(
      """
      UPDATE inbox_items SET header = json_set(header, '$.historical', json('true'))
      WHERE json_extract(header, '$.kind') = 'member_gone' AND json_extract(header, '$.sender_agent_id') = ?
        AND json_extract(header, '$.state') != 'read' AND json_extract(header, '$.historical') IS NULL
      """, [agentID])
  }

  func retirePauseNotice(of mission: String) throws {
    try database.run(
      """
      UPDATE inbox_items SET header = json_set(header, '$.historical', json('true'))
      WHERE json_extract(header, '$.kind') = 'mission_paused' AND json_extract(header, '$.mission') = ?
        AND json_extract(header, '$.historical') IS NULL
      """, [mission])
  }

  func endPermissionNotice(id: String, pendingWrites: CoordinationPendingWrites) {
    retiringPermissionNotices.insert(id)
    pendingWrites.save(id: "end:" + id, onFailure: "Could not retire a permission request.", retry: .afterAnyFailure) {
      try self.retirePermissionNotice(id: id)
      self.retiringPermissionNotices.remove(id)
    }
  }

  /// End one prompt, or all the prompts of the previous app process. No pane survives a quit.
  func retirePermissionNotice(id: String? = nil) throws {
    try database.run(
      """
      UPDATE inbox_items SET header = json_set(header, '$.historical', json('true'))
      WHERE \(id == nil ? "" : "id = ? AND ")json_valid(header) AND json_extract(header, '$.kind') = 'member_blocked'
        AND json_extract(header, '$.historical') IS NULL
      """, id.map { [$0] } ?? [])
  }

  func notifyLeadOfPermission(at pane: UUID, id: String) throws {
    let mission: String
    let name: String
    let sender: String?
    switch try missionPane(at: pane) {
    case .member(let member) where member.pane == pane && member.state == .live && !member.isLead:
      (mission, name, sender) = (member.missionID, member.name, member.agentID)
    case .other(let id, _):
      guard let role = try missionWorkflowPanes(of: id).first(where: { $0.surfaceID == pane }) else { return }
      // The gate owns the notice even when the pane reports the prompt before the workflow does.
      guard try gateForRun(role.pane.runID)?.state != .running else { return }
      (mission, name, sender) = (id, "Workflow role “\(role.pane.role)”", nil)
    default: return
    }
    guard let lead = try missionMembers(of: mission).first(where: \.isLead)?.agentID else { return }
    var item = InboxItem(id: id, kind: .memberBlocked, sender: "Prowl", senderAgentID: sender, wake: false)
    item.missionID = mission
    let text = "\(name) needs permission. Only the person can answer in that pane. Other work can continue."
    try send([TaskNotice(recipient: lead, item: item, body: text)], actor: "app")
  }

  // Project the status at query time. A notice remains in the inbox after its task changes.
  private static let historicalSubmission = """
    (json_extract(header, '$.kind') IN ('submission', 'reminder')
      OR (json_extract(header, '$.kind') = 'question' AND EXISTS (
        SELECT 1 FROM gate_attempts WHERE notice = inbox_items.id)))
      AND json_extract(header, '$.task.submission') IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM dispatches WHERE id = json_extract(inbox_items.header, '$.task.id')
        AND state = 'completed' AND json_extract(binding, '$.task.decision') IS NULL
        AND json_extract(binding, '$.task.assignment') = json_extract(inbox_items.header, '$.task.assignment')
        AND json_array_length(binding, '$.task.submissions') = json_extract(inbox_items.header, '$.task.submission'))
    """

  private func inboxItem(_ row: [String]) throws -> InboxItem {
    var item = try JSONDecoder().decode(InboxItem.self, from: Data(row[0].utf8))
    if row[1] == "1" || retiringPermissionNotices.contains(item.id) { item.historical = true }
    return item
  }

  /// An obsolete submission or report stays readable, but must never wake its reader. A reminder
  /// is obsolete when its obligation ends or starts the rule again.
  func unreadInbox(for agentID: String, forDelivery: Bool = false) throws -> [InboxItem] {
    let checked = forDelivery ? "('submission', 'no_action', 'reminder')" : "('reminder')"
    func isCurrent(_ version: String) -> String {
      """
      (json_extract(header, '$.\(version).id') IS NULL OR EXISTS (SELECT 1 FROM dispatches
        WHERE id = json_extract(inbox_items.header, '$.\(version).id')
          AND state = iif(json_extract(inbox_items.header, '$.\(version).submission') IS NULL, 'pending', 'completed')
          AND json_extract(binding, '$.task.assignment') = json_extract(inbox_items.header, '$.\(version).assignment')
          AND json_extract(binding, '$.task.decision') IS NULL))
      """
    }
    return try database.run(
      """
      SELECT header, \(forDelivery ? "0" : Self.historicalSubmission) FROM inbox_items
      WHERE agent_id = ? AND json_extract(header, '$.state') != 'read'
        AND json_extract(header, '$.historical') IS NULL
        AND (json_extract(header, '$.kind') NOT IN ('question', 'reminder')
          OR json_extract(header, '$.question.id') IS NULL
          OR EXISTS (SELECT 1 FROM questions
            WHERE id = json_extract(inbox_items.header, '$.question.id') AND state = 'open'))
        AND (json_extract(header, '$.kind') != 'question'
          OR NOT EXISTS (SELECT 1 FROM nudges WHERE record_id = inbox_items.id))
        AND (json_extract(header, '$.kind') != 'reminder'
          OR EXISTS (SELECT 1 FROM nudges WHERE item_id = inbox_items.id))
        AND (\(forDelivery ? "0" : "1") OR json_extract(header, '$.kind') != 'submission'
          OR inbox_items.id = COALESCE((
            SELECT g.notice FROM gate_attempts g WHERE g.task = json_extract(inbox_items.header, '$.task.id')
              AND g.submission = json_extract(inbox_items.header, '$.task.submission')
            ORDER BY g.position DESC LIMIT 1), inbox_items.id))
        AND (json_extract(header, '$.kind') NOT IN \(checked)
          OR \(isCurrent("task")) AND \(isCurrent("undecided")))
      ORDER BY rowid
      """, [agentID]
    ).compactMap { row in
      let item = try inboxItem(row)
      return item.kind == .memberBlocked && item.historical == true ? nil : item
    }
  }

  func readInbox(id: String, for agentID: String) throws -> InboxReadPayload? {
    guard let (item, name) = try inboxEntry(id: id, for: agentID) else { return nil }
    // A missing file must leave the item unread.
    var body =
      [.withdrawal, .noAnswer, .resultVoid, .missionClosed, .missionReassigned, .missionPaused].contains(item.kind)
      ? "" : try readBody(name)
    if item.historical == true {
      body = try historicalBody(item)
    } else if item.kind == .missionPaused, let id = item.missionID, let mission = try mission(id: id) {
      body = "Prowl automatically paused “\(mission.name)” (\(id)). Only the person can resume it in the app."
    }
    if item.historical != true, let version = item.task, let submission = version.submission,
      item.kind == .submission || item.kind == .question,
      let gate = try latestGate(version.id, submission: submission),
      try item.kind == .submission || isGateQuestion(item.id)
    {
      if gate.isOpen {
        body = try gateStatus(gate).description + " Wait for the gate to finish."
      } else if let row = try database.run(
        """
        SELECT body FROM inbox_items WHERE id = (
          SELECT notice FROM gate_attempts WHERE task = ? AND submission = ? AND attempt = ?)
        """, gate.key
      ).first {
        body = try readBody(row[0])
      }
    }
    var current = item
    if item.kind == .question || item.kind == .reminder, let receipt = item.question {
      current.question = try question(id: receipt.id).receipt
      if current.questionKind == .returnLimit, current.question?.state == .open {
        body += "\n\n" + (try returnCommands(for: receipt.id))
      }
    }
    let read = try advanceInbox(current, to: .read, actor: Self.actor)
    return InboxReadPayload(item: read, body: body)
  }

  private func isGateQuestion(_ id: String) throws -> Bool {
    try database.run("SELECT 1 FROM gate_attempts WHERE notice = ?", [id]).first != nil
  }

  private func historicalBody(_ item: InboxItem) throws -> String {
    if item.kind == .missionPaused { return "This automatic pause notice is no longer current." }
    if item.kind == .memberBlocked { return "This permission request is no longer active." }
    if item.kind == .memberGone { return "The member returned after this notice. Check the current Mission status." }
    if item.kind == .missionAdopted || item.kind == .missionReassigned {
      return "The Mission got a new parent again after this notice. Check the current Mission status."
    }
    let note = "Historical submission. No decision required for this version."
    guard let version = item.task, let number = version.submission, number > 0,
      let binding = try database.run("SELECT binding FROM dispatches WHERE id = ?", [version.id]).first?.first,
      let answers = try JSONDecoder().decode(AgentDispatchBinding.self, from: Data(binding.utf8)).task?.submissions,
      number <= answers.count, answers[number - 1].assignment == version.assignment
    else { return note }
    let answer = answers[number - 1]
    return "\(note)\n\nWorker summary (\(answer.outcome.rawValue), historical):\n\(try readBody(answer.body))"
  }

  func markInboxDelivered(id: String, for agentID: String) throws {
    guard let (item, _) = try inboxEntry(id: id, for: agentID) else { throw Failure.invalidRecord }
    _ = try advanceInbox(item, to: .delivered, actor: "app")
  }

  func inboxEntry(id: String, for agentID: String) throws -> (InboxItem, String)? {
    guard
      let row = try database.run(
        "SELECT header, \(Self.historicalSubmission), body FROM inbox_items WHERE id = ? AND agent_id = ?",
        [id, agentID]
      ).first
    else { return nil }
    let item = try inboxItem(row)
    guard item.id == id else { throw Failure.invalidRecord }
    return (item, row[2])
  }

  private func advanceInbox(_ item: InboxItem, to state: InboxItem.State, actor: String) throws -> InboxItem {
    guard let next = CoordinationMachine.advance(item, to: state) else { return item }
    try database.transaction { try saveInboxState(next, actor: actor) }
    return next
  }

  func saveInboxState(_ item: InboxItem, actor: String) throws {
    let state = item.state
    try database.run(
      "UPDATE inbox_items SET header = json_set(header, '$.state', ?) WHERE id = ?", [state.rawValue, item.id])
    try requireChange()
    try event("inbox.\(state.rawValue)", id: item.id, actor: actor)
  }
}
