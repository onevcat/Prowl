import Foundation
import ProwlCLIShared

/// `mission start`, `assign`, `report`, `close` and `card` (docs-ai 103.029). Extensions have the other commands.
@MainActor
final class MissionTeamCommands {
  struct Environment {
    var caller: @MainActor (CLICommandContext) throws -> (MissionCaller, CallerPane?)
    var profiles: @MainActor () -> [AgentProfile]
    /// A worktree by its ID, path or name.
    var resolveWorktree: @MainActor (String) -> Result<TabResolvedTarget, TargetResolverError>
    var worktree: @MainActor (Worktree.ID) -> Worktree?
    /// Calls `check` with the root of the repository before it makes the worktree.
    var createWorktree:
      @MainActor (
        WorktreeCreateInput, CLICommandContext, _ check: @escaping @MainActor @Sendable (_ root: String) throws -> Void
      ) async -> CommandResponse
    var resolvePane: @MainActor (UUID) -> TabResolvedTarget?
    var currentBinding: @MainActor (TabResolvedTarget) throws -> AgentDispatchBinding
    /// The folder trust question that can stop a launch of the Profile in the worktree.
    var trustQuestion: @MainActor (AgentProfile, MissionWorktree) -> FolderTrustQuestion?
    var assign:
      @MainActor (TabResolvedTarget, () -> Result<AgentDispatchSnapshot, any Error>) async -> Result<
        AgentDispatchCommandPayload, CommandFailure
      >
    var report: @MainActor (TaskInput, CallerPane, _ isForced: Bool) async throws -> DispatchCompleteCommandPayload
    /// The agent in this pane has no network. A resumed session gets no card, but it can ask for it.
    var reachesOnlyProwl: @MainActor (UUID) -> Bool = { _ in false }
    /// Nil for a folder without Git, and when Git does not answer in time.
    var headCommit: @MainActor (Worktree) async -> String? = { _ in nil }
    var closer: MissionCloser
    var clock: any Clock<Duration> = ContinuousClock()
  }

  private typealias MissionTask = AgentDispatchStore.MissionTask

  let store: CoordinationStore
  let tasks: AgentDispatchStore
  let launcher: MissionLauncher
  let environment: Environment
  let sessions: Sessions
  /// Starts without an answer. Each of them can still fail and remove its Mission.
  private var starting: Set<String> = []
  /// The number of actions of a lead that need a brief now.
  private var briefUsers: [String: Int] = [:]
  /// Briefs that an action opened, while no action with them succeeded.
  private var unusedBriefs: Set<String> = []

  init(
    store: CoordinationStore, tasks: AgentDispatchStore, launcher: MissionLauncher, environment: Environment,
    sessions: Sessions
  ) {
    self.store = store
    self.tasks = tasks
    self.launcher = launcher
    self.environment = environment
    self.sessions = sessions
  }

  // MARK: - Start

  func start(_ input: MissionStartInput, context: CLICommandContext) async throws -> MissionStartPayload {
    try check(input.validationErrorMessage)
    let (caller, pane) = try environment.caller(context)
    let parent = try parent(caller, pane: pane)
    guard parent == .person || input.brief != nil else {
      throw CommandFailure(CLIErrorCode.invalidArgument, "An agent must give the lead a brief. Use --brief.")
    }
    let incomplete = CommandFailure(
      CLIErrorCode.missionStateConflict, "This start is not complete. Try again in a moment.")
    guard starting.insert(input.id).inserted else { throw incomplete }
    defer { starting.remove(input.id) }
    if let mission = try store.mission(id: input.id) {
      guard mission.parent == parent else { throw MissionRefusal.duplicateID }
      // A lock can delay the removal of a failed start.
      guard mission.state != .starting else { throw incomplete }
      return try payload(mission)
    }
    let profiles = try input.seats.map { seat in (seat: seat.name, profile: try profile(seat.profile)) }
    guard let leadProfile = profiles.first(where: { $0.seat == MissionSeat.lead })?.profile else {
      throw MissionRefusal.unknownSeat(MissionSeat.lead)
    }
    // Before a new worktree is made. The registration checks all of it again.
    try store.checkStart(parent: parent)
    try checkProfiles(profiles, parent: parent)

    var warnings: [MissionWarning] = []
    var created: String?
    let target: TabResolvedTarget
    switch input.place {
    case .current:
      guard let pane else { throw MissionRefusal.worktreeMissing }
      target = try environment.resolveWorktree(pane.worktreeID).get()
    case .existing(let reference): target = try environment.resolveWorktree(reference).get()
    case .new(let request):
      let response = await environment.createWorktree(request, context) { [self] root in
        do {
          try store.checkRepository(root, parent: parent)
          try checkProfiles(profiles, parent: parent)
        } catch {
          throw Self.failure(error)
        }
      }
      if let error = response.error { throw CommandFailure(error) }
      guard let data = response.data, let value = try? data.decode(as: WorktreeCreateCommandPayload.self) else {
        throw CommandFailure(CLIErrorCode.worktreeCreateFailed, "The new worktree has no usable result.")
      }
      created = value.worktree.path
      warnings = (value.warnings ?? []).map { .init(code: $0.code.rawValue, message: $0.message) }
      do {
        target = try environment.resolveWorktree(value.worktree.id).get()
      } catch {
        throw keeping(created, Self.failure(error))
      }
    }
    let lead: MissionLauncher.Launched?
    do {
      let start = try await startLead(input, parent: parent, seats: profiles, profile: leadProfile, target: target)
      warnings += start.warnings
      lead = start.lead
    } catch {
      throw keeping(created, Self.failure(error))
    }
    return try started(input.id, pane: lead.flatMap { UUID(uuidString: $0.target.paneID) }, warnings: warnings)
  }

  /// The lead runs already, so a failed read is not a failed start.
  private func started(_ id: String, pane: UUID?, warnings: [MissionWarning]) throws -> MissionStartPayload {
    do {
      guard let mission = try store.mission(id: id) else { throw MissionRefusal.notFound }
      return try payload(mission, warnings: warnings)
    } catch {
      throw MissionStartUnread(id: id, pane: pane)
    }
  }

  /// The person can limit the Profiles of a coordinator. The limit counts at each level below it.
  private func checkProfiles(_ seats: [(seat: String, profile: AgentProfile)], parent: MissionParent) throws {
    guard let permitted = try store.permittedProfiles(parent: parent),
      let refused = seats.first(where: { !permitted.contains($0.profile.id.uuidString) })
    else { return }
    throw MissionRefusal.profileNotPermitted(
      refused.profile.name, seat: refused.seat, permitted: environment.profiles().names(of: permitted))
  }

  private func startLead(
    _ input: MissionStartInput, parent: MissionParent, seats: [(seat: String, profile: AgentProfile)],
    profile: AgentProfile,
    target: TabResolvedTarget
  ) async throws -> (lead: MissionLauncher.Launched?, warnings: [MissionWarning]) {
    guard let worktree = environment.worktree(target.worktreeID) else { throw MissionRefusal.worktreeMissing }
    guard worktree.location.localURL != nil else {
      throw CommandFailure(CLIErrorCode.invalidArgument, "A Mission cannot use a remote folder.")
    }
    let startCommit = await environment.headCommit(worktree)
    // The person can give the Mission of this parent to a different coordinator while the worktree is made.
    try checkProfiles(seats, parent: parent)
    let reservation = try store.registerMission(
      MissionRegistration(
        id: input.id, name: input.name ?? worktree.name, worktree: worktree, parent: parent,
        seats: seats.map { MissionSeat(name: $0.seat, profileID: $0.profile.id.uuidString) },
        initialBrief: input.brief, protocolText: input.protocolText, submitGates: input.gates, startCommit: startCommit)
    )
    guard let place = reservation.lead else { return (nil, []) }
    let mission = reservation.mission
    var request = MissionLauncher.Request(
      place: place, mission: mission, member: .init(name: MissionSeat.lead, seat: MissionSeat.lead), profile: profile,
      worktree: target, sourceMissionID: mission.parentMissionID)
    if let brief = input.brief {
      request.task = { [unowned self] in (try self.brief(of: mission, source: mission.parentMissionID), body: brief) }
    }
    // Before the launch, because the runtime can write its settings when it starts.
    let warnings = trustWarnings(seats, in: mission.worktree)
    do {
      let lead = try await launcher.launch(request)
      return (lead, warnings + lead.warnings)
    } catch {
      store.removeMissionFiles(mission.id)
      throw error
    }
  }

  /// A member that waits for the answer to a folder trust question does no work, and nothing else tells the person.
  private func trustWarnings(
    _ seats: [(seat: String, profile: AgentProfile)], in worktree: MissionWorktree
  ) -> [MissionWarning] {
    var checked: Set<UUID> = []
    return seats.map(\.profile).filter { checked.insert($0.id).inserted }.compactMap { profile in
      guard let question = environment.trustQuestion(profile, worktree) else { return nil }
      let names = seats.filter { $0.profile.id == profile.id }.map(\.seat).joined(separator: ", ")
      let runtime = AgentRuntimeAdapterRegistry.profileAdapter(for: profile.runtime)?.displayName ?? profile.name
      var message = "\(runtime) can stop at its folder trust question (Profile “\(profile.name)”, seats: \(names)). "
      switch question {
      case .oncePerRepository(let root):
        message += "Start it one time in \(root) and trust the folder, or answer in the pane of the member."
      case .perFolder:
        message += "It asks in each new worktree. Answer in the pane of the member."
      }
      return MissionWarning(code: Self.trustWarningCode, message: message)
    }
  }

  private static let trustWarningCode = "FOLDER_NOT_TRUSTED"

  /// A failed start does not delete a worktree: it can have the result of a setup script.
  private func keeping(_ worktree: String?, _ failure: CommandFailure) -> CommandFailure {
    guard let worktree else { return failure }
    return CommandFailure(
      CommandError(
        code: failure.error.code,
        message: failure.error.message + " The new worktree stays at \(worktree). Use it with --worktree.",
        details: failure.error.details))
  }

  private func payload(_ mission: MissionRecord, warnings: [MissionWarning] = []) throws -> MissionStartPayload {
    MissionStartPayload(
      mission: try MissionCommandHandler.status(of: mission, in: store, state: shownState),
      brief: try store.missionTasks(of: mission.id).first { $0.binding?.task?.isBrief == true }?.record.id,
      warnings: warnings)
  }

  // MARK: - Assign

  func assign(_ input: MissionAssignInput, context: CLICommandContext) async throws -> MissionAssignPayload {
    try check(input.validationErrorMessage)
    let (caller, pane) = try environment.caller(context)
    if let pane, let member = try member(at: pane), input.mission == nil || input.mission == member.missionID {
      guard member.isLead else {
        throw CommandFailure(
          CLIErrorCode.missionNotPermitted, "Only the lead gives tasks. Send your result with prowl task done.")
      }
      guard let mission = try store.mission(id: member.missionID) else { throw MissionRefusal.notFound }
      return try await assign(input, to: mission, lead: member, pane: pane.surfaceID, context: context)
    }
    guard let id = input.mission else {
      throw CommandFailure(CLIErrorCode.missionContextRequired, "Name the Mission with --mission <id>.")
    }
    guard let mission = try store.mission(id: id) else { throw MissionRefusal.notFound }
    // The person can do each action of a parent.
    let parent = try parent(caller, pane: pane)
    guard parent == .person || parent == mission.parent else {
      if case .agent(let agentID) = parent, let change = try store.parentChange(of: id, for: agentID) { throw change }
      throw CommandFailure(CLIErrorCode.missionNotPermitted, "Only the parent of this Mission can give it a brief.")
    }
    guard input.target == MissionSeat.lead else {
      throw CommandFailure(
        CLIErrorCode.missionNotPermitted, "The parent gives work only to the lead. The lead gives it to its team.")
    }
    // Before the hints about the lead: none of them helps while the Mission is closed.
    guard mission.state != .closed else {
      throw CommandFailure(
        CLIErrorCode.missionStateConflict,
        "The Mission is closed. Continue its team with prowl mission reopen \(mission.id), then give the lead a brief.")
    }
    return try await assignBrief(input, to: mission, isPerson: parent == .person, context: context)
  }

  /// The next brief, from the parent to the lead, or a new session of the lead.
  private func assignBrief(
    _ input: MissionAssignInput, to mission: MissionRecord, isPerson: Bool, context: CLICommandContext
  ) async throws -> MissionAssignPayload {
    guard let lead = try store.missionMembers(of: mission.id).first(where: \.isLead) else {
      throw MissionRefusal.notFound
    }
    let brief = { [unowned self] in
      var task = try self.brief(of: mission, source: isPerson ? nil : mission.parentMissionID)
      task.isFollowUpBrief = true
      return task
    }
    if let session = input.session {
      // The answer must come before a pane closes or opens.
      if input.prompt != nil { _ = try brief() }
      return try await reopen(
        lead, session, of: mission, task: input.prompt.map { .init(prompt: $0, make: brief) }, isPerson: isPerson,
        context: context)
    }
    guard let target = livePane(of: lead) else { throw unavailable(lead) }
    return try await give(input.prompt ?? "", to: lead, at: target, in: mission, task: brief)
  }

  private func assign(
    _ input: MissionAssignInput, to mission: MissionRecord, lead: MissionMember, pane: UUID,
    context: CLICommandContext
  ) async throws -> MissionAssignPayload {
    guard input.target != MissionSeat.lead else {
      throw CommandFailure(CLIErrorCode.missionNotPermitted, "The lead cannot give a task to itself.")
    }
    let choice = try choose(input, in: mission)
    guard let prompt = input.prompt else {
      guard case .member(let member) = choice, let session = input.session else {
        throw CommandFailure(CLIErrorCode.invalidArgument, "A new member needs its first task. Use --prompt.")
      }
      return try await reopen(member, session, of: mission, task: nil, context: context)
    }
    try store.admitTask(in: mission.id)
    if input.session == nil, case .member(let member) = choice, livePane(of: member) == nil {
      throw unavailable(member)
    }
    return try await withBrief(of: mission, lead: lead, pane: pane) { [unowned self] brief in
      let task = NewTask(prompt: prompt) {
        try self.memberTask(of: mission, brief: brief, lead: lead, pane: pane)
      }
      switch choice {
      case .add(let seat, let gone):
        return try await self.startMember(seat, of: mission, task: task, gone: gone)
      case .member(let member):
        if let session = input.session {
          return try await self.reopen(member, session, of: mission, task: task, context: context)
        }
        guard let target = self.livePane(of: member) else { throw self.unavailable(member) }
        return try await self.give(prompt, to: member, at: target, in: mission, task: task.make)
      }
    }
  }

  private func startMember(
    _ seat: MissionSeat, of mission: MissionRecord, task: NewTask, gone: [MissionMember]
  ) async throws -> MissionAssignPayload {
    let profile = try profile(seat.profileID)
    let worktree = try worktree(of: mission).target
    guard let place = try store.reserve([.member(seat: seat.name)], in: mission.id).first,
      let name = place.memberName
    else { throw MissionRefusal.launchEnded }
    let launched = try await launcher.launch(
      .init(
        place: place, mission: mission, member: .init(name: name, seat: seat.name), profile: profile,
        worktree: worktree, task: { (try task.make(), body: task.prompt) }))
    guard let id = launched.task?.record.id else { throw MissionRefusal.launchEnded }
    let others = gone.map { member in
      MissionWarning(
        code: "MEMBER_GONE",
        message: "\(name) is one more member. \(member.name) is still gone and keeps its open tasks. "
          + "To give \(member.name) a new session, use its name: \(member.assignCommand) --new")
    }
    return MissionAssignPayload(
      mission: mission.id, member: name, started: true, target: TabTarget(from: launched.target),
      task: .init(id: id, status: .delivered), warnings: launched.warnings + others)
  }

  func give(
    _ prompt: String, to member: MissionMember, at target: TabResolvedTarget, in mission: MissionRecord,
    task: @escaping () throws -> AgentDispatchStore.MissionTask
  ) async throws -> MissionAssignPayload {
    let payload = try await environment.assign(target) { [unowned self] in
      Result { try self.issue(task(), body: prompt, at: target) }
    }.get()
    return MissionAssignPayload(
      mission: mission.id, member: member.name, target: payload.target,
      task: .init(id: payload.dispatch.id, status: payload.status ?? .queued, queueReason: payload.queueReason),
      warnings: payload.status == .delivered ? [] : pauseWarnings(in: mission.id, for: [payload.dispatch.id]))
  }

  func pauseWarnings(in mission: String, for ids: [String], resumed: Bool = false) -> [MissionWarning] {
    let pauses = store.pauses
    guard !pauses.isEmpty else { return [] }
    let local = pauses.holds(mission)
    guard local || ids.contains(where: { tasks.snapshot(dispatchID: $0)?.binding?.task.map(pauses.holds) == true })
    else { return [] }
    let reason = local ? "The Mission is paused." : "The parent Mission is paused."
    let wait =
      resumed
      ? (local ? "The digest waits until the pause ends." : "The digest omits its tasks until the pause ends.")
      : "The task stays queued until the pause ends. Do not send it again."
    return [.init(code: "MISSION_PAUSED", message: reason + " " + wait)]
  }

  private func issue(_ task: MissionTask, body: String, at target: TabResolvedTarget) throws -> AgentDispatchSnapshot {
    let binding = try environment.currentBinding(target)
    let issued = try tasks.issue(task, body: body)
    do {
      try tasks.bind(dispatchID: issued.record.id, binding: binding)
    } catch {
      tasks.cancelIssuance(dispatchID: issued.record.id)
      throw error
    }
    return tasks.snapshot(dispatchID: issued.record.id) ?? issued
  }

  // MARK: - Briefs

  /// A brief from the parent. One brief is open at a time.
  private func brief(of mission: MissionRecord, source: String? = nil) throws -> MissionTask {
    // While the lead starts, a different agent can become the parent. The result would go to the former one.
    guard try store.missionParent(of: mission.id) == mission.parent else {
      throw CommandFailure(
        CLIErrorCode.missionStateConflict,
        "The Mission \(mission.id) got a new parent while this command ran, so the lead did not get the brief. "
          + "See prowl mission status \(mission.id), then give the brief again.")
    }
    if let open = try store.currentBrief(of: mission.id) {
      let lead = try store.missionMembers(of: mission.id).first(where: \.isLead)
      let change =
        if let lead, lead.isAway {
          "The lead is gone. To continue the brief, use \(lead.assignCommand) --resume, or --new, without --prompt."
        } else {
          "To change the work, send the lead a message."
        }
      throw CommandFailure(
        CLIErrorCode.missionBriefOpen,
        "The brief \(open.record.id) has no decision. "
          + (open.record.state == .completed ? "Accept, return or cancel its result first" : "Cancel it first")
          + " (prowl task read \(open.record.id)). \(change)")
    }
    let giver: TaskParty
    var giverID: String?
    switch mission.parent {
    case .person: giver = .person
    case .agent(let id):
      // The parent can be suspended. A resume moves the giver to the new pane.
      let last = try store.inboxPane(for: id) ?? store.agent(id: id).flatMap { UUID(uuidString: $0.lastPane) }
      guard let last else { throw MissionRefusal.parentNotDurable }
      (giver, giverID) = (.pane(last), id)
    }
    return MissionTask(
      missionID: mission.id, isBrief: true, giver: giver, giverAgentID: giverID, serves: try servedTask(by: giver),
      sourceMissionID: source)
  }

  /// The task that the parent agent does with this Mission, when only one is possible.
  private func servedTask(by giver: TaskParty) throws -> String? {
    guard case .pane(let pane) = giver else { return nil }
    let held = tasks.pendingDispatches(surfaceID: pane).filter { $0.binding?.task != nil }
    if held.count == 1 { return held[0].record.id }
    return held.first { $0.binding?.task?.isBrief == true }?.record.id
  }

  private func memberTask(
    of mission: MissionRecord, brief: String, lead: MissionMember, pane: UUID
  ) throws -> MissionTask {
    // The parent can cancel the brief and give a different one while the member starts.
    guard try store.currentBrief(of: mission.id)?.record.id == brief else {
      throw CommandFailure(CLIErrorCode.missionStateConflict, "The brief of the Mission ended, so the task has no use.")
    }
    return MissionTask(
      missionID: mission.id, giver: .pane(pane), giverAgentID: lead.agentID, serves: brief)
  }

  /// The person can give work to the lead by typing. The first action of the lead then opens a brief with no text,
  /// so its result has the same decision as each other result. When each action that uses the brief fails, the brief
  /// goes away again.
  private func withBrief<Value>(
    of mission: MissionRecord, lead: MissionMember, pane: UUID, _ action: (_ brief: String) async throws -> Value
  ) async throws -> Value {
    let id: String
    if let open = try store.currentBrief(of: mission.id) {
      id = open.record.id
    } else {
      guard let target = livePane(of: lead) else { throw unavailable(lead) }
      id = try issue(try brief(of: mission), body: Self.emptyBrief, at: target).record.id
      unusedBriefs.insert(id)
    }
    briefUsers[id, default: 0] += 1
    defer { briefUsers[id] = briefUsers[id].flatMap { $0 > 1 ? $0 - 1 : nil } }
    do {
      let value = try await action(id)
      unusedBriefs.remove(id)
      return value
    } catch {
      if briefUsers[id] == 1, unusedBriefs.remove(id) != nil { tasks.cancelIssuance(dispatchID: id) }
      throw error
    }
  }

  private static let emptyBrief =
    "This brief has no text. The lead got its work directly in its pane."

  // MARK: - Report

  func report(_ input: MissionReportInput, context: CLICommandContext) async throws -> MissionReportPayload {
    try check(input.validationErrorMessage)
    guard let pane = try environment.caller(context).1, let lead = try member(at: pane) else {
      throw CommandFailure(
        CLIErrorCode.missionContextRequired, "Run this command in the pane of the lead of a Mission.")
    }
    guard lead.isLead else {
      throw CommandFailure(
        CLIErrorCode.missionNotPermitted, "Only the lead reports to the parent. Send your result with prowl task done.")
    }
    guard let mission = try store.mission(id: lead.missionID) else { throw MissionRefusal.notFound }
    func answer(_ id: String, _ assignment: Int) async throws -> MissionReportPayload {
      if !input.force, tasks.snapshot(dispatchID: id)?.record.state == .pending {
        // The submission makes the check again, so the list of this wait has no use.
        _ = try await MissionOpenWork.afterTurns(clock: environment.clock) { try store.openWork(of: mission.id) }
      }
      let payload: DispatchCompleteCommandPayload
      do {
        payload = try await environment.report(
          TaskInput(
            action: input.outcome == .succeeded ? .done : .fail, id: id, assignment: assignment,
            summary: input.summary),
          pane, input.force)
      } catch AgentDispatchStoreError.alreadyCompleted {
        throw waitingResult(id)
      }
      let task = tasks.snapshot(dispatchID: id)?.binding?.task
      return MissionReportPayload(
        mission: mission.id, kind: input.kind, task: id, assignment: assignment, submission: payload.submission ?? 1,
        outcome: input.outcome, replayed: payload.replayed, openWork: task?.current?.facts.openWork,
        personDecides: task?.giver == TaskParty.person.stored && task?.decision == nil ? true : nil)
    }
    if let id = input.task, let assignment = input.assignment {
      guard let task = tasks.snapshot(dispatchID: id)?.binding?.task, task.mission == mission.id, task.isBrief == true
      else {
        throw CommandFailure(CLIErrorCode.dispatchNotFound, "The task \(id) is not a brief of this Mission.")
      }
      return try await answer(id, assignment)
    }
    if let open = try store.currentBrief(of: mission.id), let task = open.binding?.task {
      return try await answer(open.record.id, task.assignment)
    }
    // A retry can arrive after the decision. Without this it would open a new brief.
    if let last = try store.lastBrief(of: mission.id), let task = last.binding?.task, task.decision == .accepted,
      case .completed(_, let outcome, let summary, _, _) = last.record, outcome == input.outcome,
      summary == input.summary
    {
      return MissionReportPayload(
        mission: mission.id, kind: input.kind, task: last.record.id, assignment: task.assignment,
        submission: task.number ?? 1, outcome: outcome, replayed: true)
    }
    return try await withBrief(of: mission, lead: lead, pane: pane.surfaceID) { brief in
      try await answer(brief, 1)
    }
  }

  /// The person asks for a change, and the lead sends a new result without the return.
  private func waitingResult(_ id: String) -> any Error {
    guard let task = tasks.snapshot(dispatchID: id)?.binding?.task, task.giver == TaskParty.person.stored,
      task.decision == nil, let submission = task.number
    else { return AgentDispatchStoreError.alreadyCompleted }
    return CommandFailure(
      CLIErrorCode.dispatchAlreadyCompleted,
      "A different result of this brief waits for the decision of the person. When they asked here for changes, first "
        + "give their words on stdin to `prowl task return \(id) --assignment \(task.assignment) "
        + "--submission \(submission) --reason - --from-person`. Then send the new result with the new assignment "
        + "number.")
  }

  // MARK: - Close

  func close(_ id: String, context: CLICommandContext) async throws -> MissionClosePayload {
    let (caller, pane) = try environment.caller(context)
    return try await environment.closer.close(id, by: parent(caller, pane: pane), clock: environment.clock)
  }

  // MARK: - Card

  /// For each caller, also for an agent that the person started by hand.
  func coordinatorCard() -> MissionCardPayload {
    .init(mission: nil, member: CoordinationStore.coordinatorName, text: CoordinatorCard.text())
  }

  func card(context: CLICommandContext) throws -> MissionCardPayload {
    let pane = try environment.caller(context).1
    if let pane, case .coordinator(let id) = try store.missionPane(at: pane.surfaceID) {
      let request = try store.inboxOwner(at: pane.surfaceID).flatMap(store.coordinator(agentID:))?.request
      let text = CoordinatorCard.text(
        repositories: request?.repositories, profiles: request?.profiles.map(environment.profiles().names(of:)),
        hasNetwork: !environment.reachesOnlyProwl(pane.surfaceID))
      return .init(mission: id, member: CoordinationStore.coordinatorName, text: text)
    }
    guard let pane, let member = try member(at: pane) else {
      throw CommandFailure(CLIErrorCode.missionContextRequired, "Run this command in the pane of a member.")
    }
    guard let mission = try store.mission(id: member.missionID) else { throw MissionRefusal.notFound }
    return MissionCardPayload(
      mission: mission.id, member: member.name,
      text: MissionCard.text(
        mission: mission, member: .init(name: member.name, seat: member.seat),
        protocolText: try mission.protocolBody.map(store.readBody),
        hasNetwork: !environment.reachesOnlyProwl(pane.surfaceID)))
  }

  // MARK: - Helpers

  private func check(_ problem: String?) throws {
    if let problem { throw CommandFailure(CLIErrorCode.invalidArgument, problem) }
  }

  /// The member whose agent runs in this pane now. It is nil in the shell that a member left.
  func member(at pane: CallerPane) throws -> MissionMember? {
    guard case .member(let member) = try store.missionPane(at: pane.surfaceID),
      member.state == .live, member.pane == pane.surfaceID
    else { return nil }
    return member
  }

  func parent(_ caller: MissionCaller, pane: CallerPane?) throws -> MissionParent {
    switch caller {
    case .person: return .person
    case .agent(let party, isItself: true):
      if party.membership != nil {
        guard let pane, try member(at: pane) != nil else { break }
      }
      guard let id = party.agentID else { throw MissionRefusal.parentNotDurable }
      return .agent(agentID: id)
    case .agent, .unknown: break
    }
    throw CommandFailure(
      CLIErrorCode.missionContextRequired,
      "Run this command in the Prowl pane of the agent that gives the work, or in a pane that no agent made.")
  }

  /// Nil also while a resumed pane does not host its agent yet: a task there would belong to no agent.
  private func livePane(of member: MissionMember) -> TabResolvedTarget? {
    guard shownState(of: member) == .live, let pane = member.pane else { return nil }
    return environment.resolvePane(pane)
  }

  /// The store counts a resumed pane as live from its start. Here it is live when Prowl confirmed the session.
  func shownState(of member: MissionMember) -> MissionMemberState {
    guard member.state == .live else { return member.state }
    guard let pane = member.pane, let agentID = member.agentID, sessions.agentID(pane) == agentID else {
      return .unconfirmed
    }
    return .live
  }

  /// The member starts now and continues its tasks. A member that failed is not one of these.
  func isResuming(_ member: MissionMember) -> Bool {
    member.state == .starting || member.state == .live && member.agentID.map(sessions.isResuming) == true
  }

  func profile(_ reference: String) throws -> AgentProfile {
    switch LifecycleCommandHandler.resolveProfile(reference, in: environment.profiles()) {
    case .success(let profile): return profile
    case .failure(.notFound(let message)): throw CommandFailure(CLIErrorCode.profileNotFound, message)
    case .failure(.notUnique(let message)): throw CommandFailure(CLIErrorCode.profileNotUnique, message)
    }
  }
}

extension MissionTeamCommands {
  static func failure(_ error: any Error) -> CommandFailure { MissionCommandHandler.failure(error) }
}
