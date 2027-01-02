import Foundation
import ProwlCLIShared

/// The coordinators of New Mission (docs-ai 103.045). Each has a row in `missions` before its agent starts, so a start
/// that fails does not lose the request. A coordinator that a person started by hand has a row with an empty body.
extension CoordinationStore {
  private struct Body: Codable {
    /// The name of the body with the text of the person.
    let request: String
    /// A copy from the text, so the list does not read a file at each change.
    var title: String?
    let profileID: String
    var repositories: [String]?
    var profiles: [String]?
    var failure: NewMissionCoordinator.Failure?
    /// Set to false when its work ended.
    var isSeen: Bool?
  }

  /// A coordinator that has a row in the list of Missions.
  struct ListedCoordinator: Equatable {
    /// The ID of its row in `missions`, which its Missions have as their parent.
    let id: String
    let state: MissionState
    let agentID: String?
    let work: MissionCoordinatorStatus.Work
    let hasOpenMission: Bool
    /// The four come from New Mission. An agent that the person started by hand has none.
    var title: String?
    var profileID: String?
    var failure: NewMissionCoordinator.Failure?
    var isSeen: Bool?
    let isFromNewMission: Bool
  }

  func registerCoordinator(_ request: NewMissionRequest) throws -> NewMissionCoordinator {
    try pauses.checkLaunch()
    let id = UUID().uuidString
    let now = Date()
    try saveRequest(request) { body in
      try database.run(
        "INSERT INTO missions VALUES (?1, ?2, ?2, 'coordinator', 'starting', '', '', '', ?3)",
        [id, String(now.timeIntervalSinceReferenceDate), body])
      try insertMember(id: UUID().uuidString, of: id, name: Self.coordinatorName, seat: Self.coordinatorName)
      try event("coordinator.registered", id: id, actor: Self.actor, at: now)
    }
    // The commit is done, so a read that fails here must not look like a start that saved nothing.
    return NewMissionCoordinator(id: id, state: .starting, agentID: nil, request: request, failure: nil)
  }

  /// The pane opened. Prowl makes the ID of the agent, so this is saved before the agent can run a command.
  func bindCoordinator(_ id: String, agentID: String) throws {
    try database.transaction {
      try database.run(
        """
        UPDATE mission_members SET agent_id = ?1 WHERE mission_id = ?2 AND agent_id = ''
          AND EXISTS (SELECT 1 FROM missions WHERE id = ?2 AND kind = 'coordinator' AND state = 'starting')
        """, [agentID, id])
      try requireChange()
      try event("coordinator.launched", id: id, actor: Self.actor)
    }
  }

  /// The start ended with no session. A coordinator with a session keeps its state.
  func failCoordinator(_ id: String, _ failure: NewMissionCoordinator.Failure) throws {
    try database.transaction { try fail(id, failure, actor: Self.actor) }
  }

  /// The same row for a new agent. The request can be different.
  func retryCoordinator(_ id: String, with request: NewMissionRequest) throws -> NewMissionCoordinator {
    try pauses.checkLaunch()
    try checkRetry(of: coordinator(id: id))
    let old = try requestBody(of: id)
    try saveRequest(request) { body in
      try setCoordinator(id, state: .starting, body: body)
      try withdrawQuestions(ofCoordinator: id)
      try database.run("UPDATE mission_members SET agent_id = '' WHERE mission_id = ?", [id])
      try event("coordinator.retried", id: id, actor: Self.actor)
    }
    removeBody(old)
    return NewMissionCoordinator(id: id, state: .starting, agentID: nil, request: request, failure: nil)
  }

  func checkRetry(of coordinator: NewMissionCoordinator) throws {
    guard coordinator.state == .interrupted else { throw NewMissionRefusal.notFailed }
    guard try coordinator.agentID.flatMap(agent(id:))?.sessionID == nil else { throw NewMissionRefusal.hasSession }
  }

  /// Only for an act of the person. The caller closes the pane.
  func removeCoordinator(_ id: String) throws {
    guard try coordinator(id: id).state != .closed else { throw NewMissionRefusal.notFound }
    guard try openMissions().allSatisfy({ $0.parentMissionID != id }) else { throw NewMissionRefusal.hasOpenMissions }
    try database.transaction {
      try setCoordinator(id, state: .closed)
      try withdrawQuestions(ofCoordinator: id)
      try event("coordinator.removed", id: id, actor: Self.actor)
    }
    missionListChanged()
  }

  /// The agent ended before its pane closed. The row and the questions go away as when the pane of a live agent closes.
  /// A pane that the agent left with a resume does not count.
  func closeCoordinatorPane(_ surfaceID: UUID, pendingWrites: CoordinationPendingWrites) {
    pendingWrites.save(
      id: "coordinator-pane:" + surfaceID.uuidString, onFailure: "Could not save that the pane of a coordinator closed."
    ) {
      try self.database.transaction {
        try self.database.run(
          """
          UPDATE agents SET detail = ?1 WHERE state = 'gone' AND detail = ?2 AND json_extract(body, '$.last_pane') = ?3
            AND id IN (SELECT a.agent_id FROM mission_members a JOIN missions m ON m.id = a.mission_id
              WHERE m.kind = 'coordinator')
          """,
          [
            AgentRecord.GoneReason.paneClosed.rawValue, AgentRecord.GoneReason.agentExit.rawValue, surfaceID.uuidString,
          ])
        // The item can go away with the row, so the log says why.
        for row in try self.database.run(
          """
          SELECT q.id FROM questions q JOIN inbox_items i ON i.id = q.id
            JOIN agents ON agents.id = q.asker AND agents.state = 'gone' AND agents.detail = ?1
              AND json_extract(agents.body, '$.last_pane') = ?2
          WHERE q.state = 'open' AND q.receiver = ?3 AND json_extract(i.header, '$.mission') IS NULL ORDER BY q.rowid
          """, [AgentRecord.GoneReason.paneClosed.rawValue, surfaceID.uuidString, Self.personID])
        {
          try self.event("question.asker_pane_closed", id: row[0], actor: "app")
        }
      }
    }
  }

  /// An undo brought the pane back, but its agent ended: `agentID`, or before the close the coordinator that ran last
  /// in the pane. The record is the same as when the pane never closed. No agent ended now, so this is no event.
  func reopenPane(_ surfaceID: UUID, agentID: String?) throws {
    try database.transaction {
      try database.run(
        """
        UPDATE agents SET detail = ?1 WHERE state = 'gone' AND detail = ?2 AND json_extract(body, '$.last_pane') = ?3
          AND (id = ?4 OR ?4 = '' AND id IN (SELECT a.agent_id FROM mission_members a
            JOIN missions m ON m.id = a.mission_id WHERE m.kind = 'coordinator'))
        """,
        [
          AgentRecord.GoneReason.agentExit.rawValue, AgentRecord.GoneReason.paneClosed.rawValue, surfaceID.uuidString,
          agentID ?? "",
        ])
    }
  }

  /// The open questions of the coordinator that ran last in this pane. Its agent can be gone while the pane stays.
  func coordinatorQuestions(at surfaceID: UUID) throws -> CoordinatorQuestions? {
    let rows = try database.run(
      """
      SELECT a.agent_id, EXISTS (SELECT 1 FROM missions WHERE parent_mission = m.id AND state != 'closed'), m.body != ''
      FROM missions m JOIN mission_members a ON a.mission_id = m.id JOIN agents agent ON agent.id = a.agent_id
      WHERE m.kind = 'coordinator' AND m.state != 'closed' AND json_extract(agent.body, '$.last_pane') = ?
      """, [surfaceID.uuidString])
    // A different coordinator can run in the pane of one that ended.
    let asking = try rows.compactMap { row -> CoordinatorQuestions? in
      let count = try questions(ofCoordinator: row[0]).count
      guard count > 0 else { return nil }
      return .init(count: count, row: row[1] == "1" ? .stays : row[2] == "1" ? .goesAway : .notListed)
    }
    guard !asking.isEmpty else { return nil }
    return .init(count: asking.reduce(0) { $0 + $1.count }, row: asking.map(\.row).combined)
  }

  /// The agent ended a turn. This is news for the person when it has no Mission that still runs: its last text is the
  /// report, or it asks for something.
  func coordinatorTurnEnded(agentID: String) throws {
    guard
      let row = try listedCoordinators().first(where: { $0.agentID == agentID }), row.isFromNewMission,
      row.state == .running, row.work != .open
    else { return }
    try database.transaction {
      if row.work == .completed { try setSeen(false, of: row.id) }
      try event("coordinator.turn_ended", id: row.id, actor: Self.actor)
    }
  }

  func markCoordinatorSeen(_ id: String) throws {
    try database.transaction { try setSeen(true, of: id) }
  }

  // MARK: - Queries

  /// One from New Mission stays until the person removes it or closes its pane. Any coordinator has a row while one of
  /// its Missions is open.
  func listedCoordinators() throws -> [ListedCoordinator] {
    try database.run(
      """
      WITH work AS (
        SELECT parent_mission AS id, max(state != 'closed') AS is_open,
          max(state NOT IN ('completed', 'closed')) AS is_unfinished
        FROM missions WHERE parent_mission != '' GROUP BY parent_mission)
      SELECT m.id, m.state, a.agent_id, m.body, coalesce(work.is_open, 0), coalesce(work.is_unfinished, '')
      FROM missions m JOIN mission_members a ON a.mission_id = m.id
      LEFT JOIN work ON work.id = m.id LEFT JOIN agents agent ON agent.id = a.agent_id
      WHERE m.kind = 'coordinator' AND (work.is_open = 1 OR m.body != '' AND m.state != 'closed'
        AND NOT (m.state = 'running' AND coalesce(agent.state = 'gone' AND agent.detail = ?, 0)))
      ORDER BY m.rowid
      """, [AgentRecord.GoneReason.paneClosed.rawValue]
    ).map { row in
      guard let state = MissionState(rawValue: row[1]) else { throw Failure.invalidRecord }
      let body = row[3].isEmpty ? nil : try decode(row[3])
      return ListedCoordinator(
        id: row[0], state: state, agentID: row[2].isEmpty ? nil : row[2],
        work: row[5].isEmpty ? .none : row[5] == "1" ? .open : .completed, hasOpenMission: row[4] == "1",
        title: body?.title, profileID: body?.profileID, failure: body?.failure, isSeen: body?.isSeen,
        isFromNewMission: body != nil)
    }
  }

  /// The coordinator that asked the person. `hasRow` is false when nobody can get the answer: the person closed its
  /// pane, and no Mission of it is open. A resume brings the row and the question back.
  struct Asker {
    let id: String
    let title: String?
    let hasRow: Bool

    var name: String {
      title.map { String(localized: "The coordinator of “\(NewMissionRequest.shortTitle($0))”") }
        ?? String(localized: "A coordinator")
    }
  }

  func asker(agentID: String) throws -> Asker? {
    try database.run(
      """
      SELECT m.id, m.body, m.state != 'closed' AND (coalesce(agent.state, '') != 'gone' OR agent.detail != ?2
        OR EXISTS (SELECT 1 FROM missions WHERE parent_mission = m.id AND state != 'closed'))
      FROM missions m JOIN mission_members a ON a.mission_id = m.id LEFT JOIN agents agent ON agent.id = a.agent_id
      WHERE m.kind = 'coordinator' AND a.agent_id = ?1
      """, [agentID, AgentRecord.GoneReason.paneClosed.rawValue]
    ).first.map { row in
      Asker(id: row[0], title: row[1].isEmpty ? nil : try decode(row[1]).title, hasRow: row[2] == "1")
    }
  }

  func coordinator(id: String) throws -> NewMissionCoordinator {
    guard let found = try coordinators(where: "m.id = ?", [id]).first else { throw NewMissionRefusal.notFound }
    return found
  }

  /// Nil also for a coordinator that a person started by hand.
  func coordinator(agentID: String) throws -> NewMissionCoordinator? {
    try coordinators(where: "a.agent_id = ?", [agentID]).first
  }

  /// The oldest first.
  func newMissionCoordinators() throws -> [NewMissionCoordinator] {
    try coordinators(where: "m.state != 'closed'", [])
  }

  /// The person can limit the repositories of a coordinator. The limit counts at each level below it.
  func checkRepository(_ root: String, parent: MissionParent) throws {
    guard case .agent(let agentID) = parent, let permitted = try coordinatorBody(above: agentID)?.repositories else {
      return
    }
    let root = PathPolicy.trimmingTrailingSlashes(root)
    guard permitted.contains(where: { PathPolicy.trimmingTrailingSlashes($0) == root }) else {
      throw MissionRefusal.repositoryNotPermitted(root, permitted: permitted)
    }
  }

  /// The IDs of the Profiles that the Missions of this parent can use. Nil: each enabled Profile.
  func permittedProfiles(parent: MissionParent) throws -> [String]? {
    guard case .agent(let agentID) = parent else { return nil }
    return try coordinatorBody(above: agentID)?.profiles
  }

  /// The coordinator at the top of the Missions of this agent, or the agent itself.
  private func coordinatorBody(above agentID: String) throws -> Body? {
    let rows = try database.run(
      """
      WITH RECURSIVE up(id) AS (
        SELECT mission_id FROM mission_members WHERE agent_id = ?
        UNION SELECT m.parent_mission FROM missions m JOIN up ON m.id = up.id WHERE m.parent_mission != '')
      SELECT m.body FROM missions m JOIN up ON m.id = up.id WHERE m.kind = 'coordinator' AND m.body != ''
      """, [agentID])
    return try rows.first.map { try decode($0[0]) }
  }

  private func requestBody(of id: String) throws -> String {
    guard let row = try database.run("SELECT body FROM missions WHERE id = ?", [id]).first else {
      throw NewMissionRefusal.notFound
    }
    return try decode(row[0]).request
  }

  private func coordinators(where condition: String, _ values: [String]) throws -> [NewMissionCoordinator] {
    try database.run(
      """
      SELECT m.id, m.state, a.agent_id, m.body FROM missions m JOIN mission_members a ON a.mission_id = m.id
      WHERE m.kind = 'coordinator' AND m.body != '' AND \(condition) ORDER BY m.rowid
      """, values
    ).map { row in
      guard let state = MissionState(rawValue: row[1]) else { throw Failure.invalidRecord }
      let body = try decode(row[3])
      return NewMissionCoordinator(
        id: row[0], state: state, agentID: row[2].isEmpty ? nil : row[2],
        request: .init(
          text: try readBody(body.request), profileID: body.profileID, repositories: body.repositories,
          profiles: body.profiles),
        failure: body.failure)
    }
  }

  // MARK: - Parts of a transaction

  /// The agent of a coordinator that starts has its native session now.
  func startCoordinator(agentID: String) throws {
    guard let id = try startingCoordinator(agentID: agentID) else { return }
    try setCoordinator(id, state: .running)
    try event("coordinator.started", id: id, actor: Self.actor)
  }

  func endCoordinatorStart(agentID: String, actor: String) throws {
    guard let id = try startingCoordinator(agentID: agentID) else { return }
    try fail(id, .ended, actor: actor)
  }

  /// No pane survives a quit, and an agent with no session cannot continue.
  func interruptCoordinatorStarts(actor: String) throws {
    for row in try database.run(
      "SELECT id FROM missions WHERE kind = 'coordinator' AND state = 'starting' ORDER BY rowid")
    {
      try fail(row[0], .quit, actor: actor)
    }
  }

  /// Its agent is not coming back, so no answer can reach it.
  private func withdrawQuestions(ofCoordinator id: String) throws {
    for row in try database.run(
      """
      SELECT id FROM questions WHERE state = 'open' AND receiver = ?1
        AND asker != '' AND asker IN (SELECT agent_id FROM mission_members WHERE mission_id = ?2) ORDER BY rowid
      """, [Self.personID, id])
    {
      let question = try question(id: row[0])
      _ = try withdrawChain(from: question, actor: Self.actor, caller: question.asker)
    }
  }

  private func startingCoordinator(agentID: String) throws -> String? {
    try database.run(
      """
      SELECT m.id FROM missions m JOIN mission_members a ON a.mission_id = m.id
      WHERE m.kind = 'coordinator' AND m.state = 'starting' AND a.agent_id = ?
      """, [agentID]
    ).first?.first
  }

  private func fail(_ id: String, _ failure: NewMissionCoordinator.Failure, actor: String) throws {
    guard
      let row = try database.run(
        "SELECT body FROM missions WHERE id = ? AND kind = 'coordinator' AND state = 'starting'", [id]
      ).first
    else { return }
    var body = try decode(row[0])
    body.failure = failure
    try setCoordinator(id, state: .interrupted, body: try encode(body))
    try event("coordinator.start_failed", id: id, actor: actor)
  }

  private func setCoordinator(_ id: String, state: MissionState, body: String? = nil) throws {
    let now = String(Date().timeIntervalSinceReferenceDate)
    try database.run(
      "UPDATE missions SET state = ?1, changed = ?2, body = coalesce(nullif(?3, ''), body) WHERE id = ?4",
      [state.rawValue, now, body ?? "", id])
    try requireChange()
  }

  /// The text can be long, so it is a file, as the instructions of a team are.
  private func saveRequest(_ request: NewMissionRequest, commit: (_ body: String) throws -> Void) throws {
    let name = UUID().uuidString
    let body = try encode(
      Body(
        request: name, title: request.title, profileID: request.profileID, repositories: request.repositories,
        profiles: request.profiles, failure: nil))
    try stageBody(request.text, name: name) { try database.transaction { try commit(body) } }
  }

  private func encode(_ body: Body) throws -> String {
    guard let text = String(data: try JSONEncoder().encode(body), encoding: .utf8) else { throw Failure.invalidRecord }
    return text
  }

  private func decode(_ body: String) throws -> Body {
    try JSONDecoder().decode(Body.self, from: Data(body.utf8))
  }
}
