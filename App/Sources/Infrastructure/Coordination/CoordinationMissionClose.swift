import Foundation
import ProwlCLIShared

/// What a close changed, for the owners of the live state.
nonisolated struct MissionClosure {
  var blockedMerges: [ReleasedMerge] = []
  var merged: AgentDispatchSnapshot?
  var cancelled: [AgentDispatchSnapshot] = []
  var notices: [TaskNotice] = []
}

/// The close of a Mission (docs-ai 103.035). `MissionCloser` ends its workflow runs and its panes.
extension CoordinationStore {
  /// The Missions and all their open child Missions, in the order of a close: the children first.
  func missionTrees(of roots: [MissionRecord]) throws -> [MissionRecord] {
    var seen: Set<String> = []
    var result: [MissionRecord] = []
    func include(_ mission: MissionRecord) throws {
      guard seen.insert(mission.id).inserted else { return }
      try childMissions(of: mission.id).forEach(include)
      result.append(mission)
    }
    try roots.forEach(include)
    return result
  }

  /// The open work that prevents a close, without the runs and the panes. `openWork(of:)` answers a different
  /// question: can the lead report?
  func openWorkBeforeClose(of missionID: String) throws -> [MissionOpenWorkItem] {
    let names = try missionMembers(of: missionID).reduce(into: [String: String]()) { names, member in
      if let id = member.agentID { names[id] = member.name }
    }
    return try undecidedTasks(of: missionID).map { item in
      let task = item.binding?.task
      return .init(
        kind: .task, id: item.record.id, assignment: task?.assignment,
        submission: item.record.state == .completed ? task?.number : nil)
    }
      + openGates(in: missionID).map(\.item)
      + openQuestions(of: missionID).map { .init(kind: .question, member: names[$0.receiver], id: $0.id) }
      + childMissions(of: missionID).map { .init(kind: .child, id: $0.id) }
  }

  /// Closes the Missions in one transaction. It cancels the tasks with no decision, withdraws the questions, and
  /// frees all places. The caller names each child Mission before its parent.
  @discardableResult
  func closeMissions(
    _ ids: [String], by closer: MissionParent = .person, actor: String,
    automatic: (activity: UUID, cause: MissionAutomaticClose)? = nil
  ) throws -> MissionClosure {
    var closure = MissionClosure()
    let reason = (name: UUID().uuidString, text: "The Mission of this task was closed.")
    let changes = try (automatic == nil ? ids : []).flatMap(undecidedTasks).compactMap { task in
      CoordinationMachine(snapshot: task).cancelled(reason: reason, at: Date()).map { (task.record.state, $0) }
    }
    func commit() throws {
      if let automatic {
        guard ids.count == 1, let id = ids.first else { throw Failure.invalidRecord }
        if let change = try settleIdleMission(id, activity: automatic.activity, cause: automatic.cause) {
          try saveTaskChange(change, from: .completed, actor: actor)
          closure.merged = change.snapshot
        }
      }
      for (state, change) in changes {
        try saveTaskChange(change, from: state, actor: actor)
        closure.cancelled.append(change.snapshot)
      }
      var members: Set<String> = []
      var parents: [(agentID: String, missionID: String)] = []
      for id in ids {
        guard let mission = try mission(id: id) else { throw MissionRefusal.notFound }
        let children = try childMissions(of: id).map(\.id)
        guard let state = try MissionMachine(state: mission.state).apply(.close(openChildren: children)) else {
          continue
        }
        let team = try missionMembers(of: id)
        members.formUnion(team.compactMap(\.agentID))
        for gate in try openGates(in: id) {
          try database.run(
            "UPDATE gate_attempts SET state = 'cancelled' WHERE task = ? AND submission = ? AND attempt = ?", gate.key)
          try event("gate.cancelled", id: gate.task, actor: actor)
        }
        if case .agent(let agentID) = mission.parent, mission.parent != closer { parents.append((agentID, id)) }
        // One withdrawal can end more than one of these questions.
        for question in try openQuestions(of: id) {
          closure.notices += try withdrawChain(from: self.question(id: question.id), actor: actor, caller: nil)
        }
        // A launch without a pane can never bind now.
        try database.run("DELETE FROM mission_panes WHERE mission_id = ? AND state = 'starting'", [id])
        try database.run("DELETE FROM mission_members WHERE mission_id = ? AND agent_id = ''", [id])
        try database.run("UPDATE mission_panes SET state = 'ended' WHERE mission_id = ?", [id])
        if pauses.automatic.contains(id) { try retirePauseNotice(of: id) }
        try setState(state, of: id, actor: actor)
        let source = closer == .person ? (actor == TaskParty.person.stored ? "manual" : "command") : "parent"
        // A member still starting could have been dismissed before this launch.
        let sequence = try lastEvent()
        try saveClose(
          of: id, sequence: sequence, members: team.filter { $0.state == .live }.map(\.id),
          reason: automatic?.cause.reason ?? MissionCloseReason(kind: source))
        if let merge = try releaseBlockedMerge(of: id) {
          closure.blockedMerges.append(ReleasedMerge(evidence: merge, sequence: sequence))
        }
      }
      for (agentID, id) in parents where !members.contains(agentID) {
        var item = InboxItem(id: UUID().uuidString, kind: .missionClosed, sender: "Prowl", wake: true)
        item.missionID = id
        try insertInbox(item, for: agentID, name: "", actor: actor)
        closure.notices.append(TaskNotice(recipient: agentID, item: item, body: ""))
      }
      try endInbox(of: members, actor: actor)
      // The panes of the members close now.
      closure.notices.removeAll { members.contains($0.recipient) }
    }
    if changes.contains(where: { $0.1.body != nil }) {
      try writeBody(reason.text, name: reason.name) { _ in try commit() }
    } else {
      try database.transaction(commit)
    }
    missionListChanged()
    return closure
  }

  /// Each Mission of the agent is closed, or the person removed it as a coordinator. False when it has no Mission.
  func isReleased(agentID: String) throws -> Bool {
    try database.run(
      """
      SELECT coalesce(min(m.state = 'closed'), 0) FROM mission_members a JOIN missions m ON m.id = a.mission_id
      WHERE a.agent_id = ?
      """, [agentID]
    ).first?.first == "1"
  }

  private func undecidedTasks(of missionID: String) throws -> [AgentDispatchSnapshot] {
    try dispatches(
      where: """
        json_extract(binding, '$.task.mission') = ? AND json_extract(binding, '$.task.decision') IS NULL
          AND state != 'abandoned'
        """, [missionID])
  }

  /// The questions of the members, and those about a task of the Mission: a coordinator can ask about the brief.
  private func openQuestions(of missionID: String) throws -> [(id: String, receiver: String)] {
    try database.run(
      """
      SELECT q.id, q.receiver FROM questions q WHERE q.state = 'open' AND (
        q.asker IN (SELECT agent_id FROM mission_members WHERE mission_id = ?1 AND agent_id != '')
        OR EXISTS (SELECT 1 FROM dispatches WHERE id = q.task_id AND json_extract(binding, '$.task.mission') = ?1))
      ORDER BY q.rowid
      """, [missionID]
    ).map { ($0[0], $0[1]) }
  }
}

/// Only the link to this exact submission can exempt a task from the open work check.
nonisolated enum MissionAutomaticClose {
  case merged(MissionReportLink)
  case idle(MissionCloseReason)

  var reason: MissionCloseReason {
    switch self {
    case .merged(let link):
      .init(kind: "merged", reference: link.request.reference, url: link.request.url)
    case .idle(let reason): reason
    }
  }
}

extension CoordinationStore {
  /// Re-read the version and all outstanding work under the same lock as the decision.
  private func settleIdleMission(_ id: String, activity: UUID, cause: MissionAutomaticClose) throws -> TaskChange? {
    guard let mission = try mission(id: id), mission.state != .closed, mission.state != .starting,
      !pauses.holds(id), try missionActivityVersion(of: id) == activity,
      try database.run("SELECT 1 FROM mission_panes WHERE mission_id = ? AND state = 'starting' LIMIT 1", [id]).isEmpty,
      try !missionMembers(of: id).contains(where: { $0.state == .starting })
    else { throw MissionMergeReason.busy }
    // A workflow role can already be recorded before its live session is visible to the app.
    for (role, _) in try missionWorkflowPanes(of: id) {
      if let run = try workflowRun(id: role.runID), run.finishedAt == nil { throw MissionMergeReason.work }
    }
    let open = try openWorkBeforeClose(of: id)
    switch cause {
    case .idle:
      guard mission.state == .completed, open.isEmpty else { throw MissionMergeReason.work }
      return nil
    case .merged(let link):
      let report = link.report
      guard mission.reportLink == link, try pendingReport(in: id) == report,
        link.request.head == report.head, link.request.branch == report.branch,
        try missionHumanInputVersion(of: id) == report.humanInput,
        open.count == 1, let item = open.first, item.kind == .task, item.id == report.task,
        item.assignment == report.assignment, item.submission == report.submission,
        let snapshot = try currentBrief(of: id), var binding = snapshot.binding
      else { throw MissionMergeReason.work }
      binding.task?.decision = .merged
      return TaskChange(snapshot: .init(record: snapshot.record, binding: binding), kind: "merged", body: nil)
    }
  }
}
