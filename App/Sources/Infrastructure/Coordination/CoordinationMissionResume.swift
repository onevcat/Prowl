import Foundation
import ProwlCLIShared

/// The resume of a tree of Missions (docs-ai 103.037).
extension CoordinationStore {
  /// Where a resume starts. The coordinator is the agent ID of a parent that is gone and in no Mission.
  struct ResumeTree {
    var coordinator: String?
    let roots: [MissionRecord]
  }

  /// Goes up from the Mission while its parent agent is gone.
  func resumeTree(of mission: MissionRecord) throws -> ResumeTree {
    var top = mission
    while case .agent(let parent) = top.parent, let above = top.parentMissionID, try isAway(agentID: parent),
      try missionMember(agentID: parent)?.state != .dismissed
    {
      guard let next = try self.mission(id: above) else {
        return ResumeTree(coordinator: parent, roots: try childMissions(of: above))
      }
      top = next
    }
    return ResumeTree(roots: [top])
  }

  /// The agent started the Mission or one above it.
  func isAbove(_ agentID: String, _ mission: MissionRecord) throws -> Bool {
    var current: MissionRecord? = mission
    while let mission = current {
      if mission.parent == .agent(agentID: agentID) { return true }
      current = try mission.parentMissionID.flatMap { try self.mission(id: $0) }
    }
    return false
  }

  /// The agent has no session, and no pane where Prowl waits for one.
  func isAway(agentID: String) throws -> Bool {
    if let member = try openMissionMember(agentID: agentID), !member.isAway { return false }
    return try agent(id: agentID)?.state != .live
  }

  /// False when the launch gave its place back before it had a pane.
  func hadPane(_ launch: MissionLaunch) throws -> Bool {
    try !database.run("SELECT 1 FROM mission_panes WHERE id = ? AND surface_id != ''", [launch.id]).isEmpty
  }

  /// The member did not start. The next resume tries again. Its giver got no digest about it, because the digest
  /// skips a member with a place.
  func resumeFailed(_ member: MissionMember, hadPane: Bool) throws {
    // The end of a pane has its own notice.
    let notices = hadPane ? [] : try memberGoneNotices(memberID: member.id, reason: .restart)
    try send(notices, actor: Self.actor) { try keepForResume([member.id], of: member.missionID) }
  }

  /// Tells the agents that gave work to the member that its new session does not know what the last one learned.
  func memberHasNewSession(_ member: MissionMember, tasks: [String]) throws {
    guard let mission = try mission(id: member.missionID) else { return }
    let lead = try missionMembers(of: mission.id).first(where: \.isLead)?.agentID
    let above: String? =
      if member.isLead {
        if case .agent(let parent) = mission.parent { parent } else { nil }
      } else {
        lead
      }
    let items = try tasks.compactMap { try dispatch(id: $0) }
    let notices = givers(of: items, startingWith: above).map { giver in
      TaskNotice(
        recipient: giver, item: InboxItem(id: UUID().uuidString, kind: .memberNewSession, sender: "Prowl", wake: true),
        body: Self.newSessionText(member, tasks: items.filter { $0.binding?.task?.giverAgentID == giver }))
    }
    try send(notices, actor: Self.actor)
  }

  private static func newSessionText(_ member: MissionMember, tasks: [AgentDispatchSnapshot]) -> String {
    var lines = [
      "Member \(member.name) of Mission \(member.missionID) has a new session. Its last one could not continue.",
      "It does not know what the last session learned. It can read its tasks and the worktree.",
    ]
    if !tasks.isEmpty {
      lines.append("It continues these tasks: \(tasks.map(\.record.id).joined(separator: ", "))")
    }
    lines.append("Send it a message when it needs more than that.")
    return lines.joined(separator: "\n")
  }
}
