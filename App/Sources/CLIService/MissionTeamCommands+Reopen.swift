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
    // Also those that do not start now: the lead could give them a second session later.
    try store.missionMembers(of: id).forEach(requireNoSession)
    let (opened, places) = try store.reopenMission(
      mission, in: worktree(of: mission).worktree, actor: CoordinationStore.actor)

    let starts = await resumeTeam(places, of: opened, context: context)
    // A person can change either pause while the native sessions start.
    let pause = try store.pauseStatus(of: opened)
    if let lead = starts.first, lead.target == nil, let failure = lead.failure {
      let next = pause.map { "\($0.reason) After the pause ends, start" } ?? "Start"
      let advice =
        " The Mission is open again, but its lead did not start, so no other member started. \(next) the lead with "
        + "\(Self.leadCommand(id)) --resume --prompt -, or with --new for a new session."
      throw CommandFailure(
        CommandError(
          code: failure.error.code, message: failure.error.message + advice, details: failure.error.details))
    }
    return MissionReopenPayload(
      mission: id,
      members: starts.map { start in
        // Prowl knows the next step for a pane that waits. For a member with no pane, only the lead can start it.
        let subject = pause == nil ? "The lead" : "After the pause ends, the lead"
        let advice =
          start.target == nil
          ? " \(subject) can start it with prowl mission assign \(start.member) --resume --prompt -, or with --new."
          : ""
        return .init(name: start.member, target: start.target, problem: start.failure.map { $0.error.message + advice })
      },
      warnings: starts.flatMap(\.warnings), pause: pause)
  }

  /// Continues the sessions of members whose places were reserved together. The first is the lead: the others start
  /// only when it has a pane, because nobody else gives them work. After that, a failure is only that of its member.
  func resumeTeam(
    _ places: [MissionMemberPlace], of mission: MissionRecord, context: CLICommandContext
  ) async -> [TeamStart] {
    guard let lead = places.first else { return [] }
    let first = await start(at: lead, of: mission, context: context)
    let others = places.dropFirst()
    guard first.target != nil else {
      for place in others { store.release(place.launch, pendingWrites: tasks.pendingWrites) }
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
    at place: MissionMemberPlace, of mission: MissionRecord, context: CLICommandContext
  ) async -> TeamStart {
    var start = TeamStart(member: place.member.name)
    do {
      let payload = try await resume(place.member, of: mission, at: place.launch, context: context)
      (start.target, start.warnings) = (payload.target, payload.warnings)
    } catch {
      start.failure = Self.failure(error)
      store.release(place.launch, onlyUnstarted: true, pendingWrites: tasks.pendingWrites)
      let member = try? store.missionMembers(of: mission.id).first { $0.id == place.member.id }
      if let member, member.state == .live {
        start.target = member.pane.flatMap(environment.resolvePane).map(TabTarget.init)
      }
    }
    return start
  }

  /// After a close, the person can resume the agent on its own. A second session would have the same identity.
  private func requireNoSession(of member: MissionMember) throws {
    guard let id = member.agentID else { return }
    // The record is not live before Prowl sees the agent in the new pane.
    guard !sessions.isResuming(id) else {
      throw CommandFailure(
        CLIErrorCode.missionMemberUnavailable,
        "The agent of \(member.name) resumes now, outside of the Mission. Close its new pane first.")
    }
    guard let record = try store.agent(id: id), record.state == .live,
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
