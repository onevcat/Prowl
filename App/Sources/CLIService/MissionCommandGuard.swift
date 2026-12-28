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
    return refusal(context) { try checks.map { ($0, try $1.map(target)) } }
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
      let refusal = try checks().lazy.compactMap { MissionSpeakerPolicy.refusal($0, from: caller, to: $1) }.first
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

  // MARK: - Who

  private func identify(_ context: CLICommandContext) throws -> (caller: MissionCaller, maker: PaneMaker?) {
    if context.origin == .remoteMirror { return (.person, nil) }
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

  private func target(_ pane: UUID) throws -> MissionTarget {
    let maker = try maker(pane).flatMap(party(of:))
    if let place = try place(pane) { return .init(party: place.party, maker: maker) }
    guard hasAgent(pane) else { return .init(party: nil, maker: maker) }
    // An agent in a pane that a member made, for example a role of its workflow.
    let mission = maker?.membership.map { MissionMembership(missionID: $0.missionID) }
    return .init(party: .init(agentID: agentID(pane), membership: mission), maker: maker)
  }

  // MARK: - What

  /// The switch has no default: a new command must state what it does to a Mission.
  private func checks(for command: Command) -> [(MissionSpeakerAction, UUID?)] {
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
      return resolveClose(input.selector).map { (.close, $0) }
    case .tab(let input):
      return input.action == .close ? (resolve(input.selector)?.tab ?? []).map { (.close, $0) } : []
    case .pane(let input):
      return on(input.selector, .close)
    case .agentsDispatchComplete:
      return [(.task, nil)]
    case .task(let input):
      return checks(for: input)
    case .mission(let input):
      return checks(for: input)
    case .open, .list, .agents, .agentsRead, .agentsSignal, .agentsHook, .agentsDispatchAbandon, .agentsWait,
      .inbox, .eventsExport, .profiles, .profilesRuntimes, .profilesAdd, .profilesUpdate, .projectsSuggest,
      .projectsResolve, .projectsAdd, .foldersList, .worktreeCreate, .worktreeArchive, .worktreeList, .focus,
      .read, .workflow, .canvas:
      return []
    }
  }

  private func checks(for input: MessageInput) -> [(MissionSpeakerAction, UUID?)] {
    switch input.question {
    case nil: on(.pane(input.pane), .message)
    case .ask(let pane, _): on(.pane(pane), .message)
    case .reply, .withdraw, .forward: []
    }
  }

  /// The command checks which agent is the parent or the lead.
  private func checks(for input: MissionInput) -> [(MissionSpeakerAction, UUID?)] {
    switch input {
    case .start, .assign, .dismiss, .report: [(.task, nil)]
    case .status, .log, .card: []
    }
  }

  private func checks(for input: TaskInput) -> [(MissionSpeakerAction, UUID?)] {
    switch input.action {
    case .read: []
    case .done, .fail, .accept, .return, .cancel: [(.task, nil)]
    case .move: [(.task, nil)] + on(input.destination.map { .pane($0) }, .moveTask)
    }
  }

  /// The command itself reports a target that does not exist.
  private func on(_ selector: TargetSelector?, _ action: MissionSpeakerAction) -> [(MissionSpeakerAction, UUID?)] {
    selector.flatMap(resolve).map { [(action, $0.pane)] } ?? []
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

  private func party(of member: MissionMember) throws -> MissionParty {
    let parentAgentID: String? = if case .agent(let id) = try missionParent(of: member.missionID) { id } else { nil }
    return .init(
      agentID: member.agentID,
      membership: .init(missionID: member.missionID, isLead: member.isLead, parentAgentID: parentAgentID))
  }
}
