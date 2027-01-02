import Foundation
import ProwlCLIShared

/// Timeline access follows the coordinator at the event, never the current parent of a Mission.
/// In particular a handover moves some inbox items without granting access to earlier events.
extension CoordinationStore {
  private typealias Timeline = MissionTimelinePayload

  func timeline(_ input: MissionTimelineInput, caller: MissionCaller) throws -> MissionTimelinePayload {
    if let error = input.validationErrorMessage { throw CommandFailure(CLIErrorCode.invalidArgument, error) }
    let denied = CommandFailure(
      CLIErrorCode.missionNotPermitted, "Only the person or the coordinator in its own pane can read this history.")
    let owner: String?
    switch caller {
    case .person: owner = nil
    case .agent(let party, isItself: true):
      guard let id = party.agentID, !id.isEmpty, input.agentID == nil || input.agentID == id else { throw denied }
      owner = id
    default: throw denied
    }

    // Resolve selectors before paging so that a page of one match never changes the response shape.
    let missing = CommandFailure(CLIErrorCode.missionNotFound, "No coordinator matches this ID.")
    if let id = input.coordinatorID {
      let rows = try database.run(
        "SELECT agent_id FROM coordinator_events WHERE coordinator_id = ? ORDER BY sequence DESC LIMIT 1", [id])
      if let owner, rows.first?.first != owner { throw denied }
      guard !rows.isEmpty else { throw missing }
      return try history(of: id, page: input)
    }

    if let id = input.agentID {
      // An old binding is searchable by the person but cannot authorize a previous agent after Retry.
      let matches = try database.run(
        """
        SELECT DISTINCT coordinator_id FROM coordinator_events a WHERE agent_id = ?1 AND agent_id != ''
          AND (?2 = '' OR (SELECT agent_id FROM coordinator_events h WHERE h.coordinator_id = a.coordinator_id
            ORDER BY h.sequence DESC LIMIT 1) = ?2)
        LIMIT 2
        """, [id, owner ?? ""])
      if matches.isEmpty { throw missing }
      if matches.count == 1 { return try history(of: matches[0][0], page: input) }
    }
    return try coordinatorIndex(for: owner, page: input)
  }

  // Version 12 already records changes of ownership and the ordered submissions of each brief.
  // Count every submission before filtering by owner or cursor. A result and the decision about it
  // can be on opposite sides of a handover. A missing handover row must still end the previous span.
  private static let missionHistory = """
    WITH steps AS (
      SELECT sequence, kind, record_id AS mission, NULL AS task
      FROM events WHERE kind IN ('mission.registered', 'mission.adopted', 'mission.completed',
        'mission.closed', 'mission.reopened')
      UNION ALL
      SELECT e.sequence, e.kind, json_extract(d.binding, '$.task.mission'), d.id
      FROM events e JOIN dispatches d ON d.id = e.record_id
      WHERE e.kind IN ('dispatch.completed', 'dispatch.returned', 'dispatch.accepted',
        'dispatch.voided', 'dispatch.cancelled')
        AND CASE WHEN json_valid(d.binding) THEN json_extract(d.binding, '$.task.isBrief') = 1 END),
    numbered AS (
      SELECT *, max(CASE WHEN kind IN ('mission.registered','mission.adopted') THEN sequence END)
          OVER (PARTITION BY mission ORDER BY sequence) AS boundary,
        count(*) FILTER (WHERE kind = 'dispatch.completed') OVER (PARTITION BY task ORDER BY sequence) AS submission
      FROM steps),
    owners AS (
      SELECT h.sequence, h.coordinator_id FROM coordinator_events h JOIN events e USING(sequence)
      WHERE e.kind = 'mission.registered'
        OR (e.kind = 'mission.adopted' AND json_extract(h.detail,'$.direction') = 'in')),
    changes AS (
      SELECT n.*, o.coordinator_id FROM numbered n LEFT JOIN owners o ON o.sequence = n.boundary
      WHERE n.kind NOT IN ('mission.registered', 'mission.adopted'))
    """

  /// Only the person can learn about gaps. Do not attach their content to either side.
  private func missingOwners() throws -> Int? {
    let rows = try database.run(
      """
      \(Self.missionHistory)
      SELECT count(*) FROM changes c JOIN missions m ON m.id = c.mission
      LEFT JOIN missions parent ON parent.id = m.parent_mission
      WHERE c.coordinator_id IS NULL
        AND (parent.kind = 'coordinator' OR c.mission IN (
          SELECT e.record_id FROM coordinator_events h JOIN events e USING(sequence)
          WHERE e.kind IN ('mission.registered','mission.adopted')))
        AND (c.boundary IS NULL OR c.boundary NOT IN (
          SELECT h.sequence FROM coordinator_events h
          JOIN mission_members a ON a.agent_id = json_extract(h.detail, '$.otherAgent') AND a.agent_id != ''
          JOIN missions team ON team.id = a.mission_id AND team.kind = 'team'
          WHERE json_extract(h.detail, '$.direction') = 'out'))
      """)
    guard let count = rows.first?.first.flatMap(Int.init) else { throw Failure.invalidRecord }
    return count > 0 ? count : nil
  }

  private typealias AgentNames = [String: (span: ClosedRange<Int>, name: String?)]

  // Startup retires live agents before profile names are available. Only the name can come
  // from an earlier event. The pane and the actor belong to the event itself.
  private func named(
    _ agent: AgentIdentity?, at sequence: Int, using names: inout AgentNames
  ) throws -> AgentIdentity? {
    guard let agent, let id = agent.agentID, (agent.name ?? "").isEmpty else { return agent }
    if names[id]?.span.contains(sequence) != true {
      let row = try database.run(
        """
        SELECT sequence, json_extract(detail, '$.name') FROM coordinator_events
        WHERE agent_id = ? AND agent_id != '' AND sequence < CAST(? AS INTEGER)
          AND json_extract(detail, '$.name') != ''
        ORDER BY sequence DESC LIMIT 1
        """, [id, String(sequence)]
      ).first
      let start = row.flatMap { Int($0[0]) } ?? 0
      names[id] = (start...sequence, row?[1])
    }
    return AgentIdentity(agentID: id, paneID: agent.paneID, name: names[id]?.name)
  }

  private func coordinatorIndex(for owner: String?, page: MissionTimelineInput) throws -> Timeline {
    let rows = try database.run(
      """
      \(Self.missionHistory),
      updated AS (SELECT coordinator_id, max(sequence) AS last FROM changes GROUP BY coordinator_id),
      bounds AS (
        SELECT coordinator_id, min(sequence) AS first, max(sequence) AS last
        FROM coordinator_events
        WHERE ?1 = '' OR coordinator_id IN (
          SELECT coordinator_id FROM coordinator_events WHERE agent_id = ?1 AND agent_id != '')
        GROUP BY coordinator_id HAVING min(sequence) > CAST(?2 AS INTEGER))
      SELECT b.coordinator_id, b.first, start.time, latest.kind, h.agent_id, h.detail,
        coalesce((SELECT r.detail FROM coordinator_events r JOIN events e USING(sequence)
          WHERE r.coordinator_id = b.coordinator_id AND
            (e.kind IN ('coordinator.registered','coordinator.retried') OR json_extract(r.detail,'$.noRequest') = 1)
          ORDER BY r.sequence DESC LIMIT 1), '{}'), b.last
      FROM bounds b JOIN events start ON start.sequence = b.first LEFT JOIN updated u USING(coordinator_id)
      JOIN events latest ON latest.sequence = max(b.last, coalesce(u.last, 0))
      JOIN coordinator_events h ON h.coordinator_id = b.coordinator_id AND h.sequence = b.last
      WHERE ?3 = '' OR h.agent_id = ?3
      ORDER BY b.first LIMIT CAST(?4 AS INTEGER)
      """, [page.agentID ?? owner ?? "", String(page.after), owner ?? "", String(page.limit + 1)])
    var entries: [Timeline.Coordinator] = []
    var names = AgentNames()
    var bytes = 0
    for row in rows.prefix(page.limit) {
      guard let first = Int(row[1]), let time = Double(row[2]), let last = Int(row[7]) else {
        throw Failure.invalidRecord
      }
      let detail = try JSONDecoder().decode(CoordinatorEventDetail.self, from: Data(row[5].utf8))
      let preview = try requestPreview(row[6])
      bytes += preview.utf8.count
      if bytes > WorkflowSizeLimits.contentPage && !entries.isEmpty { break }
      let agent = try named(detail.identity(row[4]), at: last, using: &names)
      entries.append(
        Timeline.Coordinator(
          coordinatorID: row[0], sequence: first, time: Self.eventTime(Date(timeIntervalSinceReferenceDate: time)),
          agent: agent, lastEvent: row[3], requestPreview: preview))
    }
    let missing = owner == nil && page.agentID == nil && page.after == 0 ? try missingOwners() : nil
    return Timeline(
      coordinators: entries, next: rows.count > entries.count ? entries.last?.sequence : nil,
      missingOwnership: missing)
  }

  /// Resolve only visible rows. A retry replaces the preview even if its file went missing.
  private func requestPreview(_ json: String) throws -> String {
    let detail = try JSONDecoder().decode(CoordinatorEventDetail.self, from: Data(json.utf8))
    if detail.noRequest == true { return "No request was submitted." }
    guard let file = detail.request else { return "The original request is unavailable." }
    guard let text = try? readBody(file), let line = NewMissionRequest.firstLine(of: text) else {
      return "The text of this event is unavailable."
    }
    return NewMissionRequest.shortTitle(line)
  }

  private func history(of id: String, page: MissionTimelineInput) throws -> Timeline {
    let rows = try database.run(
      """
      \(Self.missionHistory),
      history AS (
        SELECT sequence, agent_id, detail, NULL AS mission, NULL AS task, NULL AS submission
        FROM coordinator_events WHERE coordinator_id = ?1 AND sequence > CAST(?2 AS INTEGER)
        UNION ALL
        SELECT sequence, '', '{}', mission, task,
          CASE WHEN kind != 'dispatch.cancelled' THEN submission END FROM changes
        WHERE coordinator_id = ?1 AND sequence > CAST(?2 AS INTEGER)
        ORDER BY sequence LIMIT CAST(?3 AS INTEGER))
      SELECT h.sequence, e.time, e.kind, e.actor, e.actor_agent, coalesce(h.mission, e.record_id), h.agent_id, h.detail,
        coalesce(q.reply_id, ''), coalesce(i.body, ''),
        coalesce(CASE WHEN json_valid(m.body) THEN json_extract(m.body, '$.name') END, ''),
        coalesce(h.task, ''), coalesce(h.submission, ''),
        coalesce(CASE WHEN h.submission > 0 THEN
          json_extract(d.binding, '$.task.submissions[' || (h.submission - 1) || ']') END, ''),
        coalesce(peer.detail, '{}'),
        CASE WHEN e.kind = 'mission.started' AND json_extract(h.detail, '$.reason') = 'new_task'
          THEN NOT EXISTS (
            SELECT 1 FROM coordinator_events bound WHERE bound.coordinator_id = ?1
              AND bound.sequence = h.sequence - 1 AND json_extract(bound.detail, '$.missionID') = e.record_id)
          ELSE 0 END
      FROM history h JOIN events e USING(sequence)
      LEFT JOIN missions m ON m.id = coalesce(h.mission, e.record_id) AND m.kind = 'team'
      LEFT JOIN dispatches d ON d.id = h.task
      LEFT JOIN coordinator_events peer ON e.kind = 'mission.adopted' AND peer.sequence = e.sequence
        AND peer.agent_id != '' AND peer.agent_id = json_extract(h.detail, '$.otherAgent')
      LEFT JOIN questions q ON q.id = e.record_id AND e.kind GLOB 'question.*'
      LEFT JOIN inbox_items i ON i.id =
        CASE WHEN e.kind IN ('question.answered','question.late') THEN q.reply_id ELSE q.id END
      ORDER BY h.sequence
      """, [id, String(page.after), String(page.limit + 1)])
    var events: [Timeline.Event] = []
    // A page of large messages can exceed the socket frame. Keep each body whole and always make progress.
    var bytes = 0
    for row in rows.prefix(page.limit) {
      let event = try timelineEvent(row)
      bytes += event.text?.utf8.count ?? 0
      if bytes > WorkflowSizeLimits.contentPage && !events.isEmpty { break }
      events.append(event)
    }
    // Walk backwards so a single indexed lookup covers a whole run of unnamed events,
    // including a page of migrated rows with no earlier name at all.
    var names = AgentNames()
    for index in events.indices.reversed() {
      let event = events[index]
      events[index].agent = try named(event.agent, at: event.sequence, using: &names)
    }
    return Timeline(coordinatorID: id, events: events, next: events.count < rows.count ? events.last?.sequence : nil)
  }

  private func timelineEvent(_ row: [String]) throws -> Timeline.Event {
    guard let sequence = Int(row[0]), let seconds = Double(row[1]) else { throw Failure.invalidRecord }
    let detail = try JSONDecoder().decode(CoordinatorEventDetail.self, from: Data(row[7].utf8))
    var event = Timeline.Event(
      sequence: sequence, time: Self.eventTime(Date(timeIntervalSinceReferenceDate: seconds)), kind: row[2],
      actor: row[3])
    if !row[4].isEmpty {
      event.actorAgent = try JSONDecoder().decode(AgentIdentity.self, from: Data(row[4].utf8))
    } else if event.actor.hasPrefix("pane:"), let pane = UUID(uuidString: String(event.actor.dropFirst(5))) {
      event.actorAgent = AgentIdentity(paneID: pane.uuidString)
    }
    event.noRequest = detail.noRequest
    event.missingRequest = detail.missingRequest
    event.missingFailure = detail.missingFailure
    event.reason = detail.eventReason
    var file = detail.request
    if !row[11].isEmpty {
      event.missionID = row[5]
      event.missionName = row[10].isEmpty ? nil : row[10]
      event.taskID = row[11]
      event.submission = Int(row[12])
      file = try event.submissionFile(row[13])
    } else if event.kind == "dispatch.bound" || event.kind.hasPrefix("mission.") {
      file = try missionDetails(for: &event, row: row, detail: detail)
    } else if event.kind.hasPrefix("question.") {
      event.questionID = row[5]
      switch event.kind {
      case "question.asked", "question.forwarded": file = row[9]
      case "question.answered", "question.late":
        if !row[8].isEmpty { event.replyID = row[8] }
        file = row[9]
      default: break
      }
    } else {
      event.agent = detail.identity(row[6])
    }
    if let file {
      event.text = try? readBody(file)
      if event.text == nil { event.textUnavailable = true }
    }
    return event
  }

  private func missionDetails(
    for event: inout Timeline.Event, row: [String], detail: CoordinatorEventDetail
  ) throws -> String? {
    if event.kind == "dispatch.bound" {
      event.missionID = detail.missionID
      event.taskID = row[5]
      event.missionName = detail.missionName
    } else {
      event.missionID = row[5]
      event.missionName = detail.missionName ?? (row[10].isEmpty ? nil : row[10])
      event.direction = detail.direction
      if let other = detail.otherAgent {
        let peer = try JSONDecoder().decode(CoordinatorEventDetail.self, from: Data(row[14].utf8))
        event.otherAgent = peer.identity(other)
      }
    }
    // Older stores linked the restart but not the binding immediately before it.
    if row[15] == "1", detail.noBriefText != true { event.missingBrief = true }
    guard event.kind == "mission.registered" || event.kind == "dispatch.bound" else { return nil }
    if detail.brief == nil { event.missingBrief = true }
    return detail.brief
  }
}

extension CoordinationStore.CoordinatorEventDetail {
  fileprivate var eventReason: String? {
    switch failure {
    case .launch(let message): message
    case .quit: "quit"
    case .ended: "ended"
    case nil: reason
    }
  }

  fileprivate func identity(_ id: String) -> AgentIdentity? {
    id.isEmpty ? nil : AgentIdentity(agentID: id, paneID: paneID, name: name)
  }
}

extension MissionTimelinePayload.Event {
  /// A return has its own body. Never use the current result or reason for an older submission.
  fileprivate mutating func submissionFile(_ json: String) throws -> String? {
    struct Submission: Decodable {
      let body: String
      let returnBody: String?
      let outcome: String
    }
    guard kind == "dispatch.completed" || kind == "dispatch.returned" else { return nil }
    guard !json.isEmpty else { return "" }
    let value = try JSONDecoder().decode(Submission.self, from: Data(json.utf8))
    if kind == "dispatch.returned" { return value.returnBody ?? "" }
    outcome = value.outcome
    return value.body
  }
}
