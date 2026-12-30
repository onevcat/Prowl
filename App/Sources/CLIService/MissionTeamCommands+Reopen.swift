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
    /// The open tasks that the member took to its session.
    var continued: [String] = []
  }

  /// A member that a command starts.
  struct TeamSeat {
    let member: MissionMember
    /// Nil when an earlier resume has a pane and waits there.
    let place: MissionLaunch?
    /// It gets a new session, because its last one cannot continue.
    var isNew = false

    /// The launch that the command waits for.
    var launchID: String? { place?.id ?? member.launchID }
  }

  /// The lead can come back without all members. Report that separately from a refusal.
  func reopenInApp(_ row: ClosedMission) async -> MissionReopenResult {
    do {
      guard try store.isCurrentClose(row) else {
        return .failed(String(localized: "This Mission changed after you opened the list. Check its latest state."))
      }
      let result = try await reopen(row.id, context: .app)
      let problems = result.members.compactMap { member in
        member.problem.map { member.name + ": " + $0 }
      }
      return .reopened(warnings: problems + result.warnings.map(\.message))
    } catch {
      return .failed(MissionCommandHandler.failure(error).error.message)
    }
  }

  func reopen(_ id: String, context: CLICommandContext) async throws -> MissionReopenPayload {
    let (caller, pane) = try environment.caller(context)
    guard let mission = try store.mission(id: id) else { throw MissionRefusal.notFound }
    let parent = try parent(caller, pane: pane)
    guard parent == .person || parent == mission.parent else {
      if case .agent(let agentID) = parent, let change = try store.parentChange(of: id, for: agentID) { throw change }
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
    let (opened, places) = try reserveAll(of: mission)

    let seats = places.map { TeamSeat(member: $0.member, place: $0.launch) }
    var starts = await resumeTeam(seats, of: opened, context: context)
    try endReopen(of: id, lead: places[0])
    try updatePanes(of: &starts, at: seats, in: id)
    // A person can change either pause while the native sessions start.
    let pause = try store.pauseStatus(of: opened)
    try requireLead(in: starts, of: id, pause: pause)
    return MissionReopenPayload(
      mission: id,
      members: starts.map { start in
        // Prowl knows the next step for a pane that waits. For a member with no pane, only the lead can start it.
        let advice =
          start.target == nil
          ? " The lead can start it with prowl mission assign \(start.member) --resume --prompt -"
            + Self.newSessionAdvice(paused: pause != nil)
          : ""
        return .init(name: start.member, target: start.target, problem: start.failure.map { $0.error.message + advice })
      },
      warnings: starts.flatMap(\.warnings), pause: pause)
  }

  private static func newSessionAdvice(paused: Bool) -> String {
    paused
      ? ". The task stays queued. After the pause ends, --new is also available for a new session."
      : ", or with --new for a new session."
  }

  /// Without a lead, the reopen failed, also when other members run already.
  private func requireLead(in starts: [TeamStart], of missionID: String, pause: MissionStatusPause?) throws {
    guard let lead = starts.first, lead.target == nil, let failure = lead.failure else { return }
    let others = starts.dropFirst().filter { $0.target != nil }.map(\.member)
    let team = others.isEmpty ? "No other member runs." : "These members run: \(others.joined(separator: ", "))."
    let next = pause.map { "\($0.reason) Start" } ?? "Start"
    let advice =
      " The Mission has no lead, so it is interrupted. \(team) \(next) the lead with "
      + "\(Self.leadCommand(missionID)) --resume --prompt -" + Self.newSessionAdvice(paused: pause != nil)
    throw CommandFailure(
      CommandError(code: failure.error.code, message: failure.error.message + advice, details: failure.error.details))
  }

  private func reserveAll(of mission: MissionRecord) throws -> (mission: MissionRecord, places: [MissionMemberPlace]) {
    do {
      return try store.reopenMission(
        mission, in: worktree(of: mission).worktree, actor: CoordinationStore.actor)
    } catch MissionRefusal.worktreeInUse(let missions) {
      // A reopen cannot move to a new worktree.
      throw CommandFailure(
        CLIErrorCode.missionWorktreeInUse, MissionCommandHandler.worktreeInUse(missions, canUseNew: false))
    }
  }

  /// Starts members whose places were reserved together. When the lead is one of them, it is the first: the others
  /// start only when it has a pane, because nobody else gives them work. After that, a failure is only that of its
  /// member.
  func resumeTeam(_ seats: [TeamSeat], of mission: MissionRecord, context: CLICommandContext) async -> [TeamStart] {
    var starts: [TeamStart] = []
    var others = seats[...]
    if let lead = seats.first, lead.member.isLead {
      others = seats.dropFirst()
      let first = await start(lead, of: mission, context: context)
      starts = [first]
      guard first.target != nil else {
        for place in others.compactMap(\.place) { store.release(place, pendingWrites: tasks.pendingWrites) }
        return starts
      }
    }
    return starts + (await together(others.map { seat in { await self.start(seat, of: mission, context: context) } }))
  }

  /// Runs all of them at the same time. The results have the order of `work`.
  func together<Value: Sendable>(_ work: [@MainActor () async -> Value]) async -> [Value] {
    let running = work.map { item in Task { await item() } }
    return await withTaskCancellationHandler {
      var values: [Value] = []
      for task in running { values.append(await task.value) }
      return values
    } onCancel: {
      for task in running { task.cancel() }
    }
  }

  private func start(_ seat: TeamSeat, of mission: MissionRecord, context: CLICommandContext) async -> TeamStart {
    let seated = seat.member
    var start = TeamStart(member: seated.name)
    do {
      let payload: MissionAssignPayload
      if seat.isNew, let place = seat.place, let agentID = seated.agentID {
        try await settle(seated) { [sessions] in sessions.isSettling(agentID) || sessions.isResuming(agentID) }
        payload = try await startNew(seated, of: mission, at: place, session: .recovery(agentID: agentID))
      } else {
        payload = try await resume(seated, of: mission, at: seat.place, context: context)
      }
      (start.target, start.warnings, start.continued) = (payload.target, payload.warnings, payload.continued)
    } catch {
      start.failure = Self.failure(error)
      if let place = seat.place { store.release(place, onlyUnstarted: true, pendingWrites: tasks.pendingWrites) }
      let member = try? store.missionMembers(of: mission.id).first { $0.id == seated.id }
      if let member, member.state == .live, member.launchID == seat.launchID {
        start.target = member.pane.flatMap(environment.resolvePane).map(TabTarget.init)
      }
    }
    return start
  }

  /// The Mission can change while the command waits. A new session of the lead belongs to a different command.
  private func endReopen(of missionID: String, lead: MissionMemberPlace) throws {
    let current = try store.missionMembers(of: missionID).first { $0.id == lead.member.id }
    // Without a pane, the place is gone and the last launch is the one from before the reopen.
    guard try store.mission(id: missionID)?.state != .closed else {
      throw CommandFailure(
        CLIErrorCode.missionStateConflict,
        "The Mission was closed again while this command started the members. The command changed nothing after that.")
    }
    guard let current,
      current.launchID == lead.launch.id || (current.isAway && current.launchID == lead.member.launchID)
    else {
      throw CommandFailure(
        CLIErrorCode.missionStateConflict,
        "The lead got a newer session while this command started the members. The command changed nothing after that. "
          + "The members that it started can still run. See prowl mission status \(missionID).")
    }
    if current.isAway { try store.endFailedReopen(of: missionID, actor: CoordinationStore.actor) }
  }

  /// The pane of a member can close, or a new session can replace it, while the command waits for the others.
  func updatePanes(of starts: inout [TeamStart], at seats: [TeamSeat], in missionID: String) throws {
    let members = try store.missionMembers(of: missionID)
    for (index, seat) in zip(starts.indices, seats) {
      let member = members.first { $0.id == seat.member.id }
      if let member, member.launchID == seat.launchID, member.state == .live { continue }
      let isReplaced = member?.state == .live
      guard isReplaced || starts[index].target != nil else { continue }
      starts[index].target = isReplaced ? member?.pane.flatMap(environment.resolvePane).map(TabTarget.init) : nil
      starts[index].failure =
        starts[index].target != nil
        ? nil
        : CommandFailure(
          CLIErrorCode.missionMemberUnavailable,
          "The \(seat.member.isLead ? "lead" : "member") started, but its pane closed or its agent ended.")
    }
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
