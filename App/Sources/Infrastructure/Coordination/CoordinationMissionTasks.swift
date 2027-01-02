import Foundation
import ProwlCLIShared

/// The tasks of a Mission (docs-ai 103.029). A brief is the task that the parent gives to the lead. All other
/// tasks of the Mission serve one.
extension CoordinationStore {
  /// All tasks of the Mission, the oldest first.
  func missionTasks(of missionID: String) throws -> [AgentDispatchSnapshot] {
    try dispatches(where: "json_extract(binding, '$.task.mission') = ?", [missionID])
  }

  /// The brief that the lead works on or that waits for a decision. A Mission has at most one.
  func currentBrief(of missionID: String) throws -> AgentDispatchSnapshot? {
    try dispatches(
      where: """
        json_extract(binding, '$.task.mission') = ? AND json_extract(binding, '$.task.isBrief') = 1
          AND json_extract(binding, '$.task.decision') IS NULL AND state != 'abandoned'
        """, [missionID]
    ).last
  }

  /// The last brief in any state, for the retry of a report.
  func lastBrief(of missionID: String) throws -> AgentDispatchSnapshot? {
    try dispatches(
      where: """
        json_extract(binding, '$.task.mission') = ? AND json_extract(binding, '$.task.isBrief') = 1
        """, [missionID]
    ).last
  }

  func dispatches(where condition: String, _ values: [String]) throws -> [AgentDispatchSnapshot] {
    try database.run("SELECT id FROM dispatches WHERE \(condition) ORDER BY rowid", values)
      .compactMap { try dispatch(id: $0[0]) }
  }

  /// The checks of a new task, before anything is written.
  func admitTask(in missionID: String) throws {
    guard let mission = try mission(id: missionID) else { throw MissionRefusal.notFound }
    _ = try MissionMachine(state: mission.state).apply(.newTask)
    try willAssign(missionID)
  }

  /// Changes the state of the Mission in the transaction of the task that causes it.
  func advanceMission(
    _ id: String, _ event: MissionMachine.Event, actor: String, history: CoordinatorEventDetail? = nil
  ) throws {
    guard let mission = try mission(id: id) else { throw MissionRefusal.notFound }
    guard let state = try MissionMachine(state: mission.state).apply(event) else { return }
    // A second brief brings a completed Mission back to running. It keeps the original launch.
    try setState(state, of: id, actor: actor, history: history)
    // The person that accepts the result knows that the Mission is completed.
    if event == .accepted { try setSeen(TaskParty.isPerson(actor: actor), of: id) }
  }

  /// A task that never reached its member goes away. When it had started a completed Mission again, the Mission is
  /// completed as before: its last brief is then an accepted one.
  func undoMissionTask(in missionID: String, actor: String) throws {
    guard try mission(id: missionID)?.state == .running,
      try lastBrief(of: missionID)?.binding?.task?.decision == .accepted
    else { return }
    try setState(.completed, of: missionID, actor: actor)
  }

  /// Records the first delivery or the first read of each assignment. A result that is older than the task becomes
  /// void only here: a task that does not reach its member goes away, and the result then stays as it was.
  func missionTaskEvent(_ kind: String, id: String, actor: String, at time: Date) throws -> VoidResult? {
    var void: VoidResult?
    var withdrawals: [TaskNotice] = []
    try database.transaction {
      try addTaskEvent(kind, id: id, actor: actor)
      void = try resultBefore(taskID: id).flatMap { VoidResult(of: $0, at: time) }
      if let void { withdrawals = try self.void(void) }
    }
    withdrawals.forEach(offerQuestion)
    return void
  }

  /// The brief of the Mission, when it had its result before this task of a member.
  private func resultBefore(taskID: String) throws -> AgentDispatchSnapshot? {
    guard let task = try dispatch(id: taskID)?.binding?.task, let mission = task.mission, task.isBrief != true,
      let brief = try currentBrief(of: mission), brief.record.state == .completed
    else { return nil }
    let isNewer = try database.run(
      """
      SELECT 1 FROM events WHERE record_id = ? AND kind = 'dispatch.bound' AND sequence >
        (SELECT max(sequence) FROM events WHERE record_id = ? AND kind = 'dispatch.completed')
      """, [taskID, brief.record.id])
    return isNewer.isEmpty ? nil : brief
  }

  private func addTaskEvent(_ kind: String, id: String, actor: String) throws {
    let last = try database.run(
      """
      SELECT kind FROM events WHERE record_id = ?1 AND (kind = ?2 OR kind IN
        ('dispatch.bound', 'dispatch.returned', 'dispatch.moved', 'dispatch.resumed', 'dispatch.renewed'))
      ORDER BY sequence DESC LIMIT 1
      """, [id, kind]
    ).first?.first
    guard let last, last != kind else { return }
    try event(kind, id: id, actor: actor)
  }

  // MARK: - A member is gone

  /// The agent is a member of a Mission that is not closed. Its session can always start again, so it keeps its
  /// tasks when it is gone.
  func openMissionMember(agentID: String) throws -> MissionMember? {
    guard let member = try missionMember(agentID: agentID), let mission = try mission(id: member.missionID),
      mission.state != .closed
    else { return nil }
    return member
  }

  /// Something waits for this agent, so a new session of it has something to do.
  func hasOpenWork(agentID: String) throws -> Bool {
    try !interruptedDispatches(agentID: agentID).isEmpty
      || !obligations(of: agentID, hasBackgroundWork: false).isEmpty
  }

  /// One notice for each party that gave this member a task without a result, and for the parent when the lead is gone.
  func memberGoneNotices(memberID: String, reason: AgentRecord.GoneReason) throws -> [TaskNotice] {
    guard
      let row = try database.run("SELECT agent_id FROM mission_members WHERE id = ?", [memberID]).first,
      !row[0].isEmpty,
      let member = try missionMember(agentID: row[0]), let mission = try mission(id: member.missionID)
    else { return [] }
    let tasks = try dispatches(
      where: """
        json_extract(binding, '$.task.mission') = ? AND json_extract(binding, '$.agent_id') = ?
          AND json_extract(binding, '$.task.decision') IS NULL AND state IN ('pending', 'interrupted', 'gone')
        """, [mission.id, row[0]])
    // Without its lead a Mission stands still, also when the brief is submitted. A completed one has nothing to do.
    let needsLead = member.isLead && ![.completed, .closed].contains(mission.state)
    var givers = self.givers(of: tasks, startingWith: needsLead ? Self.receiverID(mission.parent) : nil)
    if try knowsMemberIsGone(row[0], in: mission.id) { givers.removeAll { $0 == Self.personID } }
    return givers.map { giver in
      var item = InboxItem(
        id: UUID().uuidString, kind: .memberGone, sender: "Prowl", senderAgentID: row[0], wake: true)
      item.missionID = mission.id
      return TaskNotice(
        recipient: giver, item: item,
        body: Self.memberGoneText(
          member, reason: reason,
          tasks: tasks.filter { $0.binding?.task?.giverID == giver }))
    }
  }

  /// The person got a notice, and the member had no session after it. A resume that fails again is no news.
  private func knowsMemberIsGone(_ agentID: String, in missionID: String) throws -> Bool {
    try !database.run(
      """
      SELECT 1 FROM inbox_items i JOIN events e ON e.record_id = i.id AND e.kind = 'inbox.queued'
      WHERE i.agent_id = ?1 AND json_extract(i.header, '$.kind') = 'member_gone'
        AND json_extract(i.header, '$.mission') = ?2 AND json_extract(i.header, '$.sender_agent_id') = ?3
        AND e.sequence > (SELECT coalesce(max(sequence), 0) FROM events
          WHERE record_id = ?3 AND kind IN ('agent.started', 'agent.resumed', 'agent.restarted'))
      LIMIT 1
      """, [Self.personID, missionID, agentID]
    ).isEmpty
  }

  /// The person can be one of them.
  func givers(of tasks: [AgentDispatchSnapshot], startingWith first: String?) -> [String] {
    tasks.compactMap { $0.binding?.task?.giverID }.reduce(into: first.map { [$0] } ?? []) { givers, giver in
      if !givers.contains(giver) { givers.append(giver) }
    }
  }

  private static func memberGoneText(
    _ member: MissionMember, reason: AgentRecord.GoneReason, tasks: [AgentDispatchSnapshot]
  ) -> String {
    let cause =
      switch reason {
      case .paneClosed: "Its pane closed."
      case .agentExit: "Its agent ended."
      case .restart: "Prowl could not start it after the restart."
      }
    var lines = [
      "Member \(member.name) of Mission \(member.missionID) is gone. \(cause)",
      "It keeps its open tasks. To continue its session: \(member.assignCommand) --resume",
      "To give it a new session: \(member.assignCommand) --new",
    ]
    guard !tasks.isEmpty else { return lines.joined(separator: "\n") }
    lines.append("These tasks have no result:")
    for item in tasks {
      guard let task = item.binding?.task else { continue }
      let version = "\(item.record.id) --assignment \(task.assignment)"
      // A brief belongs to the lead, so it cannot move.
      if task.isBrief != true { lines.append("prowl task move \(version) --to <member>") }
      lines.append("prowl task cancel \(version)")
    }
    lines.append("Examine the worktree before you give the work to a different agent: a part of it can be there.")
    return lines.joined(separator: "\n")
  }

  // MARK: - Files

  /// The runtime reads the card from this file at each start of the member.
  func writeMissionCard(_ text: String, missionID: String, member: String) throws -> URL {
    let directory = missionDirectory(missionID)
    try storage.prepare(directory)
    let url = directory.appending(path: "card-\(member).md")
    try storage.validate(url, allowMissing: true)
    try Data(text.utf8).write(to: url, options: .atomic)
    return url
  }

  /// Only for a Mission that did not start.
  func removeMissionFiles(_ missionID: String) {
    let directory = missionDirectory(missionID)
    guard (try? storage.validate(directory)) != nil else { return }
    try? FileManager.default.removeItem(at: directory)
  }

  private func missionDirectory(_ missionID: String) -> URL {
    storage.baseURL.appending(path: "state/missions").appending(path: missionID)
  }
}
