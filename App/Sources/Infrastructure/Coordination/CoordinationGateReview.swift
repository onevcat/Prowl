import Foundation
import ProwlCLIShared

nonisolated struct GateEvidence: Codable {
  var state: [String: WorkflowJSONValue]?
  var summary: String?
  var failure: String?
  var review: TaskFacts?
  var end: TaskFacts?

  func verdict() -> TaskGateReview {
    let raw = state?["outcome"]
    let observed =
      raw.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? "missing"
    let outcome: TaskGateReview.Verdict? = if case .string(let value) = raw { .init(rawValue: value) } else { nil }
    let problem: String?
    if summary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
      problem = "Missing summary, outcome was \(observed)"
    } else if outcome == nil {
      problem = "Unknown outcome: \(observed)"
    } else {
      problem = nil
    }
    return TaskGateReview(
      verdict: problem == nil ? (outcome ?? .notClean) : .notClean, summary: summary, problem: problem,
      review: review, end: end)
  }

  func encoded() throws -> String {
    guard let text = String(data: try JSONEncoder().encode(self), encoding: .utf8) else {
      throw CoordinationStore.Failure.invalidRecord
    }
    return text
  }
}

extension CoordinationStore {
  private static let gateReader = TaskFactReader()

  /// The ordered workflow effects wait for this write before sending another prompt or publishing a terminal row.
  func sampleGate(run: UUID, root: URL, atEnd: Bool) async throws {
    guard let gate = try gateForRun(run), gate.state == .running,
      gate.workflow == MissionStartInput.reviewLoop
    else { return }
    let sample = await Self.gateReader.read(root)
    guard try gateForRun(run) == gate else { return }
    var evidence = try gateEvidence(for: gate)
    if atEnd {
      evidence.end = sample
    } else {
      evidence.review = sample
    }
    try writeBody(evidence.encoded()) { name in
      try database.run(
        "UPDATE gate_attempts SET result = ? WHERE run = ? AND state = 'running'", [name, run.uuidString])
      try requireChange()
    }
  }

  func gateEvidence(for gate: GateAttempt) throws -> GateEvidence {
    let row = try database.run(
      "SELECT result FROM gate_attempts WHERE task = ? AND submission = ? AND attempt = ?", gate.key)
    guard let name = row.first?.first, !name.isEmpty else { return GateEvidence() }
    return try JSONDecoder().decode(GateEvidence.self, from: Data(readBody(name).utf8))
  }

  func withdrawGateQuestion(_ gate: GateAttempt) throws -> [TaskNotice] {
    guard
      let id = try database.run(
        """
        SELECT q.id FROM questions q JOIN gate_attempts g ON q.id = g.notice
        WHERE g.task = ? AND g.submission = ? AND g.attempt = ? AND q.state = 'open'
        """, gate.key
      ).first?.first
    else { return [] }
    return try withdrawChain(from: question(id: id), actor: Self.actor, caller: gate.member)
  }

  func acceptance(
    _ gate: GateAttempt, actor: String, reason: String?, at current: TaskFacts?
  ) throws -> TaskGateReview.Decision {
    let review = try gatePayload(gate).review
    if review?.allowsAcceptanceWithoutReason(at: current) != true,
      reason?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
    {
      let why =
        review?.covers(current) == true
        ? "Gate verdict: \(review?.verdict.rawValue ?? "unknown")." : "Coverage not verified."
      throw TaskReviewFailure.unverified(
        "\(why) At review: \(TaskGateReview.version(review?.review)). "
          + "At gate end: \(TaskGateReview.version(review?.end)). Now: \(TaskGateReview.version(current)). "
          + "Retry the gate or supply --reason to accept this version.")
    }
    return .init(
      actor: actor, member: try missionMember(agentID: actor)?.name, reason: reason, facts: current ?? .init())
  }

  static func gateFailure(_ state: TaskGatePayload.State, evidence: String) -> String? {
    switch state {
    case .refused: return evidence.isEmpty ? "The member pane is unavailable." : evidence
    case .failed: return (try? JSONDecoder().decode(GateEvidence.self, from: Data(evidence.utf8)))?.failure
    default: return nil
    }
  }

  func gateStatus(_ gate: GateAttempt) throws -> TaskGatePayload {
    var payload = gate.payload
    if gate.state == .running, let id = gate.run, let row = try workflowRun(id: id), row.state == "needs_attention" {
      payload.attention = Self.gateAttention(row)
    }
    if gate.state == .refused || gate.state == .failed {
      let row = try database.run(
        "SELECT result FROM gate_attempts WHERE task = ? AND submission = ? AND attempt = ?", gate.key)
      if let name = row.first?.first, !name.isEmpty {
        payload.detail = Self.gateFailure(gate.state, evidence: try readBody(name))
      }
    }
    return payload
  }

  static func gateAttention(_ row: WorkflowHistoryIndex) -> String {
    let step = row.status.attention?.step ?? row.status.step ?? "workflow"
    let location = "step \(step) in the panel for workflow run \(row.id.uuidString)"
    guard let attention = row.status.attention else { return "Ask the person to check \(location)." }
    let next =
      attention.actions.contains(.retry)
      ? "Ask the person to resolve the issue, then choose Retry for \(location)."
      : "Ask the person to check \(location)."
    return "\(attention.message) \(next)"
  }

  func gatePayload(_ gate: GateAttempt) throws -> TaskGatePayload {
    var payload = try gateStatus(gate)
    guard !gate.isOpen else { return payload }
    if gate.state == .completed, gate.workflow == MissionStartInput.reviewLoop {
      payload.review = try gateEvidence(for: gate).verdict()
    }
    return payload
  }
}
