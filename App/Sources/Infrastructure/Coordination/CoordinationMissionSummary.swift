import Foundation
import ProwlCLIShared

/// The facts of the summary of a Mission (docs-ai 103.036).
extension CoordinationStore {
  /// `needsYou` has the items of this Mission.
  func missionSummary(of mission: MissionRecord, needsYou: [NeedsYouItem]) throws -> MissionSummary? {
    MissionSummary(try missionFacts(of: mission, needsYou: needsYou))
  }

  func missionFacts(of mission: MissionRecord, needsYou: [NeedsYouItem]) throws -> MissionFacts {
    let members = try missionMembers(of: mission.id)
    let parentID = if case .agent(let agentID) = mission.parent { agentID } else { Self.personID }
    func party(_ agentID: String?) throws -> MissionSummary.Party {
      guard let agentID else { return .other }
      if let member = members.first(where: { $0.agentID == agentID }) { return Self.party(member) }
      if agentID == Self.personID { return .person }
      if let member = try missionMember(agentID: agentID), let other = try self.mission(id: member.missionID) {
        return .outside(member: member.name, mission: other.name)
      }
      return agentID == parentID ? .parent : .other
    }
    func returned(_ task: String) throws -> MissionFacts.ReturnedTask {
      .init(id: task, holder: try party(dispatch(id: task)?.binding?.agentID))
    }
    // A member that started a workflow can end its turn while the agent of a role works.
    var helped: Set<String> = []
    var unseenRoles: [MissionFacts.Role] = []
    var blockedRoles: [MissionFacts.Role] = []
    var failedRoles: [MissionFacts.Role] = []
    var idleRoles: [(role: MissionFacts.Role, startedBy: String)] = []
    for (pane, surfaceID) in try missionWorkflowPanes(of: mission.id) {
      let activity = try roleActivity(pane, in: surfaceID)
      let role = MissionFacts.Role(name: pane.role, surfaceID: surfaceID)
      if activity.launch == .unseen { unseenRoles.append(role) }
      if activity.isBlocked { blockedRoles.append(role) }
      if activity.failed { failedRoles.append(role) }
      guard let member = pane.startedBy else { continue }
      if activity.isWorking || activity.hasBackgroundWork || [.opening, .ready].contains(activity.launch) {
        helped.insert(member)
      } else if activity.launch != .unseen, try isOpen(pane) {
        idleRoles.append((role, member))
      }
    }
    func activity(_ member: MissionMember) -> MemberActivity {
      var activity = self.activity(of: member)
      if let id = member.agentID, helped.contains(id) { activity.hasBackgroundWork = true }
      return activity
    }
    let gates = try openGates(in: mission.id)
    let blocked = gates.first { gate in
      gate.state == .queued && members.contains { $0.agentID == gate.member && $0.state == .gone }
    }
    return MissionFacts(
      state: mission.state, parent: try party(parentID),
      isParentGone: try parentID != Self.personID && agent(id: parentID)?.state != .live, isSeen: mission.isSeen,
      pause: try pauseStatus(of: mission), ownPause: try ownPause(of: mission),
      mergeCloseReason: try mergeCloseReason(for: mission),
      interruption: try mission.state == .interrupted ? interruption(of: mission.id) : .quit,
      members: members.map {
        .init(agentID: $0.agentID, party: Self.party($0), state: $0.state, activity: activity($0))
      },
      tasks: try missionTaskFacts(of: mission.id, gates: gates, party: party),
      questions: try openQuestions(of: mission.id).compactMap { row in
        let isReturnLimit = row[2] == MissionQuestionKind.returnLimit.rawValue
        // Nobody can decide about a result until its gate ends.
        if isReturnLimit, gates.contains(where: { $0.task == row[3] }) { return nil }
        return .init(
          asker: try party(row[0]), receiver: try party(row[1]), returned: isReturnLimit ? try returned(row[3]) : nil)
      },
      items: try needsYou.compactMap { try fact(of: $0, party: party, returned: returned) },
      gateAttention: try gates.first { gate in
        guard let run = gate.run else { return false }
        return try workflowRun(id: run)?.state == "needs_attention"
      }?.workflow,
      gatePending: (blocked ?? gates.first)?.workflow,
      gateMemberGone: blocked.flatMap { gate in members.first { $0.agentID == gate.member }?.name },
      unseenRoles: unseenRoles, blockedRoles: blockedRoles, failedRoles: failedRoles,
      stoppedRoles: try idleRoles.filter { !helped.contains($0.startedBy) }.map {
        .init(role: $0.role, startedBy: try party($0.startedBy))
      },
      wasLeadGone: try mission.state == .interrupted && wasGoneBeforeQuit(members.first(where: \.isLead)),
      didLeadFail: try mission.state == .interrupted && didFailSinceQuit(members.first(where: \.isLead)),
      openWork: try openWork(of: mission.id))
  }

  /// What the agent of a workflow role does now. A short role can do its work and end before Prowl sees its agent, so
  /// after the end of the run nobody waits for its launch.
  func roleActivity(_ role: MissionWorkflowPane, in surfaceID: UUID?) throws -> MemberActivity {
    // A pane that is not there yet starts its agent.
    var activity = surfaceID.map(memberActivity) ?? .init(launch: .opening)
    if try !isOpen(role) { activity.launch = nil }
    return activity
  }

  /// The person can delete an ended run.
  private func isOpen(_ role: MissionWorkflowPane) throws -> Bool {
    try workflowRun(id: role.runID).map { $0.finishedAt == nil } ?? false
  }

  private func wasGoneBeforeQuit(_ member: MissionMember?) throws -> Bool {
    guard let id = member?.agentID, let reason = try agent(id: id)?.goneReason else { return false }
    return reason != .restart
  }

  private func didFailSinceQuit(_ member: MissionMember?) throws -> Bool {
    guard let member else { return false }
    return try !database.run(
      """
      SELECT 1 FROM events WHERE record_id = ?1 AND kind = 'member.start_failed' AND sequence >
        (SELECT coalesce(max(sequence), 0) FROM events WHERE record_id = ?2 AND kind = 'mission.interrupted') LIMIT 1
      """, [member.id, member.missionID]
    ).isEmpty
  }

  /// The last event that made the Mission `interrupted`.
  private func interruption(of missionID: String) throws -> MissionFacts.Interruption {
    let kind = try database.run(
      """
      SELECT kind FROM events
      WHERE record_id = ? AND kind IN ('mission.interrupted', 'mission.reopened', 'mission.resume_failed')
      ORDER BY sequence DESC LIMIT 1
      """, [missionID]
    ).first?.first
    return switch kind {
    case "mission.reopened": .reopen
    case "mission.resume_failed": .resume
    default: .quit
    }
  }

  private func fact(
    of item: NeedsYouItem, party: (String?) throws -> MissionSummary.Party,
    returned: (String) throws -> MissionFacts.ReturnedTask
  ) throws -> MissionFacts.Item? {
    switch item.kind {
    case .question(.judgment): .question(item.id, from: try party(item.agentID))
    case .question(.approval): .approval(item.id, from: try party(item.agentID))
    case .question(.returnLimit): .returnLimit(try returned(item.task?.id ?? ""))
    case .result: .result
    // The facts have the state of the lead, the gate and the pause.
    case .leadGone, .gate, .paused: nil
    }
  }

  private static func party(_ member: MissionMember) -> MissionSummary.Party {
    member.isLead ? .lead : .member(member.name)
  }

  /// The last brief, the tasks that serve it, and the briefs that members gave to child Missions.
  private func missionTaskFacts(
    of missionID: String, gates: [GateAttempt], party: (String?) throws -> MissionSummary.Party
  ) throws -> [MissionFacts.Task] {
    let tasks = try missionTasks(of: missionID)
    let brief = tasks.last { $0.binding?.task?.isBrief == true }
    let children = try database.run(
      """
      SELECT d.id FROM dispatches d JOIN mission_members m
        ON m.agent_id != '' AND m.agent_id = json_extract(d.binding, '$.task.giverAgentID') AND m.mission_id = ?1
      WHERE json_extract(d.binding, '$.task.isBrief') = 1 AND json_extract(d.binding, '$.task.mission') != ?1
        AND json_extract(d.binding, '$.task.decision') IS NULL AND d.state != 'abandoned' ORDER BY d.rowid
      """, [missionID]
    ).compactMap { try dispatch(id: $0[0]) }
    return try (tasks + children).compactMap { item in
      guard let binding = item.binding, let task = binding.task, task.decision != .cancelled,
        task.decision != .merged
      else { return nil }
      let isBrief = task.mission == missionID && task.isBrief == true
      guard !isBrief || item.record.id == brief?.record.id else { return nil }
      let isFinished = item.record.state == .completed
      if task.mission == missionID, !isBrief, isFinished, let brief, task.serves != brief.record.id { return nil }
      let state: MissionFacts.TaskState
      switch item.record.state {
      case .pending: state = .open
      case .interrupted, .gone: state = .interrupted
      case .completed:
        guard case .completed(_, let outcome, _, _, _) = item.record else { throw Failure.invalidRecord }
        state = task.decision == .accepted ? .accepted : .submitted(try result(outcome, of: task))
      case .abandoned: return nil
      }
      let child = task.mission == missionID ? nil : try task.mission.flatMap(mission(id:))
      return .init(
        id: item.record.id, isBrief: isBrief, holder: try child.map { .mission($0.name) } ?? party(binding.agentID),
        giver: try party(task.giverAgentID), state: state, wasAsked: try wasAskedAboutReturn(of: item.record.id, task),
        childPause: child.flatMap {
          guard $0.state != .closed, pauses.holds($0.id) else { return nil }
          return pauses.automatic.contains($0.id) ? .automatic : .person
        },
        gate: gates.first { $0.task == item.record.id }?.workflow)
    }
  }

  /// The party above ended its turn with no decision about this submission.
  private func wasAskedAboutReturn(of id: String, _ task: AgentDispatchBinding.Assignment) throws -> Bool {
    guard let number = task.number else { return false }
    return try !database.run(
      """
      SELECT 1 FROM questions q JOIN inbox_items i ON i.id = q.id
      WHERE q.task_id = ? AND q.state = 'no_answer' AND json_extract(i.header, '$.question_kind') = ?
        AND json_extract(i.header, '$.task.submission') = CAST(? AS INTEGER)
      """, [id, MissionQuestionKind.returnLimit.rawValue, String(number)]
    ).isEmpty
  }

  /// The accept of a brief has the same check.
  private func result(
    _ outcome: DispatchCompletionOutcome, of task: AgentDispatchBinding.Assignment
  ) throws -> MissionFacts.Result {
    guard outcome == .succeeded else { return .failed }
    guard task.isBrief == true, let mission = task.mission else { return .acceptable }
    return try openWork(of: mission).isEmpty ? .acceptable : .blocked
  }

  /// A question that somebody passed on waits at the last party of its chain, which can be in a different Mission.
  /// The asker is the last member of this Mission in the chain. When a member only got the question, for example the
  /// lead of the parent Mission, the asker is the member of the other Mission.
  private func openQuestions(of missionID: String) throws -> [[String]] {
    try database.run(
      """
      WITH RECURSIVE members AS (SELECT agent_id FROM mission_members WHERE mission_id = ?1 AND agent_id != ''),
      chain(last, receiver, id, parent_id, asker, depth) AS (
        SELECT q.id, q.receiver, q.id, q.parent_id, q.asker, 0 FROM questions q
        WHERE q.state = 'open' AND NOT EXISTS (
          SELECT 1 FROM questions child
          WHERE child.parent_id != '' AND child.parent_id = q.id AND child.state = 'open')
        UNION ALL
        SELECT c.last, c.receiver, q.id, q.parent_id, q.asker, c.depth + 1
        FROM chain c JOIN questions q ON c.parent_id != '' AND q.id = c.parent_id AND q.state = 'open'
      )
      SELECT c.asker, c.receiver, coalesce(json_extract(i.header, '$.question_kind'), ''),
        coalesce(json_extract(i.header, '$.task.id'), ''), min(c.depth)
      FROM chain c JOIN inbox_items i ON i.id = c.last
      WHERE c.asker IN members
        OR (c.depth = 0 AND c.receiver IN members
          AND c.asker IN (SELECT agent_id FROM mission_members WHERE agent_id != ''))
      GROUP BY c.last ORDER BY i.rowid
      """, [missionID])
  }
}
