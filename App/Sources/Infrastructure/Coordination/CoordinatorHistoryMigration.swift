import Foundation

/// The event remains the only source of the time, kind, actor and record ID. An adoption can
/// belong to two coordinators. A failed launch can outlive both the Mission and its parent row.
nonisolated extension CoordinationDatabase {
  func addCoordinatorHistory() throws {
    try transaction {
      try run("ALTER TABLE events ADD COLUMN actor_agent TEXT NOT NULL DEFAULT ''")
      try run(
        """
        CREATE TABLE coordinator_events(
          coordinator_id TEXT NOT NULL, sequence INTEGER NOT NULL, agent_id TEXT NOT NULL,
          detail TEXT NOT NULL, PRIMARY KEY(coordinator_id, sequence)) WITHOUT ROWID
        """)
      // Bind an existing agent without scanning every unrelated event at each launch.
      try run(
        """
        CREATE INDEX event_lifecycle ON events(record_id, sequence)
        WHERE kind IN ('agent.started','agent.gone','agent.resumed','agent.restarted')
        """)
      try restoreRequests()
      try restoreAgentEvents()
      try restoreQuestions()
      try restoreAdoptions()
      try restoreMissionStarts()
      // A manual coordinator had no creation event in version 11. Mark its earliest known entry.
      try run(
        """
        UPDATE coordinator_events SET detail = json_set(detail, '$.noRequest', json('true'))
        WHERE (coordinator_id, sequence) IN (
          SELECT m.id, min(h.sequence) FROM missions m JOIN coordinator_events h ON h.coordinator_id = m.id
          WHERE m.kind = 'coordinator' AND m.body = '' GROUP BY m.id)
        """)
      try run("CREATE INDEX coordinator_agent ON coordinator_events(agent_id, sequence) WHERE agent_id != ''")
      try run("PRAGMA user_version = 12")
    }
  }

  /// Retry used to replace both the file and the agent. The surviving values describe only the
  /// last attempt. A failed start may never have had an agent.
  private func restoreRequests() throws {
    try run(
      """
      WITH attempts AS (
        SELECT record_id, max(sequence) AS latest FROM events
        WHERE kind IN ('coordinator.registered','coordinator.retried') GROUP BY record_id)
      INSERT INTO coordinator_events
      SELECT m.id, e.sequence,
        CASE WHEN e.sequence >= t.latest THEN a.agent_id ELSE '' END,
        CASE WHEN e.sequence = t.latest AND json_valid(m.body)
          THEN json_object('request', json_extract(m.body, '$.request'))
          WHEN e.kind = 'coordinator.start_failed' THEN CASE
            WHEN e.sequence > t.latest AND json_valid(m.body) AND json_type(m.body, '$.failure') = 'object'
            THEN json_object('failure', json_extract(m.body, '$.failure'))
            ELSE '{"missingFailure":true}' END
          WHEN e.kind IN ('coordinator.registered','coordinator.retried') THEN '{"missingRequest":true}'
          ELSE '{}' END
      FROM events e JOIN attempts t ON t.record_id = e.record_id
        JOIN missions m ON m.id = t.record_id AND m.kind = 'coordinator'
        JOIN mission_members a ON a.mission_id = m.id
      WHERE e.kind GLOB 'coordinator.*'
      """)
  }

  private func restoreAgentEvents() throws {
    try run(
      """
      INSERT INTO coordinator_events
      SELECT m.id, e.sequence, a.agent_id, '{}'
      FROM events e JOIN mission_members a ON a.agent_id = e.record_id AND a.agent_id != ''
        JOIN missions m ON m.id = a.mission_id AND m.kind = 'coordinator'
      WHERE e.kind IN ('agent.started','agent.gone','agent.resumed','agent.restarted')
      """)
  }

  /// A forwarded question and its reply can move back to the first parent together.
  /// Trust the original sender for the question. For a reply to a forwarded question,
  /// the current asker is evidence only when there was no later change of parent.
  private func restoreQuestions() throws {
    try run(
      """
      WITH changes AS (
        SELECT record_id, max(sequence) AS latest FROM events WHERE kind = 'mission.adopted' GROUP BY record_id)
      INSERT INTO coordinator_events
      SELECT m.id, e.sequence, a.agent_id, '{}'
      FROM events e JOIN questions q ON q.id = e.record_id
        JOIN inbox_items i ON i.id = q.id
        LEFT JOIN changes c ON c.record_id = CASE WHEN json_valid(i.header) THEN json_extract(i.header, '$.mission') END
        JOIN mission_members a ON a.agent_id != '' AND a.agent_id = CASE WHEN json_valid(i.header) THEN
          CASE WHEN e.kind IN ('question.asked','question.forwarded') THEN json_extract(i.header, '$.sender_agent_id')
            WHEN q.parent_id = '' AND json_extract(i.header, '$.sender_agent_id') = q.asker THEN q.asker
            WHEN q.parent_id != '' AND json_extract(i.header, '$.mission') IS NOT NULL
              AND coalesce(c.latest, 0) < e.sequence THEN q.asker END
          END
        JOIN missions m ON m.id = a.mission_id AND m.kind = 'coordinator'
      WHERE e.kind GLOB 'question.*' AND q.receiver = 'person' AND i.agent_id = 'person'
      """)
  }

  /// A failed attempt can reuse an ID. Only the latest registration of a surviving Mission
  /// can be paired with its row. With a change of parent, use the first verified handover below.
  private func restoreMissionStarts() throws {
    try run(
      """
      WITH ownership AS (
        SELECT record_id, max(CASE WHEN kind = 'mission.registered' THEN sequence END) AS registered,
          min(CASE WHEN kind = 'mission.adopted' THEN sequence END) AS adopted
        FROM events WHERE kind IN ('mission.registered', 'mission.adopted') GROUP BY record_id),
      started AS (
        SELECT e.record_id, min(e.sequence) AS launch FROM events e JOIN ownership o ON e.record_id = o.record_id
        WHERE e.kind = 'mission.started' AND e.sequence > o.registered GROUP BY e.record_id),
      starters AS (
        SELECT o.record_id, o.registered, m.body, started.launch,
          CASE WHEN o.adopted IS NULL THEN m.parent_mission ELSE first.coordinator_id END AS parent
        FROM ownership o JOIN missions m ON m.id = o.record_id AND m.kind = 'team'
          LEFT JOIN started ON started.record_id = o.record_id
          LEFT JOIN coordinator_events first
            ON first.sequence = o.adopted AND json_extract(first.detail, '$.direction') = 'out')
      INSERT INTO coordinator_events
      SELECT c.id, e.sequence, a.agent_id, json_object('missionName', json_extract(s.body, '$.name'))
      FROM starters s JOIN events e ON e.sequence IN (s.registered, s.launch)
        JOIN missions c ON c.id = s.parent AND c.kind = 'coordinator'
        JOIN mission_members a ON a.mission_id = c.id
      WHERE json_valid(s.body)
      """)
  }

  /// Each old adoption queued a notice to the new parent then one to the former parent in
  /// the same transaction. Those two kinds are never moved during subsequent adoptions.
  private func restoreAdoptions() throws {
    try run(
      """
      WITH changes AS (
        SELECT e.sequence, e.record_id, n.agent_id AS successor, f.agent_id AS former
        FROM events e
          JOIN events en ON en.sequence = e.sequence + 1 AND en.kind = 'inbox.queued'
          JOIN events ef ON ef.sequence = e.sequence + 2 AND ef.kind = 'inbox.queued'
          JOIN inbox_items n ON n.id = en.record_id JOIN inbox_items f ON f.id = ef.record_id
        WHERE e.kind = 'mission.adopted'
          AND CASE WHEN json_valid(n.header) AND json_valid(f.header) THEN
            json_extract(n.header, '$.kind') = 'mission_adopted' AND json_extract(n.header, '$.mission') = e.record_id
            AND json_extract(f.header, '$.kind') = 'mission_reassigned'
            AND json_extract(f.header, '$.mission') = e.record_id
          END),
      sides AS (
        SELECT sequence, former AS agent, 'out' AS direction, successor AS other FROM changes
        UNION ALL SELECT sequence, successor, 'in', former FROM changes)
      INSERT INTO coordinator_events
      SELECT c.id, s.sequence, s.agent, json_object('direction', s.direction, 'otherAgent', s.other)
      FROM sides s JOIN mission_members a ON a.agent_id = s.agent AND a.agent_id != ''
        JOIN missions c ON c.id = a.mission_id AND c.kind = 'coordinator'
      """)
  }
}
