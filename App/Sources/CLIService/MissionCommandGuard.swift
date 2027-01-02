import Foundation
import ProwlCLIShared

/// The agent that made a pane with a command. A pane keeps it for its life, because the pane
/// can outlive the agent. A pane that opens again after a restart has none: its ID is new, and
/// the agents of the earlier process are gone.
nonisolated struct PaneMaker: Sendable, Equatable {
  let surfaceID: UUID
  let agentID: String?

  /// The agent whose command runs now. A new pane reads it.
  @TaskLocal static var current: PaneMaker?
}

/// `isItself` is false for a pane that belongs to a Mission and is not the current pane of a member.
nonisolated struct MissionPanePlace: Sendable, Equatable {
  let party: MissionParty
  var isItself = true
}

/// An open pane in `workflow run`.
nonisolated enum MissionWorkflowUse: Sendable, Equatable {
  /// Nil when the source is only a worktree.
  case source(UUID?)
  case role(UUID)
}

/// Applies `MissionSpeakerPolicy` to the commands that name a pane or use the authority of the
/// caller. `WorkflowRuntimeCoordinator` asks it about a run, because the panes are known there.
@MainActor
struct MissionCommandGuard {
  var resolveCaller: (CLICommandContext) -> CallerPane?
  /// The pane that limits a caller with no pane of its own.
  var tokenPane: (CLICommandContext) -> UUID? = { _ in nil }
  /// The place of a pane in a Mission. A member keeps its place when only the shell is left.
  var place: (UUID) throws -> MissionPanePlace? = { _ in nil }
  var memberWithID: (String) throws -> MissionParty? = { _ in nil }
  /// The holder of a task and its giver. Nil when neither is a member of a Mission.
  var missionTask: (String) throws -> MissionTarget? = { _ in nil }
  var questionAsker: (String) throws -> MissionParty? = { _ in nil }
  /// Tells an agent that it is no longer the parent of a Mission. Nil when it never was.
  var parentChange: (_ missionID: String, _ agentID: String) throws -> MissionRefusal? = { _, _ in nil }
  var agentID: (UUID) -> String? = { _ in nil }
  var hasAgent: (UUID) -> Bool
  var maker: (UUID) -> PaneMaker? = { _ in nil }
  /// The pane that a selector names, and all panes of its tab.
  var resolve: (TargetSelector) -> (pane: UUID, tab: [UUID])?
  /// The panes that `close` ends: one pane, or all panes of a tab.
  var resolveClose: (TargetSelector) -> [UUID]

  func caller(_ context: CLICommandContext) throws -> MissionCaller {
    try identify(context).caller
  }

  /// The agent to record on the panes that this command makes.
  func paneMaker(_ context: CLICommandContext) -> PaneMaker? {
    if let identity = try? identify(context) { return identity.maker }
    // The Mission records cannot be read. This pane can be the shell that a member left, so the new
    // pane must not become a pane of the person.
    guard let pane = resolveCaller(context)?.surfaceID ?? tokenPane(context) else { return nil }
    return maker(pane) ?? PaneMaker(surfaceID: pane, agentID: agentID(pane))
  }

  func refusal(for command: Command, context: CLICommandContext) -> MissionBoundaryRefusal? {
    let checks = checks(for: command)
    guard !checks.isEmpty else { return nil }
    return refusal(context) {
      try checks.compactMap { action, subject in
        guard let subject else { return (action, nil) }
        // The command itself reports a subject that does not exist.
        return try target(subject, context).map { (action, $0) }
      }
    }
  }

  func refusal(_ use: MissionWorkflowUse, context: CLICommandContext) -> MissionBoundaryRefusal? {
    refusal(context) {
      switch use {
      case .source(let pane):
        let isCaller = pane != nil && pane == resolveCaller(context)?.surfaceID
        return [(.startWorkflow(fromCallerPane: isCaller), try pane.map(target))]
      case .role(let pane):
        return [(.takeWorkflowRole, try target(pane))]
      }
    }
  }

  /// An action on a workflow run. A run belongs to a Mission when a member started it or has a
  /// role in it.
  func refusal(
    _ action: MissionSpeakerAction, onRunOf maker: PaneMaker?, panes: Set<UUID>, context: CLICommandContext
  ) -> MissionBoundaryRefusal? {
    refusal(context) {
      let maker = try maker.flatMap(party(of:))
      return try [(action, MissionTarget(party: nil, maker: maker))]
        + panes.map { (action, MissionTarget(party: try target($0).party, maker: maker)) }
    }
  }

  private func refusal(
    _ context: CLICommandContext, _ checks: () throws -> [(MissionSpeakerAction, MissionTarget?)]
  ) -> MissionBoundaryRefusal? {
    do {
      let caller = try caller(context)
      // The person is never refused, also when the records of the target cannot be read.
      guard caller != .person else { return nil }
      let refusal = try checks().lazy.compactMap { action, target in
        try refusal(action, from: caller, to: target)
      }.first
      guard refusal != nil, case .agent = caller, resolveCaller(context) == nil else { return refusal }
      return .init(
        message: "This process has the member token of a Mission, but it is no longer in the pane of the member. "
          + "Give its result to the agent in that pane, and let the agent run the command.")
    } catch {
      return .init(
        message: "Prowl cannot read its Mission records, so it cannot check this command: "
          + error.localizedDescription)
    }
  }

  private func refusal(
    _ action: MissionSpeakerAction, from caller: MissionCaller, to target: MissionTarget?
  ) throws -> MissionBoundaryRefusal? {
    guard let refusal = MissionSpeakerPolicy.refusal(action, from: caller, to: target) else { return nil }
    guard case .agent(let sender, isItself: true) = caller, let agent = sender.agentID,
      let mission = target?.party?.membership?.missionID, let change = try parentChange(mission, agent)
    else { return refusal }
    return .init(message: MissionCommandHandler.failure(change).error.message)
  }

  // MARK: - Who

  private func identify(_ context: CLICommandContext) throws -> (caller: MissionCaller, maker: PaneMaker?) {
    if context.origin != .socket { return (.person, nil) }
    guard let pane = resolveCaller(context)?.surfaceID else {
      guard let pane = tokenPane(context), let party = try place(pane)?.party else { return (.unknown, nil) }
      return (.agent(party, isItself: false), PaneMaker(surfaceID: pane, agentID: party.agentID))
    }
    let place = try place(pane)
    // A resumed pane has its place at once. It has the authority of the member only when Prowl confirmed its session.
    if let place, place.isItself, let id = place.party.agentID, id == agentID(pane) {
      return itself(place.party, at: pane)
    }
    let maker = maker(pane)
    // An agent that a member started in its own shell pane is still inside the limits of that member.
    if let maker, let party = try party(of: maker), party.membership != nil {
      return (.agent(party, isItself: false), maker)
    }
    if let place { return (.agent(place.party, isItself: false), PaneMaker(surfaceID: pane, agentID: nil)) }
    if hasAgent(pane) { return itself(.init(agentID: agentID(pane)), at: pane) }
    if let maker, let party = try party(of: maker) { return (.agent(party, isItself: false), maker) }
    return (.person, nil)
  }

  private func itself(_ party: MissionParty, at pane: UUID) -> (MissionCaller, PaneMaker?) {
    (.agent(party, isItself: true), PaneMaker(surfaceID: pane, agentID: party.agentID))
  }

  private func party(of maker: PaneMaker) throws -> MissionParty? {
    try place(maker.surfaceID)?.party ?? maker.agentID.flatMap(memberWithID) ?? MissionParty(agentID: maker.agentID)
  }

  private func target(_ subject: Subject, _ context: CLICommandContext) throws -> MissionTarget? {
    switch subject {
    case .pane(let pane): try target(pane)
    case .caller: try (resolveCaller(context)?.surfaceID).map(target)
    case .asker(let question): try questionAsker(question).map { .init(party: $0) }
    case .task(let id): try missionTask(id)
    }
  }

  private func target(_ pane: UUID) throws -> MissionTarget {
    let maker = try maker(pane).flatMap(party(of:))
    if let place = try place(pane) { return .init(party: place.party, maker: maker) }
    guard hasAgent(pane) else { return .init(party: nil, maker: maker) }
    // An agent in a pane that a member made, for example a role of its workflow.
    let mission = maker?.membership.map { MissionMembership(missionID: $0.missionID) }
    return .init(party: .init(agentID: agentID(pane), membership: mission), maker: maker)
  }

  // MARK: - What

  /// What a command acts on. Prowl reads its records only after it knows that the caller is not the person.
  private enum Subject {
    case pane(UUID)
    case caller
    case asker(questionID: String)
    case task(String)
  }

  /// The switch has no default: a new command must state what it does to a Mission.
  private func checks(for command: Command) -> [(MissionSpeakerAction, Subject?)] {
    switch command {
    case .send(let input):
      return on(input.selector, .type)
    case .key(let input):
      return on(input.selector, .type)
    case .agentsInput(let input):
      return on(.pane(input.pane), .type)
    case .agentsDispatch(let input):
      return on(.pane(input.pane), .dispatch)
    case .message(let input):
      return checks(for: input)
    case .create(let input):
      return input.launch == nil ? [] : [(.startAgent, nil)]
    case .agentsResume:
      return [(.startAgent, nil)]
    case .close(let input):
      return resolveClose(input.selector).map { (.close, .pane($0)) }
    case .tab(let input):
      return input.action == .close ? (resolve(input.selector)?.tab ?? []).map { (.close, .pane($0)) } : []
    case .pane(let input):
      return on(input.selector, .close)
    case .agentsDispatchComplete:
      return [(.task, nil)]
    case .task(let input):
      return checks(for: input)
    case .agentsDispatchAbandon(let input):
      return [(.cancelTask, .task(input.dispatchID))]
    case .mission(let input):
      return checks(for: input)
    case .open, .list, .agents, .agentsRead, .agentsSignal, .agentsHook, .agentsWait,
      .inbox, .eventsExport, .profiles, .profilesRuntimes, .profilesAdd, .profilesUpdate, .projectsSuggest,
      .projectsResolve, .projectsAdd, .foldersList, .worktreeCreate, .worktreeArchive, .worktreeList, .focus,
      .read, .workflow, .canvas:
      return []
    }
  }

  private func checks(for input: MissionInput) -> [(MissionSpeakerAction, Subject?)] {
    switch input {
    case .status, .log, .timeline, .card, .coordinatorCard: []
    // `MissionTeamCommands` checks which agent is the parent or the lead.
    case .start, .assign, .dismiss, .close, .reopen, .resume: [(.task, nil)]
    case .message(let input) where input.kind == .question: [(.ask, .caller)]
    case .report, .message: [(.report, .caller)]
    // `MissionCommandHandler` checks that the caller asked the person.
    case .reply(let input) where input.fromPerson == true: [(.task, nil)]
    case .reply(let input): [(.reply, .asker(questionID: input.id))]
    }
  }

  private func checks(for input: MessageInput) -> [(MissionSpeakerAction, Subject?)] {
    switch input.question {
    case nil: on(.pane(input.pane), .message)
    case .ask(let pane, _): on(.pane(pane), .message)
    case .reply, .withdraw, .forward: []
    }
  }

  private func checks(for input: TaskInput) -> [(MissionSpeakerAction, Subject?)] {
    switch input.action {
    case .read: []
    case .done, .fail, .accept, .return, .cancel, .gate: [(.task, nil)]
    case .move: [(.task, nil)] + on(input.destination.map { .pane($0) }, .moveTask)
    }
  }

  /// The command itself reports a target that does not exist.
  private func on(_ selector: TargetSelector?, _ action: MissionSpeakerAction) -> [(MissionSpeakerAction, Subject?)] {
    selector.flatMap(resolve).map { [(action, .pane($0.pane))] } ?? []
  }
}

extension CoordinationStore {
  func missionPlace(at pane: UUID) throws -> MissionPanePlace? {
    switch try missionPane(at: pane) {
    case .member(let member):
      // The pane of an earlier launch keeps the limits of the member, and only its current pane acts for it.
      return .init(party: try party(of: member), isItself: member.pane == pane)
    case .other(let missionID, _):
      return .init(
        party: .init(agentID: inboxOwner(at: pane), membership: .init(missionID: missionID)), isItself: false)
    case .coordinator, .none:
      return nil
    }
  }

  func missionParty(agentID: String) throws -> MissionParty? {
    try missionMember(agentID: agentID).map(party(of:))
  }

  func missionTask(id: String) throws -> MissionTarget? {
    guard let binding = try dispatch(id: id)?.binding else { return nil }
    let giver = binding.task?.giverAgentID
    let parties = try [binding.agentID, giver].compactMap { try $0.flatMap(missionParty) }
    return parties.first.map { .init(party: $0, giverAgentID: giver) }
  }

  func missionQuestionAsker(id: String) throws -> MissionParty? {
    do {
      let asker = try question(id: id).asker
      return try missionParty(agentID: asker) ?? .init(agentID: asker)
    } catch QuestionFailure.notFound {
      return nil
    }
  }

  private func party(of member: MissionMember) throws -> MissionParty {
    let parentAgentID: String? = if case .agent(let id) = try missionParent(of: member.missionID) { id } else { nil }
    return .init(
      agentID: member.agentID,
      membership: .init(missionID: member.missionID, isLead: member.isLead, parentAgentID: parentAgentID))
  }
}
