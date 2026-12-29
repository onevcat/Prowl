import Foundation
import ProwlCLIShared

/// The resume of a tree of Missions (docs-ai 103.037).
extension CoordinationStore {
  /// Where a resume starts. The coordinator is the agent ID of a parent that is gone and in no Mission.
  struct ResumeTree {
    var coordinator: String?
    let roots: [MissionRecord]
  }

  /// Goes up from the Mission while its parent agent is gone, or starts and has no pane: that launch can still fail.
  func resumeTree(of mission: MissionRecord) throws -> ResumeTree {
    var top = mission
    while case .agent(let parent) = top.parent, let above = top.parentMissionID {
      let state = try missionMember(agentID: parent)?.state
      guard try state == .starting || (state != .dismissed && isAway(agentID: parent)) else { break }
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

  /// The event of the last close, also when the Mission is open again.
  func lastClose(of missionID: String) throws -> String? {
    try database.run(
      "SELECT sequence FROM events WHERE record_id = ? AND kind = 'mission.closed' ORDER BY sequence DESC LIMIT 1",
      [missionID]
    ).first?.first
  }

  /// The member did not start. The next resume tries again. Its giver got no digest about it, because the digest
  /// skips a member with a place. `launch` is the place of this start, or nil when it joined an earlier one, and
  /// `lastClose` is from before the start.
  func resumeFailed(_ member: MissionMember, at launch: MissionLaunch?, lastClose: String?) throws {
    // This write can wait for a lock. A close, a dismissal or a later start of the member is newer than the failure.
    // The member can look the same after a close and a reopen.
    guard try self.lastClose(of: member.missionID) == lastClose,
      let current = try missionMembers(of: member.missionID).first(where: { $0.id == member.id }),
      current.state == .gone, current.launchID == launch?.id || current.launchID == member.launchID
    else { return }
    let hadPane = try launch.map(hadPane) ?? true
    // The end of a pane has its own notice.
    let notices = hadPane ? [] : try memberGoneNotices(memberID: member.id, reason: .restart)
    try send(notices, actor: Self.actor) { try keepForResume([member.id], of: member.missionID) }
  }

  /// The pane of the lead opened and closed again before the end of the resume, so the Mission is `interrupted` again.
  /// A later start of the lead belongs to a different command.
  func endResume(ofLead lead: MissionMember, at launchID: String?) throws {
    guard let current = try missionMembers(of: lead.missionID).first(where: { $0.id == lead.id }),
      current.isAway, current.launchID == launchID, let mission = try mission(id: lead.missionID),
      mission.state == .running
    else { return }
    try endFailedReopen(of: mission.id, event: "resume_failed", actor: Self.actor)
  }

  /// Tells the agents that gave work to the member that its new session does not know what the last one learned.
  func memberHasNewSession(_ member: MissionMember, at launch: MissionLaunch?, tasks: [String]) throws {
    // As for a failure, the session can be over when this write runs.
    guard let mission = try mission(id: member.missionID), mission.state != .closed,
      let current = try missionMembers(of: mission.id).first(where: { $0.id == member.id }),
      current.state == .live, current.launchID == launch?.id
    else { return }
    let lead = try missionMembers(of: mission.id).first(where: \.isLead)?.agentID
    let above: String? =
      if member.isLead {
        if case .agent(let parent) = mission.parent { parent } else { nil }
      } else {
        lead
      }
    let items = try tasks.compactMap { try dispatch(id: $0) }
    // The person has nothing to do about it, and sees it in the result of the command.
    let agents = givers(of: items, startingWith: above).filter { $0 != Self.personID }
    let notices = agents.map { giver in
      var item = InboxItem(id: UUID().uuidString, kind: .memberNewSession, sender: "Prowl", wake: true)
      item.missionID = member.missionID
      return TaskNotice(
        recipient: giver, item: item,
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
