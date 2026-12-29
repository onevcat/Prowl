import Foundation
import ProwlCLIShared

extension CoordinationStore {
  /// Retry from the live session. A resume or cancellation can already have won in the reducer
  /// while its ordered persistence effect is still behind the failed write.
  func retryGateProgress(current: (UUID) -> WorkflowHistoryIndex?) -> Bool {
    for (id, status) in pendingGateProgress {
      guard let row = current(id), row.status == status else {
        pendingGateProgress[id] = nil
        continue
      }
      do {
        guard try gateForRun(id)?.state == .running else {
          pendingGateProgress[id] = nil
          continue
        }
        try saveWorkflowRun(row)
      } catch {
        ProwlLogger("GateRecovery").warning("Could not save gate progress.", error: error)
      }
    }
    return pendingGateProgress.isEmpty
  }

  /// A running gate borrows its notice slot until the workflow resumes or the final notice replaces it.
  func withGateAttention(_ run: WorkflowHistoryIndex, commit: () throws -> Void) throws {
    do {
      if let gate = try gateForRun(run.id), gate.state == .running {
        try saveGateProgress(run, gate: gate, commit: commit)
        pendingGateProgress[run.id] = nil
        return
      }
    } catch {
      // Terminal saves have their own retry after the executor releases the run.
      if run.finishedAt == nil, pendingGateProgress.updateValue(run.status, forKey: run.id) == nil {
        gatesChanged()
      }
      throw error
    }
    try database.transaction { try commit() }
  }

  private func saveGateProgress(
    _ run: WorkflowHistoryIndex, gate: GateAttempt, commit: () throws -> Void
  ) throws {
    guard run.state == "needs_attention" else {
      try database.transaction {
        try clearGateAttention(gate)
        try commit()
      }
      return
    }
    guard try attentionID(gate) == nil else { return try database.transaction { try commit() } }
    let item = InboxItem(
      id: UUID().uuidString, kind: .message, sender: "Prowl", senderAgentID: gate.member, wake: true,
      task: .init(id: gate.task, assignment: gate.assignment, submission: gate.submission))
    let body =
      "Gate \(gate.workflow) on task \(gate.task), attempt \(gate.attempt) needs attention. "
      + Self.gateAttention(run) + " Check the current state with prowl task read \(gate.task)."
    try writeBody(body) { name in
      try commit()
      try database.run(
        "UPDATE gate_attempts SET notice = ? WHERE task = ? AND submission = ? AND attempt = ?", [item.id] + gate.key)
      try insertInbox(item, for: gate.giver, name: name, actor: Self.actor)
    }
    offerQuestion(.init(recipient: gate.giver, item: item, body: body))
  }

  private func attentionID(_ gate: GateAttempt) throws -> String? {
    try database.run(
      "SELECT notice FROM gate_attempts WHERE task = ? AND submission = ? AND attempt = ? AND notice != ''",
      gate.key
    ).first?.first
  }

  func clearGateAttention(_ gate: GateAttempt) throws {
    guard let id = try attentionID(gate) else { return }
    if let (item, _) = try inboxEntry(id: id, for: gate.giver),
      let read = CoordinationMachine.advance(item, to: .read)
    {
      try saveInboxState(read, actor: Self.actor)
    }
    try database.run("UPDATE gate_attempts SET notice = '' WHERE notice = ?", [id])
  }

  func waitingGateReports(_ mission: String) throws -> Int {
    let rows = try database.run(
      """
      SELECT g.giver, g.notice FROM gate_attempts g JOIN inbox_items i ON i.id = g.notice
      WHERE g.mission = ? AND json_extract(i.header, '$.state') = 'queued'
      """, [mission])
    let ids = Set(rows.map { $0[1] })
    return try Set(rows.map { $0[0] }).reduce(0) { count, giver in
      try count + unreadInbox(for: giver, forDelivery: true).count { ids.contains($0.id) }
    }
  }
}
