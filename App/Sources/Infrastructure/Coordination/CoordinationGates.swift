import Foundation
import ProwlCLIShared

/// A submission waits for exactly one attempt. A retry has a new position in the member's queue.
nonisolated struct GateAttempt: Equatable, Sendable {
  let task: String
  let assignment: Int
  let submission: Int
  var attempt = 1
  let mission: String
  let member: String
  let giver: String
  let workflow: String
  var state: TaskGatePayload.State = .queued
  var run: UUID?

  var payload: TaskGatePayload { .init(workflow: workflow, attempt: attempt, state: state, run: run) }
  var isOpen: Bool { payload.isOpen }
  var key: [String] { [task, String(submission), String(attempt)] }
  var item: MissionOpenWorkItem {
    .init(kind: .gate, id: task, assignment: assignment, submission: submission)
  }
}

extension CoordinationStore {
  /// Only the ordered executor of a run can wait here. A cancellation also wakes it to drain bookkeeping.
  func gateWait(_ run: UUID, mission: String) -> AsyncStream<Void>? {
    guard pauses.holds(mission) else { return nil }
    let (stream, signal) = AsyncStream.makeStream(of: Void.self)
    gateWaiters[run] = (mission, signal)
    return stream
  }

  func wakeGate(_ run: UUID) {
    gateWaiters.removeValue(forKey: run)?.signal.finish()
  }

  func gateForSubmission(_ change: TaskChange) throws -> GateAttempt? {
    guard change.kind == "completed", case .completed(let id, .succeeded, _, _, _) = change.snapshot.record,
      let binding = change.snapshot.binding, let task = binding.task, let mission = task.mission,
      task.isBrief != true, let worker = binding.agentID, let giver = task.giverAgentID,
      let submission = task.number, let member = try missionMember(agentID: worker), member.missionID == mission,
      let workflow = try submitGate(for: member)
    else { return nil }
    return GateAttempt(
      task: id, assignment: task.assignment, submission: submission, mission: mission, member: worker,
      giver: giver, workflow: workflow)
  }

  /// Runs in the same transaction as the submission or the version check of a retry.
  func enqueueGate(_ gate: GateAttempt) throws {
    try database.run(
      """
      INSERT INTO gate_attempts(task, submission, attempt, assignment, mission, member, giver, workflow, state)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'queued')
      """, gate.key + [String(gate.assignment), gate.mission, gate.member, gate.giver, gate.workflow])
    try clearNudge(gate.task)
    try event("gate.queued", id: gate.task, actor: Self.actor)
  }

  func latestGate(_ id: String, submission: Int? = nil) throws -> GateAttempt? {
    let clause = submission == nil ? "task = ?" : "task = ? AND submission = ?"
    return try gates(clause + " ORDER BY position DESC LIMIT 1", [id] + [submission].compactMap { $0.map(String.init) })
      .first
  }

  func gateForRun(_ id: UUID) throws -> GateAttempt? {
    try gates("run = ?", [id.uuidString]).first
  }

  func openGates(in mission: String) throws -> [GateAttempt] {
    try gates("mission = ? AND state IN ('queued','running') ORDER BY position", [mission])
  }

  /// The running gates whose workflow waits for the person.
  func gatesWithAttention() throws -> [GateAttempt] {
    try gates("state = 'running' AND notice != '' ORDER BY position", [])
  }

  func readyGates() throws -> [GateAttempt] {
    try gates(
      """
      state = 'queued' AND position IN (
        SELECT MIN(position) FROM gate_attempts WHERE state IN ('queued','running') GROUP BY member)
      ORDER BY position
      """, []
    )
    .filter { !pauses.holds($0.mission) && !isResumingGateMember($0.member) }
  }

  func runningGates() throws -> [GateAttempt] {
    try gates("state = 'running' ORDER BY position", [])
  }

  private func gates(_ predicate: String, _ arguments: [String]) throws -> [GateAttempt] {
    try database.run(
      """
      SELECT task, assignment, submission, attempt, mission, member, giver, workflow, state, run
      FROM gate_attempts WHERE \(predicate)
      """, arguments
    ).map { row in
      guard let assignment = Int(row[1]), let submission = Int(row[2]), let attempt = Int(row[3]),
        let state = TaskGatePayload.State(rawValue: row[8])
      else { throw Failure.invalidRecord }
      return GateAttempt(
        task: row[0], assignment: assignment, submission: submission, attempt: attempt, mission: row[4],
        member: row[5], giver: row[6], workflow: row[7], state: state, run: UUID(uuidString: row[9]))
    }
  }

  /// Runs inside the transaction that publishes the initial workflow record.
  func beginGate(_ gate: GateAttempt, run: UUID) throws {
    try pauses.checkLaunch(in: gate.mission)
    guard try readyGates().contains(gate) else { throw TaskReviewFailure.stale }
    try database.run(
      "UPDATE gate_attempts SET state = 'running', run = ? WHERE task = ? AND submission = ? AND attempt = ?",
      [run.uuidString] + gate.key)
    try event("gate.running", id: gate.task, actor: Self.actor)
  }

  func authorizeGate(_ gate: GateAttempt, party: TaskParty) throws {
    if case .pane(let pane) = party, inboxOwner(at: pane) != gate.giver {
      throw AgentDispatchStoreError.sourceMismatch
    }
  }

  func changeGate(_ input: TaskInput, by party: TaskParty) throws -> AgentDispatchSnapshot {
    guard let gate = try latestGate(input.id) else { throw TaskReviewFailure.noGate }
    try authorizeGate(gate, party: party)
    guard let snapshot = try dispatch(id: input.id), let task = snapshot.binding?.task else {
      throw AgentDispatchStoreError.notFound
    }
    if let decision = task.decision { throw TaskReviewFailure.alreadyDecided(decision) }
    guard task.number == gate.submission, task.assignment == gate.assignment,
      input.assignment == gate.assignment, input.submission == gate.submission, input.attempt == gate.attempt
    else { throw TaskReviewFailure.stale }
    switch input.gate {
    case .retry:
      guard !gate.isOpen else { throw TaskReviewFailure.gateOpen(gate) }
      var next = gate
      next.attempt += 1
      next.state = .queued
      next.run = nil
      var notices: [TaskNotice] = []
      try database.transaction {
        guard try latestGate(input.id) == gate else { throw TaskReviewFailure.stale }
        notices = try withdrawGateQuestion(gate)
        try enqueueGate(next)
      }
      for notice in notices { offerQuestion(notice) }
      gatesChanged()
    case .cancel:
      guard gate.isOpen else { throw TaskReviewFailure.invalid }
      try cancelGate(gate)
    case nil: throw TaskReviewFailure.invalid
    }
    return snapshot
  }

  func cancelGate(_ gate: GateAttempt) throws {
    try finishGate(gate, outcome: .cancelled)
    if let run = gate.run { cancelGateRun(run) }
  }

  /// Publish only after the result and its inbox entry have committed. A late callback for an old run is harmless.
  func finishGate(_ gate: GateAttempt, outcome: TaskGatePayload.State, evidence: String = "") throws {
    guard gate.isOpen, try latestGate(gate.task) == gate else { return }
    var ended = gate
    ended.state = outcome
    guard !ended.isOpen, let task = try dispatch(id: gate.task)?.binding?.task, task.decision == nil,
      let answer = task.current, task.number == gate.submission, task.assignment == gate.assignment
    else { throw Failure.invalidRecord }
    var payload = ended.payload
    payload.detail = Self.gateFailure(outcome, evidence: evidence)
    if gate.workflow == MissionStartInput.reviewLoop, outcome == .completed {
      payload.review = try JSONDecoder().decode(GateEvidence.self, from: Data(evidence.utf8)).verdict()
    }
    let text =
      payload.description + "\n"
      + TaskChange.submissionBody(
        id: gate.task, submission: gate.submission, returns: task.returns, answer: answer,
        summary: try readBody(answer.body), isMission: true, gate: payload)
    let version = InboxItem.TaskVersion(id: gate.task, assignment: gate.assignment, submission: gate.submission)
    let asks = payload.review?.verdict == .decision
    var item = InboxItem(
      id: UUID().uuidString, kind: asks ? .question : .submission, sender: "Prowl", senderAgentID: gate.member,
      wake: true, task: version)
    if asks { item.question = .init(id: item.id, state: .open) }
    let result = UUID().uuidString
    try stageBody(evidence.isEmpty ? (payload.detail ?? ended.payload.description) : evidence, name: result) {
      try writeBody(text) { name in
        guard try latestGate(gate.task) == gate else { throw TaskReviewFailure.stale }
        try clearGateAttention(gate)
        try database.run(
          """
          UPDATE gate_attempts SET state = ?, result = ?, notice = ?
          WHERE task = ? AND submission = ? AND attempt = ?
          """, [outcome.rawValue, result, item.id] + gate.key)
        try event("gate.\(outcome.rawValue)", id: gate.task, actor: Self.actor)
        if asks { try registerQuestion(item, from: gate.member, to: gate.giver) }
        try insertInbox(item, for: gate.giver, name: name, actor: Self.actor)
      }
    }
    offerQuestion(TaskNotice(recipient: gate.giver, item: item, body: text))
    gatesChanged()
  }
}
