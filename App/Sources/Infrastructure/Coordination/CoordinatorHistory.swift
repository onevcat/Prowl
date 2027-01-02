import Foundation

/// A snapshot of facts that the live rows can lose (docs-ai 103.052). The event owns its
/// kind, record ID and actor. A coordinator here is the subject, not necessarily the actor.
extension CoordinationStore {
  struct CoordinatorEventDetail: Codable {
    var request: String?
    var missingRequest: Bool?
    var failure: NewMissionCoordinator.Failure?
    var missionName: String?
    var direction: String?
    var otherAgent: String?
    var reason: String?
    var paneID: String?
    var name: String?
  }

  /// Called in the transaction that appended the event. Resolve the owner while it is still
  /// known, in particular before a failed launch removes the reservation.
  func recordCoordinatorEvent(
    _ kind: String, id: String, sequence: String, detail: CoordinatorEventDetail?
  ) throws {
    switch kind {
    case "mission.registered", "mission.started", "mission.start_failed", "mission.adopted":
      try recordChild(kind, id: id, sequence: sequence, detail: detail)
    case "agent.gone", "agent.resumed", "agent.restarted":
      try linkAgent(id, sequence: sequence, detail: .init())
    case "question.asked", "question.forwarded", "question.answered", "question.late", "question.withdrawn",
      "question.no_answer", "question.asker_pane_closed":
      if let asker = try database.run(
        "SELECT asker FROM questions WHERE id = ? AND receiver = ?", [id, Self.personID]
      ).first?.first {
        try linkAgent(asker, sequence: sequence, detail: .init())
      }
    default:
      guard kind.hasPrefix("coordinator.") else { return }
      let agent =
        try database.run(
          "SELECT agent_id FROM mission_members WHERE mission_id = ?", [id]
        ).first?.first ?? ""
      try linkCoordinator(id, agent: agent, sequence: sequence, detail: detail ?? .init())
    }
  }

  private func recordChild(
    _ kind: String, id: String, sequence: String, detail: CoordinatorEventDetail?
  ) throws {
    guard
      let row = try database.run(
        "SELECT parent_agent, json_extract(body, '$.name') FROM missions WHERE id = ? AND kind = 'team'", [id]
      ).first
    else { return }
    var facts = detail ?? .init()
    facts.missionName = row[1]
    if kind == "mission.adopted", let former = facts.otherAgent {
      var outgoing = facts
      outgoing.direction = "out"
      outgoing.otherAgent = row[0]
      try linkAgent(former, sequence: sequence, detail: outgoing)
      facts.direction = "in"
    }
    try linkAgent(row[0], sequence: sequence, detail: facts)
  }

  private func linkAgent(_ agent: String, sequence: String, detail: CoordinatorEventDetail) throws {
    guard !agent.isEmpty,
      let id = try database.run(
        """
        SELECT m.id FROM mission_members a JOIN missions m ON m.id = a.mission_id
        WHERE a.agent_id = ? AND m.kind = 'coordinator'
        """, [agent]
      ).first?.first
    else { return }
    try linkCoordinator(id, agent: agent, sequence: sequence, detail: detail)
  }

  private func linkCoordinator(
    _ id: String, agent: String, sequence: String, detail: CoordinatorEventDetail
  ) throws {
    var facts = detail
    if !agent.isEmpty {
      facts.paneID = inboxPane(for: agent)?.uuidString
    }
    guard let body = String(data: try JSONEncoder().encode(facts), encoding: .utf8) else {
      throw Failure.invalidRecord
    }
    try database.run(
      "INSERT INTO coordinator_events(coordinator_id, sequence, agent_id, detail) VALUES (?, ?, ?, ?)",
      [id, sequence, agent, body])
  }
}
