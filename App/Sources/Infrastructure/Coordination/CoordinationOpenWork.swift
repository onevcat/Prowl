import Foundation
import ProwlCLIShared

/// What the agent in a live pane does now.
nonisolated struct MemberActivity: Equatable, Sendable {
  enum Launch: Equatable, Sendable {
    /// Prowl opened the pane for the agent and did not see it there yet.
    case opening
    /// The agent is there, but its first turn did not begin.
    case ready
    /// Prowl did not see the agent for too long: the command failed, or Prowl cannot read its screen.
    case unseen
  }

  /// Nil after the first turn began, and for an agent that rests longer than a start takes.
  var launch: Launch?
  /// Its turn did not end. A permission prompt is a part of the turn.
  var isWorking = false
  var hasBackgroundWork = false
  /// It shows a permission prompt or a question of its runtime.
  var isBlocked = false
  /// The most recent turn ended with a runtime error.
  var failed = false
  /// The lines that cannot go into its pane now, for example because of a draft.
  var heldMessages = 0
}

/// The check of a `result` report and of its accept (docs-ai 103.032).
extension CoordinationStore {
  func openWork(of missionID: String) throws -> [MissionOpenWork] {
    MissionOpenWork.list(in: try missionWork(of: missionID))
  }

  func openWorkItems(of missionID: String) throws -> [MissionOpenWorkItem] {
    let work = try openWork(of: missionID)
    guard !work.isEmpty else { return try openGates(in: missionID).map(\.item) }
    let names = try missionMembers(of: missionID).reduce(into: [String: String]()) { names, member in
      if let id = member.agentID { names[id] = member.name }
    }
    return try work.map { $0.item(names: names) } + openGates(in: missionID).map(\.item)
  }

  /// The members that work now, without `agentID`.
  func workingMembers(of missionID: String, except agentID: String?) throws -> [String] {
    try missionMembers(of: missionID).filter { $0.agentID != agentID && activity(of: $0).isWorking }.map(\.name)
  }

  private func missionWork(of missionID: String) throws -> MissionWorkSnapshot {
    let members = "SELECT agent_id FROM mission_members WHERE mission_id = ?1 AND agent_id != ''"
    let tasks = try database.run(
      """
      SELECT d.id, json_extract(d.binding, '$.task.assignment'),
        iif(d.state = 'completed', json_array_length(d.binding, '$.task.submissions'), '')
      FROM dispatches d
      WHERE json_extract(d.binding, '$.task.giverAgentID') IN (\(members))
        AND json_extract(d.binding, '$.task.decision') IS NULL
        AND (d.state IN ('pending', 'interrupted', 'gone') OR (d.state = 'completed' AND \(Self.followsTask)))
      ORDER BY d.rowid
      """, [missionID]
    ).map { row in
      guard let assignment = Int(row[1]) else { throw Failure.invalidRecord }
      return MissionWorkSnapshot.Task(id: row[0], assignment: assignment, submission: Int(row[2]))
    }
    // A question to the party above the lead does not stop the report.
    let questions = try database.run(
      """
      SELECT id, asker, receiver FROM questions
      WHERE state = 'open' AND asker IN (\(members)) AND receiver IN (\(members)) ORDER BY rowid
      """, [missionID]
    ).map { MissionWorkSnapshot.Question(id: $0[0], asker: $0[1], receiver: $0[2]) }
    return MissionWorkSnapshot(
      members: try missionMembers(of: missionID).compactMap { member in
        guard member.state == .live, let agentID = member.agentID else { return nil }
        let activity = activity(of: member)
        return .init(
          agentID: agentID, isLead: member.isLead, isWorking: activity.isWorking,
          hasBackgroundWork: activity.hasBackgroundWork, unreadItemIDs: try unreadWork(of: agentID))
      },
      tasks: tasks, openQuestions: questions)
  }

  func activity(of member: MissionMember) -> MemberActivity {
    guard member.state == .live, let pane = member.pane else { return .init() }
    return memberActivity(pane)
  }

  /// The other items are about a task or a question that the list already has, or they need no action.
  private func unreadWork(of agentID: String) throws -> [String] {
    try unreadInbox(for: agentID).filter { item in
      switch item.kind {
      case .question, .submission, .reminder, .noAction, .missionPaused, .missionReassigned: false
      default: item.wake
      }
    }.map(\.id)
  }
}
