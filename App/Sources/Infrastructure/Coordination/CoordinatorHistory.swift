import Foundation

/// A snapshot of facts that the live rows can lose (docs-ai 103.052). The event owns its
/// kind, record ID and actor. A coordinator here is the subject, not necessarily the actor.
extension CoordinationStore {
  struct CoordinatorEventDetail: Codable {
    var request: String?
    var missingRequest: Bool?
    var noRequest: Bool?
    var missingFailure: Bool?
    var failure: NewMissionCoordinator.Failure?
    var missionName: String?
    var brief: String?
    var missionID: String?
    var direction: String?
    var otherAgent: String?
    var reason: String?
    var noBriefText: Bool?
    var paneID: String?
    var name: String?
  }

  /// Called in the transaction that appended the event. Resolve the owner while it is still
  /// known, in particular before a failed launch removes the reservation.
  func recordCoordinatorEvent(
    _ kind: String, id: String, sequence: String, detail: CoordinatorEventDetail?
  ) throws {
    switch kind {
    case "dispatch.bound":
      if let mission = detail?.missionID {
        try recordChild(kind, id: mission, sequence: sequence, detail: detail)
      }
    case "mission.registered", "mission.started", "mission.start_failed", "mission.adopted":
      try recordChild(kind, id: id, sequence: sequence, detail: detail)
    case "agent.started", "agent.gone", "agent.resumed", "agent.restarted":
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
      // The agent starts before its first binding. A manual coordinator can also have resumed.
      // A failed launch can remove the binding. Never attach those same events to its next row.
      if !agent.isEmpty, kind == "coordinator.created" || kind == "coordinator.launched" {
        try database.run(
          """
          INSERT INTO coordinator_events(coordinator_id, sequence, agent_id, detail)
          SELECT ?1, sequence, record_id, '{}' FROM events
          WHERE record_id = ?2 AND kind IN ('agent.started','agent.gone','agent.resumed','agent.restarted')
            AND sequence > coalesce((SELECT max(sequence) FROM coordinator_events
              WHERE agent_id = ?2 AND agent_id != ''), 0)
          """, [id, agent])
      }
      try linkCoordinator(id, agent: agent, sequence: sequence, detail: detail ?? .init())
    }
  }

  private func recordChild(
    _ kind: String, id: String, sequence: String, detail: CoordinatorEventDetail?
  ) throws {
    guard
      let row = try database.run(
        """
        SELECT parent_agent, coalesce(CASE WHEN json_valid(body) THEN json_extract(body, '$.name') END, '')
        FROM missions WHERE id = ? AND kind = 'team'
        """, [id]
      ).first
    else { return }
    var facts = detail ?? .init()
    // A successful launch stays a success even if its name cannot be read back.
    facts.missionName = row[1].isEmpty ? nil : row[1]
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
      facts.paneID = (try? self.agent(id: agent)?.lastPane) ?? inboxPane(for: agent)?.uuidString
      facts.name = profileNameOfAgent(agent)
    }
    guard let body = String(data: try JSONEncoder().encode(facts), encoding: .utf8) else {
      throw Failure.invalidRecord
    }
    try database.run(
      "INSERT INTO coordinator_events(coordinator_id, sequence, agent_id, detail) VALUES (?, ?, ?, ?)",
      [id, sequence, agent, body])
  }
}

/// Captured once at command admission. Pending writes and resume confirmations can run after
/// a different agent has taken the pane. A person's answer via a pane keeps its human actor.
nonisolated struct CoordinationEventActor: Codable, Sendable {
  let agentID: String?
  let paneID: String
  let name: String?

  enum CodingKeys: String, CodingKey {
    case agentID = "agent_id"
    case paneID = "pane_id"
    case name
  }
}

extension CoordinationStore {
  func eventIdentity(_ actor: String) -> CoordinationEventActor? {
    guard actor.hasPrefix("pane:"), let pane = UUID(uuidString: String(actor.dropFirst(5))) else { return nil }
    let id = inboxOwner(at: pane)
    return CoordinationEventActor(agentID: id, paneID: pane.uuidString, name: id.flatMap(profileNameOfAgent))
  }

  func encodedEventActor(_ actor: String) throws -> String {
    guard actor.hasPrefix("pane:") else { return "" }
    let identity: CoordinationEventActor?
    if let captured = Self.eventActor, actor == "pane:" + captured.paneID {
      identity = captured
    } else {
      identity = eventIdentity(actor)
    }
    guard let identity else { return "" }
    guard let body = String(data: try JSONEncoder().encode(identity), encoding: .utf8) else {
      throw Failure.invalidRecord
    }
    return body
  }
}
