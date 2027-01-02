import Foundation
import ProwlCLIShared

/// The person makes an agent the parent of a Mission whose parent is gone (docs-ai 103.037).
nonisolated struct MissionAdoption {
  /// The tasks that have a new giver.
  let tasks: [AgentDispatchSnapshot]
  /// The one for the former parent is not here: it has no pane, and reads the item when it is back.
  let notice: TaskNotice
}

/// What moves to the new parent. The person sees it before the decision.
nonisolated struct MissionHandover: Equatable {
  struct Child: Equatable {
    /// A later Mission can have the same name.
    let id: String
    let name: String
  }

  /// The open brief, also when its result waits.
  var brief: String?
  /// The result of the brief that has no decision.
  var result: InboxItem.TaskVersion?
  /// The open questions to the parent, the oldest first.
  var questions: [String] = []
  /// All open Missions below it, from the top down.
  var childMissions: [Child] = []
}

extension CoordinationStore {
  func handover(of mission: MissionRecord) throws -> MissionHandover {
    guard case .agent(let parent) = mission.parent else { return .init() }
    var handover = MissionHandover()
    var level = try childMissions(of: mission.id)
    while !level.isEmpty {
      handover.childMissions += level.map { .init(id: $0.id, name: $0.name) }
      level = try level.flatMap { try childMissions(of: $0.id) }
    }
    if let brief = try currentBrief(of: mission.id) {
      handover.brief = brief.record.id
      if brief.record.state == .completed, let task = brief.binding?.task {
        handover.result = .init(id: brief.record.id, assignment: task.assignment, submission: task.number)
      }
    }
    handover.questions = try openQuestions(to: parent, from: mission.id)
    return handover
  }

  /// A resume can bring the parent back at each moment, so its parent is not lost while one runs.
  func hasLostParent(_ mission: MissionRecord) throws -> Bool {
    guard case .agent(let parent) = mission.parent else { return false }
    return try isAway(agentID: parent) && !resumingMissions.contains(mission.id)
  }

  /// Writes nothing, so the app can use it for the list of the agents. `adoptMission` decides.
  func checkAdoption(of mission: MissionRecord, by agentID: String) throws {
    guard ![.starting, .closed].contains(mission.state) else { throw MissionRefusal.wrongState(mission.state) }
    guard try hasLostParent(mission) else { throw MissionRefusal.parentNotGone(mission.id) }
    guard let agent = try agent(id: agentID), agent.state == .live, agent.sessionID != nil,
      inboxPane(for: agentID) != nil
    else { throw MissionRefusal.parentNotDurable }
    var levels = 0
    if let member = try missionMember(agentID: agentID) {
      guard try !isInTree(member.missionID, of: mission.id) else { throw MissionRefusal.parentInTree(mission.id) }
      guard let above = try self.mission(id: member.missionID) else { throw MissionRefusal.notFound }
      guard above.state != .closed else { throw MissionRefusal.parentClosed(above.id) }
      levels = try missionDepth(above.id)
    } else if let coordinator = try missionID(ofCoordinator: agentID) {
      levels = try missionDepth(coordinator)
    } else {
      // It becomes a coordinator, which is a level too.
      levels = 1
    }
    guard try levels + missionHeight(mission.id) <= MissionLimits.depth else { throw MissionRefusal.depthLimit }
  }

  /// Moves the Mission with all that waits for its parent, or changes nothing. The log and the old answers stay.
  func adoptMission(_ id: String, by agentID: String, actor: String) throws -> MissionAdoption {
    guard let mission = try mission(id: id) else { throw MissionRefusal.notFound }
    try checkAdoption(of: mission, by: agentID)
    guard case .agent(let former) = mission.parent, let pane = inboxPane(for: agentID) else {
      throw MissionRefusal.parentNotGone(id)
    }
    let handover = try handover(of: mission)
    var item = InboxItem(id: UUID().uuidString, kind: .missionAdopted, sender: "Prowl", wake: true)
    item.missionID = id
    var farewell = InboxItem(id: UUID().uuidString, kind: .missionReassigned, sender: "Prowl", wake: true)
    farewell.missionID = id
    // The brief is a task that a member of that Mission gave, so it is open work there.
    let seat = try handover.brief == nil ? nil : missionMember(agentID: agentID)
    let own = try seat.flatMap { try self.mission(id: $0.missionID) }
    let body = Self.adoptionText(mission, handover, own: own)
    try writeBody(body) { name in
      let now = Date()
      try database.run(
        """
        UPDATE missions SET parent_mission = ?1, parent_agent = ?2, changed = ?3,
          body = json_set(body, '$.formerParents', json(?4))
        WHERE id = ?5 AND parent_agent = ?6
        """,
        [
          try missionID(ofParent: agentID, at: now), agentID, String(now.timeIntervalSinceReferenceDate),
          try Self.list(formerParents(of: id).filter { $0 != agentID && $0 != former } + [former]), id, former,
        ])
      try requireChange()
      if let brief = handover.brief { try moveBrief(brief, from: former, to: (agentID, pane)) }
      try moveQuestions(handover.questions, about: handover.brief, from: former, to: agentID)
      try retireParentNotices(of: id, former: former, parent: agentID)
      try moveInbox(of: id, brief: handover.brief, from: former, to: agentID)
      try event("mission.adopted", id: id, actor: actor, at: now, history: .init(otherAgent: former))
      try insertInbox(item, for: agentID, name: name, actor: actor)
      try insertInbox(farewell, for: former, name: "", actor: actor)
    }
    missionListChanged()
    return .init(
      tasks: try [handover.brief].compactMap { try $0.flatMap { try dispatch(id: $0) } },
      notice: .init(recipient: agentID, item: item, body: body))
  }

  /// The agent was the parent, and the person gave the Mission to a different one.
  func parentChange(of missionID: String, for agentID: String) throws -> MissionRefusal? {
    guard let mission = try mission(id: missionID), mission.parent != .agent(agentID: agentID),
      try formerParents(of: missionID).contains(agentID), case .agent(let parent) = mission.parent
    else { return nil }
    return .parentChanged(mission: missionID, parent: parent, pane: inboxPane(for: parent))
  }

  func parentChange(ofTask id: String, at pane: UUID) throws -> MissionRefusal? {
    guard let agent = inboxOwner(at: pane), let task = try dispatch(id: id)?.binding?.task, task.isBrief == true,
      let mission = task.mission
    else { return nil }
    return try parentChange(of: mission, for: agent)
  }

  func parentChange(ofQuestion id: String, for agentID: String) throws -> MissionRefusal? {
    guard
      let asker = try database.run("SELECT asker FROM questions WHERE id = ?", [id]).first?.first,
      let member = try missionMember(agentID: asker)
    else { return nil }
    return try parentChange(of: member.missionID, for: agentID)
  }

  // MARK: - Parts of the transaction

  /// A reminder about the result belongs to the former parent, so the rule starts again.
  private func moveBrief(_ id: String, from former: String, to parent: (agentID: String, pane: UUID)) throws {
    let held = try dispatches(
      where: """
        state = 'pending' AND json_extract(binding, '$.agent_id') = ? AND json_extract(binding, '$.task') IS NOT NULL
        """, [parent.agentID])
    let serves = held.count == 1 ? held[0] : held.first { $0.binding?.task?.isBrief == true }
    try database.run(
      """
      UPDATE dispatches SET binding = json_set(json_remove(binding, '$.task.serves'),
        '$.task.giver', ?1, '$.task.giverAgentID', ?2)
      WHERE id = ?3 AND json_extract(binding, '$.task.giverAgentID') = ?4
      """, [TaskParty.pane(parent.pane).stored, parent.agentID, id, former])
    try requireChange()
    if let serves {
      try database.run(
        "UPDATE dispatches SET binding = json_set(binding, '$.task.serves', ?) WHERE id = ?", [serves.record.id, id])
    }
    try database.run(
      """
      DELETE FROM nudges WHERE record_id = ?1
        AND EXISTS (SELECT 1 FROM dispatches WHERE id = ?1 AND state = 'completed')
      """, [id])
  }

  /// The former parent can also have asked: it passed a question on, or it asked about the brief.
  private func moveQuestions(
    _ questions: [String], about brief: String?, from former: String, to parent: String
  ) throws {
    for id in questions {
      try database.run("UPDATE questions SET receiver = ? WHERE id = ? AND state = 'open'", [parent, id])
      try requireChange()
      try clearNudge(id)
    }
    let asked = try database.run(
      """
      SELECT id, receiver, state, reply_id FROM questions WHERE asker = ?1 AND (
        (parent_id != '' AND parent_id IN (SELECT value FROM json_each(?2)))
        OR (state = 'open' AND task_id != '' AND task_id = ?3))
      ORDER BY rowid
      """, [former, try Self.list(questions), brief ?? ""])
    for row in asked {
      if row[2] == QuestionReceipt.State.open.rawValue, row[1] == parent {
        // The new parent is the one who was asked. It has the original question or the result now.
        try database.run("UPDATE questions SET state = 'withdrawn' WHERE id = ?", [row[0]])
        try event("question.withdrawn", id: row[0], actor: Self.actor)
      }
      try database.run("UPDATE questions SET asker = ? WHERE id = ?", [parent, row[0]])
      if !row[3].isEmpty { try moveItem(row[3], to: parent) }
    }
  }

  /// An unread notice about an earlier change of the parent is not correct now.
  private func retireParentNotices(of missionID: String, former: String, parent: String) throws {
    try database.run(
      """
      UPDATE inbox_items SET header = json_set(header, '$.historical', json('true'))
      WHERE json_extract(header, '$.mission') = ?1 AND json_extract(header, '$.state') != 'read'
        AND ((agent_id = ?2 AND json_extract(header, '$.kind') = 'mission_adopted')
          OR (agent_id = ?3 AND json_extract(header, '$.kind') = 'mission_reassigned'))
      """, [missionID, former, parent])
  }

  /// The items keep their IDs and are not typed again: the notice of the adoption names what waits.
  private func moveInbox(of missionID: String, brief: String?, from former: String, to parent: String) throws {
    let items = try database.run(
      """
      SELECT i.id FROM inbox_items i WHERE i.agent_id = ?1
        AND json_extract(i.header, '$.kind') NOT IN ('reminder', 'mission_adopted', 'mission_reassigned') AND (
        EXISTS (SELECT 1 FROM questions q WHERE q.id = i.id AND q.state = 'open' AND q.receiver = ?2)
        OR (json_extract(i.header, '$.state') != 'read' AND json_extract(i.header, '$.mission') = ?3)
        OR (json_extract(i.header, '$.kind') = 'submission' AND EXISTS (
          SELECT 1 FROM dispatches d WHERE d.id = ?4 AND d.id = json_extract(i.header, '$.task.id')
            AND d.state = 'completed'
            AND json_extract(d.binding, '$.task.assignment') = json_extract(i.header, '$.task.assignment')
            AND json_array_length(d.binding, '$.task.submissions') = json_extract(i.header, '$.task.submission')))
        OR (json_extract(i.header, '$.state') != 'read' AND ?4 != '' AND json_extract(i.header, '$.task.id') = ?4))
      ORDER BY i.rowid
      """, [former, parent, missionID, brief ?? ""])
    for row in items { try moveItem(row[0], to: parent) }
  }

  private func moveItem(_ id: String, to agentID: String) throws {
    try database.run(
      "UPDATE inbox_items SET agent_id = ?, header = json_set(header, '$.state', 'delivered') WHERE id = ?",
      [agentID, id])
    try requireChange()
  }

  // MARK: - Queries

  private func openQuestions(to parent: String, from missionID: String) throws -> [String] {
    try database.run(
      """
      SELECT id FROM questions WHERE receiver = ? AND state = 'open'
        AND asker IN (SELECT agent_id FROM mission_members WHERE mission_id = ? AND agent_id != '')
      ORDER BY rowid
      """, [parent, missionID]
    ).map { $0[0] }
  }

  private func formerParents(of missionID: String) throws -> [String] {
    try database.run(
      "SELECT value FROM missions m, json_each(m.body, '$.formerParents') WHERE m.id = ? ORDER BY key", [missionID]
    ).map { $0[0] }
  }

  private func missionID(ofCoordinator agentID: String) throws -> String? {
    try database.run("SELECT mission_id FROM mission_members WHERE agent_id = ?", [agentID]).first?.first
  }

  /// The Mission is `root` or below it.
  private func isInTree(_ id: String, of root: String) throws -> Bool {
    try !database.run("\(Self.tree) SELECT 1 FROM down WHERE id = ?2", [root, id]).isEmpty
  }

  /// The levels from this Mission to the lowest one that is not closed.
  private func missionHeight(_ id: String) throws -> Int {
    let rows = try database.run("\(Self.tree) SELECT max(level) FROM down", [id])
    guard let height = rows.first?.first.flatMap(Int.init) else { throw Failure.invalidRecord }
    return height
  }

  private static let tree = """
    WITH RECURSIVE down(id, level) AS (
      SELECT ?1, 1
      UNION SELECT m.id, down.level + 1 FROM missions m JOIN down ON m.parent_mission = down.id
      WHERE m.state != 'closed')
    """

  private static func list(_ values: [String]) throws -> String {
    guard let text = String(data: try JSONEncoder().encode(values), encoding: .utf8) else {
      throw Failure.invalidRecord
    }
    return text
  }

  private static func adoptionText(
    _ mission: MissionRecord, _ handover: MissionHandover, own: MissionRecord?
  ) -> String {
    var lines = [
      "The person made you the parent of the Mission \(mission.id) (\(mission.name)). Its former parent is gone.",
      "You give it work, answer its lead, and decide about its results. Read its state first:",
      "prowl mission status \(mission.id)",
    ]
    if let brief = handover.brief {
      lines.append("Its brief, which is your task to it now: prowl task read \(brief)")
    } else {
      lines.append(
        "It has no open brief. To give it work: prowl mission assign lead --mission \(mission.id) --prompt -")
    }
    if let result = handover.result {
      lines.append(
        "A result of this brief waits for your decision (assignment \(result.assignment), submission "
          + "\(result.submission ?? 0)). Verify it, then accept it or return it with a reason.")
    }
    if let own {
      lines.append(
        "Until you accept this brief, it is also open work of your own Mission \(own.id) (\(own.name)): "
          + "that Mission cannot report its result before.")
    }
    if !handover.questions.isEmpty {
      lines.append("These questions wait for your answer:")
      lines += handover.questions.map { "prowl inbox read \($0)" }
    }
    return lines.joined(separator: "\n")
  }
}
