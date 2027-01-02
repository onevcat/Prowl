import Foundation
import ProwlCLIShared

/// `mission resume` (docs-ai 103.037): the sessions of a tree of Missions after a quit.
extension MissionTeamCommands {
  /// One Mission of the tree, with what the command does with it.
  private struct Branch {
    let mission: MissionRecord
    let lastClose: String?
    /// The members that start, the lead first.
    var seats: [TeamSeat] = []
    /// The members that do not start, by name.
    var others: [String: MissionResumePayload.Member] = [:]
    /// Why nothing starts in this Mission.
    var problem: String?
    /// Why nothing starts in the Missions below it.
    var blocksChildren = false
    /// The problem is the start of a lead by a different command, here or in a Mission above.
    var startsElsewhere = false
    var children: [Branch] = []

    /// This Mission, then all below it.
    var all: [Branch] { [self] + children.flatMap(\.all) }
  }

  private typealias Places = [String: MissionLaunch]

  func resumeTree(_ id: String, context: CLICommandContext) async throws -> MissionResumePayload {
    let (caller, pane) = try environment.caller(context)
    guard let mission = try store.mission(id: id) else { throw MissionRefusal.notFound }
    if case .agent(let agentID) = try parent(caller, pane: pane), try !store.isAbove(agentID, mission) {
      if let change = try store.parentChange(of: id, for: agentID) { throw change }
      throw CommandFailure(
        CLIErrorCode.missionNotPermitted,
        "Only the agent that started this Mission or one above it, or the person, resumes it.")
    }
    guard mission.state != .closed else {
      throw CommandFailure(
        CLIErrorCode.missionStateConflict, "The Mission is closed. Open it again with prowl mission reopen \(id).")
    }
    guard mission.state != .starting else { throw MissionRefusal.wrongState(mission.state) }

    // No suspension until all places are reserved.
    let tree = try store.resumeTree(of: mission)
    let branches = try tree.roots.map { try plan($0, below: nil) }
    let ids = Set(branches.flatMap(\.all).map(\.mission.id))
    // Two commands for one tree would end in a different way each time: it depends on which panes are open already.
    guard store.resumingMissions.isDisjoint(with: ids) else {
      throw CommandFailure(
        CLIErrorCode.missionMemberUnavailable,
        "A different command starts the Mission \(id) now. Try again in a moment.")
    }
    store.resumingMissions.formUnion(ids)
    defer { store.resumingMissions.subtract(ids) }
    let teams = branches.flatMap(\.all).map { branch in
      (missionID: branch.mission.id, seats: branch.seats.filter { !isWaiting($0.member) })
    }.filter { !$0.seats.isEmpty }
    let launches = try store.reserve(
      teams.map { ($0.missionID, $0.seats.map { .relaunch(memberID: $0.member.id) }) })
    let places = launches.reduce(into: Places()) { places, launch in
      if let member = launch.memberID { places[member] = launch }
    }

    var coordinator: MissionResumeCoordinator?
    if let agentID = tree.coordinator { coordinator = await resumeCoordinator(agentID, context: context) }
    let results = await together(
      branches.map { branch in { await self.resume(branch, places: places, context: context) } }
    ).flatMap(\.self)
    let payload = MissionResumePayload(
      mission: id, coordinator: coordinator, missions: try results.compactMap(payload),
      warnings: results.flatMap(\.starts).flatMap(\.warnings))
    let named = results.first { $0.missionID == id }
    try requireLead(
      in: payload, wasClosed: try named.map(wasClosed) ?? false, startsElsewhere: named?.startsElsewhere == true)
    return payload
  }

  /// Also when the Mission is open again: its panes then belong to the reopen.
  private func wasClosed(_ result: BranchResult) throws -> Bool {
    try store.lastClose(of: result.missionID) != result.lastClose
  }

  /// The command fails when the Mission that the caller named has no lead at the end. The error has the whole result,
  /// because other Missions and members can run. Without a lead that has to be there, a completed Mission is as before.
  private func requireLead(in payload: MissionResumePayload, wasClosed: Bool, startsElsewhere: Bool) throws {
    guard let mission = try store.mission(id: payload.mission) else { throw MissionRefusal.notFound }
    let result = payload.missions.first { $0.id == mission.id }
    let isExpected = mission.state != .completed || result?.members.contains { $0.name == MissionSeat.lead } == true
    let lead = try store.missionMembers(of: mission.id).first(where: \.isLead)
    // This command started nothing there, also when the different command is ready now.
    guard wasClosed || startsElsewhere || isExpected && lead?.state != .live else { return }
    let message =
      if wasClosed {
        "The Mission \(mission.id) was closed during this command."
      } else if startsElsewhere {
        "A different command was starting the Mission \(mission.id) when this one began. Try again."
      } else {
        "The Mission \(mission.id) has no lead, so its work does not continue."
      }
    throw CommandFailure(
      CommandError(
        code: wasClosed ? CLIErrorCode.missionStateConflict : CLIErrorCode.missionMemberUnavailable, message: message,
        details: try RawJSON(encoding: payload)))
  }

  // MARK: - Plan

  private static let leadStartsElsewhere =
    "A different command was starting the lead when this one began."

  private func plan(_ mission: MissionRecord, below parent: Branch?) throws -> Branch {
    var branch = Branch(mission: mission, lastClose: try store.lastClose(of: mission.id))
    let children = try store.childMissions(of: mission.id)
    if let parent, parent.blocksChildren {
      branch.problem = "The Mission above it, \(parent.mission.id), did not start."
      (branch.blocksChildren, branch.startsElsewhere) = (true, parent.startsElsewhere)
    } else {
      try planMembers(of: &branch, parents: Set(children.filter { $0.state != .completed }.map(\.parent)))
    }
    branch.children = try children.map { try plan($0, below: branch) }
    return branch
  }

  private func planMembers(of branch: inout Branch, parents: Set<MissionParent>) throws {
    let mission = branch.mission
    for member in try store.missionMembers(of: mission.id) where member.state != .dismissed {
      guard let agentID = member.agentID else { continue }
      let returns =
        parents.contains(.agent(agentID: agentID))
        || mission.state != .completed && (member.isLead || mission.membersAtQuit.contains(member.id))
      // Nothing waits for the other members of a completed Mission.
      guard returns || mission.state != .completed else { continue }
      switch member.state {
      case .live where isWaiting(member):
        branch.seats.append(.init(member: member, place: nil))
      case .live where shownState(of: member) == .live:
        branch.others[member.name] = .init(name: member.name, result: .live)
      case .live, .starting, .unconfirmed, .dismissed:
        branch.others[member.name] = .init(
          name: member.name, result: .waiting, problem: unavailable(member).error.message)
      case .gone where !returns:
        branch.others[member.name] = .init(
          name: member.name, result: .gone,
          problem: "It was gone before the last quit. The lead can start it: \(member.assignCommand) --resume")
      case .gone:
        let canResume = try sessions.canResume(agentID)
        guard try canResume || store.hasOpenWork(agentID: agentID) else {
          branch.others[member.name] = .init(
            name: member.name, result: .gone,
            problem: "Its last session cannot continue, and it has no open work. "
              + "When not paused, give it work with: \(member.assignCommand) --new --prompt -"
          )
          continue
        }
        branch.seats.append(.init(member: member, place: nil, isNew: !canResume))
      }
    }
    try checkStart(of: &branch)
  }

  /// No place is reserved for a team that cannot start.
  private func checkStart(of branch: inout Branch) throws {
    if try isLeadStarting(in: branch) {
      stop(&branch, Self.leadStartsElsewhere)
      branch.startsElsewhere = true
    } else if branch.mission.state != .completed, branch.others[MissionSeat.lead]?.result == .gone {
      stop(&branch, "The lead does not start, so no other member starts.")
    } else if !branch.seats.isEmpty {
      do {
        _ = try worktree(of: branch.mission)
      } catch {
        stop(&branch, Self.failure(error).error.message)
      }
    }
  }

  /// A different command reserved the place of the lead, and its launch can still fail. No other member starts without
  /// a pane of the lead.
  private func isLeadStarting(in branch: Branch) throws -> Bool {
    try branch.others[MissionSeat.lead] != nil
      && store.missionMembers(of: branch.mission.id).contains { $0.isLead && $0.state == .starting }
  }

  private func stop(_ branch: inout Branch, _ reason: String) {
    for seat in branch.seats {
      branch.others[seat.member.name] = .init(name: seat.member.name, result: .gone, problem: reason)
    }
    (branch.seats, branch.problem, branch.blocksChildren) = ([], reason, true)
  }

  /// An earlier resume opened its pane, and this command waits there too.
  private func isWaiting(_ member: MissionMember) -> Bool {
    member.state == .live && shownState(of: member) != .live && member.agentID.map(sessions.isResuming) == true
  }

  // MARK: - Start

  private struct BranchResult: Sendable {
    let missionID: String
    let lastClose: String?
    var starts: [TeamStart]
    /// The members of `starts`, in the same order.
    var seats: [TeamSeat] = []
    let others: [String: MissionResumePayload.Member]
    let newSessions: Set<String>
    let problem: String?
    let startsElsewhere: Bool
  }

  private func resume(_ branch: Branch, places: Places, context: CLICommandContext) async -> [BranchResult] {
    let seats = branch.seats.map { TeamSeat(member: $0.member, place: places[$0.member.id], isNew: $0.isNew) }
    let starts = await resumeTeam(seats, of: branch.mission, context: context)
    for (seat, start) in zip(seats, starts) { settle(seat, start, lastClose: branch.lastClose) }
    endResume(of: seats)
    var others = branch.others
    for seat in seats.dropFirst(starts.count) {
      others[seat.member.name] = .init(
        name: seat.member.name, result: .gone, problem: "The lead did not start, so no other member started.")
    }
    let result = BranchResult(
      missionID: branch.mission.id, lastClose: branch.lastClose, starts: starts, seats: seats, others: others,
      newSessions: Set(seats.filter(\.isNew).map(\.member.name)), problem: branch.problem,
      startsElsewhere: branch.startsElsewhere)
    guard canStartChildren(of: branch) else {
      // The plan reserved places in the Missions below.
      return [result]
        + branch.children.flatMap(\.all).map { child in
          for seat in child.seats {
            if let place = places[seat.member.id] { store.release(place, pendingWrites: tasks.pendingWrites) }
          }
          return BranchResult(
            missionID: child.mission.id, lastClose: child.lastClose, starts: [], others: [:], newSessions: [],
            problem: child.problem ?? "The lead of the Mission above it is not there.",
            startsElsewhere: child.startsElsewhere)
        }
    }
    return [result]
      + (await together(
        branch.children.map { child in { await self.resume(child, places: places, context: context) } }
      ).flatMap(\.self))
  }

  /// Reads the store again: a person can close the Mission or its lead while the other members start.
  private func canStartChildren(of branch: Branch) -> Bool {
    guard !branch.blocksChildren, (try? store.lastClose(of: branch.mission.id) == branch.lastClose) == true
    else { return false }
    let needsLead = branch.seats.first?.member.isLead == true || branch.others[MissionSeat.lead] != nil
    let lead = try? store.missionMembers(of: branch.mission.id).first(where: \.isLead)
    return !needsLead || lead?.state == .live
  }

  private func endResume(of seats: [TeamSeat]) {
    guard let lead = seats.first, lead.member.isLead else { return }
    tasks.pendingWrites.save(
      id: "mission-resume-end:" + lead.member.missionID, onFailure: "Could not record the failed resume of a Mission."
    ) { [store] in
      try store.endResume(ofLead: lead.member, at: lead.launchID)
    }
  }

  /// Tells the agents that wait for the member what they cannot see themselves.
  private func settle(_ seat: TeamSeat, _ start: TeamStart, lastClose: String?) {
    if start.target == nil, start.failure != nil {
      let member = seat.member
      tasks.pendingWrites.save(
        id: "mission-resume:" + member.id, onFailure: "Could not record a failed resume of a member."
      ) { [store] in
        try store.resumeFailed(member, at: seat.place, lastClose: lastClose)
      }
    } else if seat.isNew, start.failure == nil {
      let (member, continued) = (seat.member, start.continued)
      tasks.pendingWrites.save(
        id: "mission-new-session:" + member.id, onFailure: "Could not report the new session of a member."
      ) { [store] in
        try store.memberHasNewSession(member, at: seat.place, tasks: continued)
      }
    }
  }

  private func resumeCoordinator(
    _ agentID: String, context: CLICommandContext
  ) async -> MissionResumeCoordinator {
    let response = await sessions.resumeAgent(AgentsResumeInput(agentID: agentID), context)
    let name = (try? store.identity(ofAgent: agentID))?.name
    guard let error = response.error else {
      let payload = try? response.data?.decode(as: AgentsResumePayload.self)
      return .init(agentID: agentID, name: name, result: .resumed, paneID: payload?.pane.id)
    }
    let details = try? error.details?.decode(as: AgentsResumeErrorDetails.self)
    let result: MissionResumePayload.Result =
      switch details?.cause {
      case "timeout": .waiting
      case "dispatches-not-moved": .resumed
      default: .failed
      }
    return .init(
      agentID: agentID, name: name, result: result, paneID: details?.pane?.id, problem: error.message)
  }

  // MARK: - Result

  /// Nil for a completed Mission where nothing waits for a member.
  private func payload(_ result: BranchResult) throws -> MissionResumePayload.Mission? {
    // The lead can also leave while the Missions below start.
    endResume(of: result.seats)
    guard let mission = try store.mission(id: result.missionID) else { return nil }
    let pause = try store.pauseStatus(of: mission)
    // What this command knows about the members is from before the close. After a reopen they can run.
    guard try !wasClosed(result) else {
      return .init(
        id: mission.id, name: mission.name, state: mission.state, parent: try .init(mission.parent, in: store),
        members: [],
        problem: "It was closed during this command. To see its members: prowl mission status \(mission.id)",
        pause: pause)
    }
    var result = result
    try updatePanes(of: &result.starts, at: result.seats, in: mission.id)
    let members = try store.missionMembers(of: mission.id).compactMap { member in
      result.starts.first { $0.member == member.name }
        .map { payload($0, of: member, in: result) }
        ?? result.others[member.name].map { updated($0, of: member) }
    }
    guard mission.state != .completed || !members.isEmpty else { return nil }
    return .init(
      id: mission.id, name: mission.name, state: mission.state, parent: try .init(mission.parent, in: store),
      members: members, problem: result.problem.map { "Nothing started here. " + $0 }, pause: pause)
  }

  /// A member that this command did not start can change until the end.
  private func updated(
    _ planned: MissionResumePayload.Member, of member: MissionMember
  ) -> MissionResumePayload.Member {
    switch planned.result {
    case .waiting where shownState(of: member) == .live:
      .init(name: member.name, result: .live)
    case .waiting where member.isAway:
      .init(
        name: member.name, result: .gone,
        problem: "A different command did not start it. Try again with \(member.resumeCommand).")
    case .live where member.isAway:
      .init(name: member.name, result: .gone, problem: "Its pane closed or its agent ended during this command.")
    default: planned
    }
  }

  private func payload(
    _ start: TeamStart, of member: MissionMember, in result: BranchResult
  ) -> MissionResumePayload.Member {
    let started: MissionResumePayload.Result = result.newSessions.contains(member.name) ? .newSession : .resumed
    guard let failure = start.failure else {
      return .init(name: member.name, result: started, target: start.target, continued: start.continued)
    }
    guard let target = start.target else {
      let advice =
        store.pauses.holds(member.missionID)
        ? " Try again with \(member.resumeCommand). After the pause ends, use \(member.assignCommand) --new."
        : " Try again with \(member.resumeCommand), or give it a new session with \(member.assignCommand) --new."
      // The cause can end with the same advice, but without the command.
      let cause = [" Try again.", " Try again in a moment."].reduce(failure.error.message) { text, ending in
        text.hasSuffix(ending) ? String(text.dropLast(ending.count)) : text
      }
      return .init(name: member.name, result: .failed, problem: cause + advice)
    }
    let isLive = shownState(of: member) == .live
    // The command only waited for the start of a different one, which was successful.
    if isLive, result.seats.first(where: { $0.member.id == member.id })?.place == nil {
      return .init(name: member.name, result: .live, target: target)
    }
    // The agent can run although a later step failed.
    return .init(
      name: member.name, result: isLive ? started : .waiting, target: target,
      problem: failure.error.message)
  }
}
