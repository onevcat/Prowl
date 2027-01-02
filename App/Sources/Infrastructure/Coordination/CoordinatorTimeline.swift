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

  private func coordinatorIndex(for owner: String?, page: MissionTimelineInput) throws -> Timeline {
    let rows = try database.run(
      """
      WITH bounds AS (
        SELECT coordinator_id, min(sequence) AS first, max(sequence) AS last
        FROM coordinator_events
        WHERE ?1 = '' OR coordinator_id IN (
          SELECT coordinator_id FROM coordinator_events WHERE agent_id = ?1 AND agent_id != '')
        GROUP BY coordinator_id HAVING min(sequence) > CAST(?2 AS INTEGER))
      SELECT b.coordinator_id, b.first, start.time, latest.kind, h.agent_id, h.detail
      FROM bounds b JOIN events start ON start.sequence = b.first JOIN events latest ON latest.sequence = b.last
      JOIN coordinator_events h ON h.coordinator_id = b.coordinator_id AND h.sequence = b.last
      WHERE ?3 = '' OR h.agent_id = ?3
      ORDER BY b.first LIMIT CAST(?4 AS INTEGER)
      """, [page.agentID ?? owner ?? "", String(page.after), owner ?? "", String(page.limit + 1)])
    let entries = try rows.prefix(page.limit).map { row in
      guard let first = Int(row[1]), let time = Double(row[2]) else { throw Failure.invalidRecord }
      let detail = try JSONDecoder().decode(CoordinatorEventDetail.self, from: Data(row[5].utf8))
      return Timeline.Coordinator(
        coordinatorID: row[0], sequence: first, time: Self.eventTime(Date(timeIntervalSinceReferenceDate: time)),
        agent: detail.identity(row[4]), lastEvent: row[3])
    }
    return Timeline(coordinators: entries, next: rows.count > page.limit ? entries.last?.sequence : nil)
  }

  private func history(of id: String, page: MissionTimelineInput) throws -> Timeline {
    let rows = try database.run(
      """
      SELECT h.sequence, e.time, e.kind, e.actor, e.actor_agent, e.record_id, h.agent_id, h.detail,
        coalesce(q.reply_id, ''), coalesce(i.body, ''),
        coalesce(CASE WHEN json_valid(m.body) THEN json_extract(m.body, '$.name') END, '')
      FROM coordinator_events h JOIN events e USING(sequence)
      LEFT JOIN missions m ON e.kind = 'mission.adopted' AND m.id = e.record_id AND m.kind = 'team'
      LEFT JOIN questions q ON q.id = e.record_id AND e.kind GLOB 'question.*'
      LEFT JOIN inbox_items i ON i.id =
        CASE WHEN e.kind IN ('question.answered','question.late') THEN q.reply_id ELSE q.id END
      WHERE h.coordinator_id = ? AND h.sequence > CAST(? AS INTEGER)
      ORDER BY h.sequence LIMIT CAST(? AS INTEGER)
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
    if event.kind.hasPrefix("mission.") {
      event.missionID = row[5]
      event.missionName = detail.missionName ?? (row[10].isEmpty ? nil : row[10])
      event.direction = detail.direction
      event.otherAgentID = detail.otherAgent
      if event.kind == "mission.registered" {
        file = detail.brief
        if file == nil { event.missingBrief = true }
      }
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
