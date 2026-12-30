import Foundation
import ProwlCLIShared

/// The JSON `body` of a `workflow_runs` row: what the history list shows, and why the run waits.
nonisolated private struct WorkflowRunBody: Codable {
  let name: String
  let worktreeID: String
  let root: String
  let sourcePaneID: UUID?
  let participants: [String: [UUID]]
  let sessions: [String: [String]]
  let step: String?
  let dependent: String?
  let attention: WorkflowRunRecord.Attention?
  let activeStep: String?
  let waitingFor: String?

  enum CodingKeys: String, CodingKey {
    case name
    case worktreeID = "worktree_id"
    case root
    case sourcePaneID = "source_pane_id"
    case participants
    case sessions
    case step
    case dependent
    case attention
    case activeStep = "active_step"
    case waitingFor = "waiting_for"
  }
}

/// The index and the state of workflow runs (docs-ai 103.016). Run content stays in files.
extension CoordinationStore {
  /// V1 has no resume. Only the owner of the store gets here, so no other process has these runs.
  func interruptWorkflowRuns() throws -> [UUID] {
    let active = "state IN ('running', 'needs_attention')"
    let rows = try database.run("SELECT id FROM workflow_runs WHERE \(active) ORDER BY rowid")
    guard !rows.isEmpty else { return [] }
    let time = Date()
    let value = String(time.timeIntervalSinceReferenceDate)
    try database.transaction {
      try database.run(
        "UPDATE workflow_runs SET state = 'interrupted', changed = ?, finished = ? WHERE \(active)", [value, value])
      for row in rows {
        try event("run.interrupted", id: row[0], actor: "app.restart", at: time)
      }
    }
    return rows.compactMap { UUID(uuidString: $0[0]) }
  }

  /// Adds or replaces the row of a run. Only a new state is an event.
  func saveWorkflowRun(_ run: WorkflowHistoryIndex, gate: GateAttempt? = nil) throws {
    let body = WorkflowRunBody(
      name: run.name, worktreeID: run.worktreeID, root: run.root, sourcePaneID: run.sourcePaneID,
      participants: run.participants, sessions: run.sessions, step: run.status.step,
      dependent: run.status.dependent, attention: run.status.attention,
      activeStep: run.activeStep, waitingFor: run.waitingFor)
    guard let text = String(data: try JSONEncoder().encode(body), encoding: .utf8) else {
      throw Failure.invalidRecord
    }
    let id = run.id.uuidString
    func value(_ date: Date) -> String { String(date.timeIntervalSinceReferenceDate) }
    try withGateAttention(run) {
      if let gate { try beginGate(gate, run: run.id) }
      let previous = try database.run("SELECT state, changed FROM workflow_runs WHERE id = ?", [id]).first
      try database.run(
        """
        INSERT INTO workflow_runs(id, created, changed, state, finished, directory, body)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET changed = excluded.changed, state = excluded.state,
          finished = excluded.finished, body = excluded.body
        """,
        [
          id, value(run.startedAt), value(run.updatedAt), run.state, run.finishedAt.map(value) ?? "",
          run.directory, text,
        ])
      if previous != [run.state, value(run.updatedAt)] {
        var panes = Set(run.participants.values.joined())
        if let source = run.sourcePaneID { panes.insert(source) }
        for mission in try Set(panes.compactMap { try activityMission(at: $0) }) {
          try recordMissionActivity(in: mission)
        }
      }
      if previous?.first != run.state {
        try event("run.\(run.state)", id: id, actor: Self.actor, at: run.updatedAt)
      }
    }
  }

  func workflowRuns() throws -> [WorkflowHistoryIndex] {
    try workflowRuns(where: "1", [])
  }

  func workflowRun(id: UUID) throws -> WorkflowHistoryIndex? {
    try workflowRuns(where: "id = ?", [id.uuidString]).first
  }

  func deleteWorkflowRuns(_ ids: [UUID]) throws {
    guard !ids.isEmpty else { return }
    try database.transaction {
      for id in ids {
        if try gateForRun(id)?.isOpen == true { throw WorkflowHistoryError.protectedRun }
        let removed = try database.run("DELETE FROM workflow_runs WHERE id = ? RETURNING id", [id.uuidString])
        if !removed.isEmpty { try event("run.deleted", id: id.uuidString, actor: Self.actor) }
      }
    }
  }

  private func workflowRuns(where condition: String, _ values: [String]) throws -> [WorkflowHistoryIndex] {
    try database.run(
      """
      SELECT id, created, changed, state, finished, directory, body FROM workflow_runs
      WHERE \(condition) ORDER BY rowid
      """, values
    ).map { row in
      guard let id = UUID(uuidString: row[0]), let created = Double(row[1]), let changed = Double(row[2]) else {
        throw Failure.invalidRecord
      }
      let body = try JSONDecoder().decode(WorkflowRunBody.self, from: Data(row[6].utf8))
      // The restart changes only the state column, so the body still has the status before it.
      let last = WorkflowInterruption(
        state: body.attention == nil ? "running" : "needs_attention", step: body.step ?? body.activeStep,
        waitingFor: body.waitingFor, attention: body.attention)
      let interrupted = row[3] == "interrupted"
      let status = WorkflowRunRecord.Status(
        state: row[3], step: interrupted ? nil : body.step, dependent: interrupted ? nil : body.dependent,
        attention: interrupted ? nil : body.attention)
      return WorkflowHistoryIndex(
        id: id, name: body.name, worktreeID: body.worktreeID, root: body.root, status: status,
        activeStep: interrupted ? nil : body.activeStep, waitingFor: interrupted ? nil : body.waitingFor,
        beforeInterruption: interrupted ? last : nil,
        startedAt: Date(timeIntervalSinceReferenceDate: created),
        updatedAt: Date(timeIntervalSinceReferenceDate: changed),
        finishedAt: Double(row[4]).map(Date.init(timeIntervalSinceReferenceDate:)),
        directory: row[5], sourcePaneID: body.sourcePaneID, participants: body.participants,
        sessions: body.sessions)
    }
  }
}
