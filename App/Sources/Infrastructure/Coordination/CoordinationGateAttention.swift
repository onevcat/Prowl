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
    let replacing = try attentionID(gate) != nil
    if replacing, let previous = try workflowRun(id: run.id), Self.sameAttention(previous, run) {
      return try database.transaction { try commit() }
    }
    let item = InboxItem(
      id: UUID().uuidString, kind: .message, sender: "Prowl", senderAgentID: gate.member, wake: false,
      task: .init(id: gate.task, assignment: gate.assignment, submission: gate.submission))
    let body =
      "Gate \(gate.workflow) on task \(gate.task), attempt \(gate.attempt) needs attention. "
      + Self.gateAttention(run) + " Check the current state with prowl task read \(gate.task)."
    try writeBody(body) { name in
      if replacing { try clearGateAttention(gate) }
      try commit()
      try database.run(
        "UPDATE gate_attempts SET notice = ? WHERE task = ? AND submission = ? AND attempt = ?", [item.id] + gate.key)
      try insertInbox(item, for: gate.giver, name: name, actor: Self.actor)
    }
    offerQuestion(.init(recipient: gate.giver, item: item, body: body))
  }

  // A permission prompt can be reported by both the hook and the detector. A failed
  // turn can follow it without an intervening working observation.
  private static func sameAttention(_ previous: WorkflowHistoryIndex, _ current: WorkflowHistoryIndex) -> Bool {
    guard let old = previous.status.attention, let new = current.status.attention else {
      return previous.status == current.status
    }
    guard old.ordinal == new.ordinal, old.step == new.step else { return false }
    let prompt = [WorkflowAttentionReason.needsInput.code, WorkflowAttentionReason.blocked.code]
    return old.reason == new.reason || (prompt.contains(old.reason) && prompt.contains(new.reason))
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
}
