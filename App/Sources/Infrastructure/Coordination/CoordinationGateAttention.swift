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

  /// Each entry into the state has its own notice, so a Retry that changes nothing makes no new item.
  func gatesForThePerson() throws -> [NeedsYouItem] {
    try gatesWithAttention().compactMap { gate in
      guard let id = try attentionID(gate), let run = try gate.run.flatMap(workflowRun(id:)),
        run.state == "needs_attention",
        let row = try database.run(
          "SELECT time FROM events WHERE kind = 'inbox.queued' AND record_id = ?", [id]
        ).first
      else { return nil }
      guard let time = Double(row[0]) else { throw Failure.invalidRecord }
      let attention = run.status.attention
      var item = NeedsYouItem(
        id: id, kind: .gate(gate.workflow, isPrompt: attention?.isPrompt == true),
        time: Date(timeIntervalSinceReferenceDate: time), missionID: gate.mission, agentID: gate.member, task: nil,
        text: Self.gateAttentionForThePerson(run))
      item.surfaceID = try attention?.role.flatMap { try pane(of: $0, in: run, mission: gate.mission) }
      return item
    }
  }

  /// The newest pane of the role, open or closed. A Retry can leave an older one open, and nobody works there.
  private func pane(of role: String, in run: WorkflowHistoryIndex, mission: String) throws -> UUID? {
    let launched = try database.run(
      """
      SELECT detail, surface_id FROM mission_panes
      WHERE mission_id = ? AND member_id = '' AND surface_id != '' ORDER BY rowid DESC
      """, [mission]
    ).first { row in MissionWorkflowPane(detail: row[0]).map { $0.runID == run.id && $0.role == role } == true }
    // Prowl did not start the role, for example when it is the member itself. Such a role keeps its pane.
    return launched.map { UUID(uuidString: $0[1]) } ?? run.participants[role]?.first
  }

  private static func gateAttentionForThePerson(_ run: WorkflowHistoryIndex) -> String {
    let check = String(localized: "Check the workflow in its panel.")
    guard let attention = run.status.attention else { return check }
    if attention.actions.contains(.retry) {
      return attention.message + " "
        + String(localized: "Resolve the issue, then choose Retry in the workflow panel.")
    }
    return attention.isPrompt ? attention.message : attention.message + " " + check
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
