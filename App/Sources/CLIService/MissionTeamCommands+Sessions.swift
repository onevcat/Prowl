import Foundation
import ProwlCLIShared

/// `mission assign --resume | --new` (docs-ai 103.034). A member keeps its agent ID in each session, so its tasks,
/// its questions and its inbox stay.
extension MissionTeamCommands {
  struct Sessions {
    /// The resume of an agent record, with the launch of the Mission.
    var resume:
      @MainActor (AgentsResumeInput, AgentResumeCommandHandler.MemberLaunch, CLICommandContext) async -> CommandResponse
    /// The agent of a record that runs in the pane now.
    var agentID: @MainActor (UUID) -> String?
    /// `agents resume`, for a coordinator.
    var resumeAgent: @MainActor (AgentsResumeInput, CLICommandContext) async -> CommandResponse
    /// The runtime has a resume form and Prowl knows the session. A failed read is not a "no".
    var canResume: @MainActor (String) throws -> Bool
    /// A resume opened a pane and waits for the agent there.
    var isResuming: @MainActor (String) -> Bool
    /// The last session did not lose its tasks completely yet.
    var isSettling: @MainActor (String) -> Bool
    var closePane: @MainActor (UUID) -> Void
    var clock: any Clock<Duration> = ContinuousClock()
  }

  /// The new task of a member. The giver and the brief are read again when it is issued.
  struct NewTask {
    let prompt: String
    let make: () throws -> AgentDispatchStore.MissionTask
  }

  /// Who gets the task of the lead.
  enum Choice {
    case member(MissionMember)
    /// One more member, and the members of its seat that are gone.
    case add(MissionSeat, gone: [MissionMember])
  }

  private final class LaunchOutcome {
    var launched: MissionLauncher.Launched?
    var failure: (any Error)?
    var didStart = false
  }

  private static let settlePolls = 50

  func choose(_ input: MissionAssignInput, in mission: MissionRecord) throws -> Choice {
    let members = try store.missionMembers(of: mission.id)
    if let member = members.first(where: { $0.name == input.target }) { return .member(member) }
    guard let seat = mission.seats.first(where: { $0.name == input.target }) else {
      throw MissionRefusal.unknownSeat(input.target)
    }
    // The seat means nobody that the lead dismissed. Only the name of that member brings it back.
    let candidates = members.filter { $0.seat == seat.name && $0.state != .dismissed }
    let gone = candidates.filter { $0.state == .gone }
    if input.session == .new { return .add(seat, gone: gone) }
    if candidates.isEmpty {
      guard input.session == nil else {
        throw CommandFailure(
          CLIErrorCode.missionMemberUnavailable,
          "The seat \(seat.name) has no member to resume. Give it a task with --prompt, or name a dismissed member.")
      }
      return .add(seat, gone: [])
    }
    let running = candidates.filter { $0.state != .gone }
    let preferred = input.session == .resume ? gone : running
    let matches = preferred.isEmpty ? candidates : preferred
    guard matches.count == 1 else {
      throw CommandFailure(
        CLIErrorCode.targetNotUnique,
        "The seat \(seat.name) has more than one member. Name one: \(matches.map(\.name).joined(separator: ", ")).")
    }
    return .member(matches[0])
  }

  /// Starts a session of a member that exists. The person can type its work later.
  func reopen(
    _ member: MissionMember, _ session: MissionAssignInput.Session, of mission: MissionRecord, task: NewTask?,
    isPerson: Bool = false, context: CLICommandContext
  ) async throws -> MissionAssignPayload {
    guard let agentID = member.agentID, member.state != .starting else { throw unavailable(member) }
    guard try isPerson || task != nil || store.hasOpenWork(agentID: agentID) || awaitsDecision(member) else {
      throw CommandFailure(
        CLIErrorCode.missionStateConflict, "The member \(member.name) has no open task. Give it one with --prompt.")
    }
    let request = try launchRequest(for: member, of: mission)
    switch session {
    case .resume:
      let launch = try placeForResume(of: member, agentID: agentID).map { place in
        (place, { request(place, .resume($0)) }) as ReservedLaunch
      }
      return try await resume(member, of: mission, launch: launch, task: task, context: context, forAssignment: true)
    case .new:
      let source = member.isLead && !isPerson ? mission.parentMissionID : nil
      try store.pauses.checkLaunch(in: mission.id)
      if let source { try store.pauses.checkLaunch(in: source) }
      return try await startNew(
        member, of: mission, at: try await free(member, agentID: agentID), session: .new(agentID: agentID), task: task,
        sourceMissionID: source)
    }
  }

  /// The last session of the member settled its tasks already. A start that fails gives the place back.
  func startNew(
    _ member: MissionMember, of mission: MissionRecord, at place: MissionLaunch, session: MissionLauncher.Session,
    task: NewTask? = nil,
    sourceMissionID: String? = nil
  ) async throws -> MissionAssignPayload {
    var request: MissionLauncher.Request
    do {
      // Read again: the Profile or the worktree can go away while the last session ends.
      request = try launchRequest(for: member, of: mission)(place, session)
    } catch {
      store.release(place, pendingWrites: tasks.pendingWrites)
      throw error
    }
    request.sourceMissionID = sourceMissionID
    if let task { request.task = { (try task.make(), body: task.prompt) } }
    let launched = try await launcher.launch(request)
    return MissionAssignPayload(
      mission: mission.id, member: member.name, session: .new, target: TabTarget(from: launched.target),
      task: launched.task.map { .init(id: $0.record.id, status: .delivered) }, continued: launched.continued,
      warnings: launched.warnings)
  }

  // MARK: - Resume

  private typealias ReservedLaunch = (
    place: MissionLaunch, request: @MainActor (CLIProfileResume) -> MissionLauncher.Request
  )

  /// Continues the session of a member that has its place already. `place` is nil when an earlier resume has a pane.
  func resume(
    _ member: MissionMember, of mission: MissionRecord, at place: MissionLaunch?, context: CLICommandContext
  ) async throws -> MissionAssignPayload {
    let request = try launchRequest(for: member, of: mission)
    let launch = place.map { place in (place, { request(place, .resume($0)) }) as ReservedLaunch }
    return try await resume(member, of: mission, launch: launch, task: nil, context: context)
  }

  private func launchRequest(
    for member: MissionMember, of mission: MissionRecord
  ) throws -> (MissionLaunch, MissionLauncher.Session) -> MissionLauncher.Request {
    let profile = try profile(profileID(of: member, in: mission))
    let worktree = try worktree(of: mission).target
    return { launch, session in
      .init(
        place: launch, mission: mission, member: .init(name: member.name, seat: member.seat), profile: profile,
        worktree: worktree, session: session)
    }
  }

  /// `launch` is nil when an earlier resume has a pane and waits there.
  private func resume(
    _ member: MissionMember, of mission: MissionRecord, launch: ReservedLaunch?, task: NewTask?,
    context: CLICommandContext, forAssignment: Bool = false
  ) async throws -> MissionAssignPayload {
    guard let agentID = member.agentID else { throw unavailable(member) }
    let outcome = LaunchOutcome()
    let response = await sessions.resume(
      AgentsResumeInput(agentID: agentID),
      .init(
        worktree: { [unowned self] in
          do {
            return .ready(try worktree(of: mission).worktree)
          } catch MissionRefusal.worktreeChanged {
            return .changed
          } catch {
            return .missing
          }
        },
        launch: { [launcher] _, _, resume in
          guard let launch else { return .failure(.createFailed("The earlier resume of the member ended. Try again.")) }
          outcome.didStart = true
          do {
            let launched = try await launcher.launch(launch.request(resume))
            outcome.launched = launched
            return UUID(uuidString: launched.target.paneID).map { .success($0) }
              ?? .failure(.createFailed("The new pane of the member could not be resolved."))
          } catch {
            outcome.failure = error
            return .failure(.createFailed(Self.failure(error).error.message))
          }
        }), context)
    // A failed launch gave its place back. After a launch, the end of the pane does it.
    if let launch, !outcome.didStart { store.release(launch.place, pendingWrites: tasks.pendingWrites) }
    if let failure = outcome.failure { throw failure }
    if let error = response.error {
      let hint = task == nil ? "" : " The new task was not given."
      throw CommandFailure(CommandError(code: error.code, message: error.message + hint, details: error.details))
    }
    guard let data = response.data, let result = try? data.decode(as: AgentsResumePayload.self),
      let pane = UUID(uuidString: result.pane.id), let target = environment.resolvePane(pane)
    else { throw MissionRefusal.launchEnded }
    let given =
      if let task { try await give(task.prompt, to: member, at: target, in: mission, task: task.make) } else {
        MissionAssignPayload?.none
      }
    var warnings = outcome.launched?.warnings ?? []
    if forAssignment {
      warnings += given?.warnings ?? []
      warnings += pauseWarnings(in: mission.id, for: result.dispatchIDs ?? [], resumed: true)
    }
    return MissionAssignPayload(
      mission: mission.id, member: member.name, session: .resumed, target: TabTarget(from: target),
      task: given.flatMap { given in
        guard let id = given.task, let status = given.status else { return nil }
        return .init(id: id, status: status, queueReason: given.queueReason)
      },
      continued: result.dispatchIDs ?? [], warnings: warnings)
  }

  /// Nil when an earlier resume has a pane and waits there: this call joins it.
  private func placeForResume(of member: MissionMember, agentID: String) throws -> MissionLaunch? {
    guard member.state == .live else {
      return try store.reserve([.relaunch(memberID: member.id)], in: member.missionID).first
    }
    if let pane = member.pane, sessions.agentID(pane) == agentID {
      throw CommandFailure(
        CLIErrorCode.missionStateConflict,
        "The member \(member.name) is live. Give it a task without --resume, or a new session with --new.")
    }
    guard sessions.isResuming(agentID) else { throw unavailable(member) }
    return nil
  }

  // MARK: - New session

  /// The place for the new session. A live member loses its pane first, but not in the middle of its work.
  private func free(_ member: MissionMember, agentID: String) async throws -> MissionLaunch {
    if member.state == .live, let pane = member.pane {
      let activity = store.activity(of: member)
      if activity.isWorking || activity.hasBackgroundWork {
        throw CommandFailure(
          CLIErrorCode.missionMemberUnavailable,
          "The member \(member.name) \(activity.isWorking ? "works now" : "has a background job"). "
            + "Wait for the end, or send it a message.")
      }
      // The giver does this itself, so it needs no notice about it.
      store.endMissionLaunch(at: pane, reason: .paneClosed, notifies: false, pendingWrites: tasks.pendingWrites)
      sessions.closePane(pane)
    }
    guard let place = try store.reserve([.relaunch(memberID: member.id)], in: member.missionID).first else {
      throw MissionRefusal.launchEnded
    }
    do {
      try await settle(member) { [sessions] in sessions.isSettling(agentID) || sessions.isResuming(agentID) }
      return place
    } catch {
      store.release(place, pendingWrites: tasks.pendingWrites)
      throw error
    }
  }

  /// The tasks of the last session become interrupted a moment after its end. Only then can they change.
  func settle(_ member: MissionMember, while isSettling: () -> Bool) async throws {
    var polls = 0
    while isSettling() {
      guard polls < Self.settlePolls else {
        throw CommandFailure(
          CLIErrorCode.missionMemberUnavailable, "The last session of \(member.name) did not end. Try again.")
      }
      try await sessions.clock.sleep(for: .milliseconds(100))
      polls += 1
    }
  }

  // MARK: - Helpers

  /// The giver can return the submission of the member only when the member has a session.
  private func awaitsDecision(_ member: MissionMember) throws -> Bool {
    try store.missionTasks(of: member.missionID).contains {
      $0.binding?.agentID == member.agentID && $0.record.state == .completed && $0.binding?.task?.decision == nil
    }
  }

  func worktree(of mission: MissionRecord) throws -> (worktree: Worktree, target: TabResolvedTarget) {
    try worktree(mission.worktree)
  }

  func worktree(_ saved: MissionWorktree) throws -> (worktree: Worktree, target: TabResolvedTarget) {
    let target = try environment.resolveWorktree(saved.id).get()
    guard let worktree = environment.worktree(target.worktreeID) else { throw MissionRefusal.worktreeMissing }
    try store.checkWorktree(worktree, is: saved)
    return (worktree, target)
  }

  private func profileID(of member: MissionMember, in mission: MissionRecord) throws -> String {
    guard let seat = mission.seats.first(where: { $0.name == member.seat }) else {
      throw MissionRefusal.unknownSeat(member.seat)
    }
    return seat.profileID
  }

  func unavailable(_ member: MissionMember) -> CommandFailure { member.unavailable }
}

extension MissionMember {
  var unavailable: CommandFailure {
    let command = assignCommand
    let reason =
      switch state {
      case .starting: "is starting. Try again in a moment."
      case .live, .unconfirmed:
        "has a pane, but its agent does not run there now. Look at the pane, or give the member a new session: "
          + "\(command) --new"
      case .gone:
        "is gone. It keeps its open tasks. Continue its session with \(command) --resume, or give it a new one "
          + "with \(command) --new."
      case .dismissed:
        "is dismissed. Bring it back with one of these commands. Add --prompt - when it has no task to continue."
          + "\n\(command) --resume\n\(command) --new"
      }
    return CommandFailure(CLIErrorCode.missionMemberUnavailable, "The member \(name) \(reason)")
  }
}
