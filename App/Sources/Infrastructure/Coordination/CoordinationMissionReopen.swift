import Foundation
import ProwlCLIShared

/// A member and the place that is reserved for its next session.
nonisolated struct MissionMemberPlace {
  let member: MissionMember
  let launch: MissionLaunch
}

/// The reopen of a closed Mission (docs-ai 103.035).
extension CoordinationStore {
  /// Holds the worktree again and reserves the places of all members that start, the lead first, or changes nothing.
  /// The result has all that the starts need: a read that fails after the commit would leave places with no owner.
  func reopenMission(
    _ mission: MissionRecord, in worktree: Worktree, actor: String
  ) throws -> (mission: MissionRecord, places: [MissionMemberPlace]) {
    guard let state = try MissionMachine(state: mission.state).apply(.reopen) else {
      throw MissionRefusal.wrongState(mission.state)
    }
    try checkWorktree(worktree, is: mission.worktree)
    if let parent = mission.parentMissionID {
      guard try self.mission(id: parent)?.state != .closed else { throw MissionRefusal.parentClosed(parent) }
      // An adoption counts only the Missions that are not closed, so the parent can be lower than at the close.
      guard try missionDepth(mission.id) <= MissionLimits.depth else {
        throw MissionRefusal.reopenDepthLimit(parent: parent)
      }
    }
    let users = try missions(using: mission.worktree.id)
    guard users.isEmpty else { throw MissionRefusal.worktreeInUse(users) }
    let members = try membersToReopen(mission)
    guard members.first?.isLead == true else { throw MissionRefusal.neverStarted }
    var opened = mission
    var places: [MissionMemberPlace] = []
    try database.transaction {
      try setState(state, of: mission.id, event: "reopened", actor: actor)
      // The person must still see why Prowl paused it. The end of the pause starts a new window.
      if !pauses.automatic.contains(mission.id) { try resetWakes(in: mission.id) }
      let launches = try insertPlaces(members.map { .relaunch(memberID: $0.id) }, in: mission)
      places = zip(members, launches).map(MissionMemberPlace.init)
      guard let record = try self.mission(id: mission.id) else { throw MissionRefusal.notFound }
      opened = record
    }
    missionListChanged()
    return (opened, places)
  }

  /// The lead has no pane at the end of the reopen. If it never had one, the Mission is still `interrupted`.
  func endFailedReopen(of missionID: String, event: String = "reopen_failed", actor: String) throws {
    guard let mission = try mission(id: missionID) else { throw MissionRefusal.notFound }
    guard let state = try MissionMachine(state: mission.state).apply(.reopenFailed) else { return }
    try database.transaction { try setState(state, of: missionID, event: event, actor: actor) }
  }

  /// The lead, then the members that ran at the close. A member that was gone or dismissed before that stays so.
  private func membersToReopen(_ mission: MissionRecord) throws -> [MissionMember] {
    let members = try missionMembers(of: mission.id)
    return members.filter(\.isLead) + members.filter { !$0.isLead && mission.membersAtClose.contains($0.id) }
  }

  // MARK: - At the close

  /// A part of the transaction of the close.
  func saveClose(of missionID: String, sequence: Int, members: [String], reason: MissionCloseReason) throws {
    guard let list = String(data: try JSONEncoder().encode(members), encoding: .utf8),
      let detail = String(data: try JSONEncoder().encode(reason), encoding: .utf8)
    else {
      throw Failure.invalidRecord
    }
    try database.run(
      """
      UPDATE missions SET body = json_remove(json_set(body, '$.membersAtClose', json(?), ?, json(?)), '$.membersAtQuit')
      WHERE id = ?
      """, [list, "$.closeReasons.\(sequence)", detail, missionID])
    try requireChange()
  }

  /// The items that a member did not read are about work that ended. A later session must not get them as news.
  /// `inbox.read` means that a member got the text, so the close has its own event.
  func endInbox(of agentIDs: Set<String>, actor: String) throws {
    for agentID in agentIDs.sorted() {
      let ended = try database.run(
        """
        UPDATE inbox_items SET header = json_set(header, '$.state', 'read')
        WHERE agent_id = ? AND json_extract(header, '$.state') != 'read' RETURNING id
        """, [agentID])
      for row in ended { try event("inbox.closed", id: row[0], actor: actor) }
    }
  }
}
