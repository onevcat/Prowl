import Foundation
import ProwlCLIShared

/// `mission reopen` (docs-ai 103.035), and the start of several members of one Mission.
extension MissionTeamCommands {
  /// A member that the command tried to start.
  struct TeamStart: Sendable {
    let member: String
    /// Present when the member has a pane, also while Prowl waits for its session there.
    var target: TabTarget?
    var failure: CommandFailure?
    var warnings: [MissionWarning] = []
  }

  func reopen(_ id: String, context: CLICommandContext) async throws -> MissionReopenPayload {
    let (caller, pane) = try environment.caller(context)
    guard let mission = try store.mission(id: id) else { throw MissionRefusal.notFound }
    let parent = try parent(caller, pane: pane)
    guard parent == .person || parent == mission.parent else {
      throw CommandFailure(
        CLIErrorCode.missionNotPermitted, "Only the agent that started this Mission, or the person, reopens it.")
    }
    guard mission.state == .closed else {
      let advice = mission.state == .interrupted ? " Start its lead: \(Self.leadCommand(id)) --resume" : ""
      throw CommandFailure(
        CLIErrorCode.missionStateConflict, "The Mission is not closed. It is \(mission.state.rawValue).\(advice)")
    }
    try store.membersToReopen(mission).forEach(requireNoSession)
    let places = try store.reopenMission(
      mission, in: worktree(of: mission).worktree, actor: CoordinationStore.actor)
    guard let opened = try store.mission(id: id) else { throw MissionRefusal.notFound }

    let starts = await resumeTeam(places, of: opened, context: context)
    if let lead = starts.first, lead.target == nil, let failure = lead.failure {
      let advice =
        " The Mission is open again, but its lead did not start, so no other member started. Start the lead with "
        + "\(Self.leadCommand(id)) --resume --prompt -, or with --new for a new session."
      throw CommandFailure(
        CommandError(
          code: failure.error.code, message: failure.error.message + advice, details: failure.error.details))
    }
    return MissionReopenPayload(
      mission: id,
      members: starts.map { start in
        // Prowl knows the next step for a pane that waits. For a member with no pane, only the lead can start it.
        let advice =
          start.target == nil
          ? " The lead can start it with prowl mission assign \(start.member) --resume --prompt -, or with --new." : ""
        return .init(name: start.member, target: start.target, problem: start.failure.map { $0.error.message + advice })
      },
      warnings: starts.flatMap(\.warnings))
  }

  /// Continues the sessions of members whose places were reserved together. The first is the lead: the others start
  /// only when it has a pane, because nobody else gives them work. After that, a failure is only that of its member.
  func resumeTeam(
    _ places: [MissionLaunch], of mission: MissionRecord, context: CLICommandContext
  ) async -> [TeamStart] {
    guard let lead = places.first else { return [] }
    let first = await start(at: lead, of: mission, context: context)
    let others = places.dropFirst()
    guard first.target != nil else {
      for place in others { store.release(place, pendingWrites: tasks.pendingWrites) }
      return [first]
    }
    let running = others.map { place in Task { await start(at: place, of: mission, context: context) } }
    return await withTaskCancellationHandler {
      var starts = [first]
      for task in running { starts.append(await task.value) }
      return starts
    } onCancel: {
      for task in running { task.cancel() }
    }
  }

  private func start(
    at place: MissionLaunch, of mission: MissionRecord, context: CLICommandContext
  ) async -> TeamStart {
    func member() throws -> MissionMember {
      guard let member = try store.missionMembers(of: mission.id).first(where: { $0.id == place.memberID }) else {
        throw MissionRefusal.launchEnded
      }
      return member
    }
    var start = TeamStart(member: place.memberName ?? "")
    do {
      let payload = try await resume(member(), of: mission, at: place, context: context)
      (start.target, start.warnings) = (payload.target, payload.warnings)
    } catch {
      start.failure = Self.failure(error)
      let member = try? member()
      if member?.state == .starting { store.release(place, pendingWrites: tasks.pendingWrites) }
      if member?.state == .live { start.target = member?.pane.flatMap(environment.resolvePane).map(TabTarget.init) }
    }
    return start
  }

  /// After a close, the person can resume the agent on its own. A second session would have the same identity.
  private func requireNoSession(of member: MissionMember) throws {
    guard let id = member.agentID, let record = try store.agent(id: id), record.state == .live,
      let pane = UUID(uuidString: record.lastPane), sessions.agentID(pane) == id
    else { return }
    throw CommandFailure(
      CLIErrorCode.missionMemberUnavailable,
      "The agent of \(member.name) runs outside of the Mission, in the pane \(pane.uuidString). Close that pane first.")
  }

  private static func leadCommand(_ mission: String) -> String {
    "prowl mission assign \(MissionSeat.lead) --mission \(mission)"
  }
}
