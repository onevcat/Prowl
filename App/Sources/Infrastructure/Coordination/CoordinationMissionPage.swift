import Foundation

/// The data of the Missions page that the summary of a Mission does not have (docs-ai 103.045).
extension CoordinationStore {
  struct Coordinator: Equatable {
    /// The ID of its row in `missions`, which its Missions have as their parent.
    let id: String
    let agentID: String
  }

  /// The coordinators with a Mission that is not closed.
  func openCoordinators() throws -> [Coordinator] {
    try database.run(
      """
      SELECT m.id, a.agent_id FROM missions m JOIN mission_members a ON a.mission_id = m.id
      WHERE m.kind = 'coordinator'
        AND EXISTS (SELECT 1 FROM missions child WHERE child.parent_mission = m.id AND child.state != 'closed')
      ORDER BY m.rowid
      """
    ).map { Coordinator(id: $0[0], agentID: $0[1]) }
  }

  /// The last event after `sequence` of each Mission: of itself, its members, its tasks and its questions.
  ///
  /// A quit writes events for all Missions at once, a reminder repeats a question, and an agent reads its messages.
  /// Nothing new happened in the Mission then, so none of them changes its time.
  func lastMissionEvents(after sequence: Int) throws -> [String: MissionLastEvent] {
    // A record has many events. One row for each record before the joins makes the first read of a long log faster.
    let rows = try database.run(
      """
      SELECT max(e.sequence), e.time,
        coalesce(m.id, member.mission_id, json_extract(d.binding, '$.task.mission'),
          json_extract(i.header, '$.mission'), asker.mission_id, '') AS mission
      FROM (
        SELECT record_id, max(sequence) AS sequence, time FROM events
        WHERE sequence > CAST(? AS INTEGER) AND actor != ? AND kind != 'question.reminded'
          AND kind NOT LIKE 'inbox.%'
        GROUP BY record_id) e
      LEFT JOIN missions m ON m.id = e.record_id
      LEFT JOIN mission_members member ON member.id = e.record_id
      LEFT JOIN dispatches d ON d.id = e.record_id
      LEFT JOIN questions q ON q.id = e.record_id
      LEFT JOIN inbox_items i ON i.id = q.id
      LEFT JOIN mission_members asker ON asker.agent_id != '' AND asker.agent_id = q.asker
      GROUP BY mission HAVING mission != ''
      """, [String(sequence), AgentRecord.GoneReason.restart.actor])
    return try rows.reduce(into: [:]) { events, row in
      guard let sequence = Int(row[0]), let time = Double(row[1]) else { throw Failure.invalidRecord }
      events[row[2]] = MissionLastEvent(sequence: sequence, time: Date(timeIntervalSinceReferenceDate: time))
    }
  }

  /// A task that did not reach its member has no row any more, so its older events belong to no Mission now. A task
  /// that somebody cancelled keeps its row.
  func hasRemovedTask(after sequence: Int) throws -> Bool {
    try !database.run(
      """
      SELECT 1 FROM events e WHERE e.sequence > CAST(? AS INTEGER) AND e.kind = 'dispatch.cancelled'
        AND NOT EXISTS (SELECT 1 FROM dispatches d WHERE d.id = e.record_id) LIMIT 1
      """, [String(sequence)]
    ).isEmpty
  }
}
