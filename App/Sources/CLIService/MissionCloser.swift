import Foundation
import ProwlCLIShared

/// What a pane of a Mission is for.
nonisolated enum MissionPaneKind: Equatable, Sendable {
  case member
  case workflowRole(String)
  /// A pane that a member made and that is not a place of the Mission.
  case shell
}

/// Closes a Mission in the store, then its workflow runs, then its panes (docs-ai 103.035).
///
/// No step suspends, so nothing can start between the check and the close.
@MainActor
struct MissionCloser {
  struct Pane {
    let id: UUID
    /// False for a closed pane that Undo Close can bring back.
    var isOpen = true
    var title = ""
    var maker: PaneMaker?
    /// Why the close confirmation protects the pane. Empty for a pane that can close.
    var reasons: [WorktreeProtectedPane.Reason] = []
  }

  let tasks: AgentDispatchStore
  /// All panes of the app.
  var panes: () -> [Pane] = { [] }
  var runs: () -> [WorkflowRunSession] = { [] }
  var cancelRun: (UUID) -> Void = { _ in }
  var closePane: (UUID) -> Void = { _ in }

  struct ScopedPane {
    let pane: Pane
    /// The member in the pane, or the one that made it or started its run.
    let member: String?
    var kind = MissionPaneKind.member
  }

  /// The panes and the workflow runs that end with a Mission.
  struct Scope {
    var panes: [ScopedPane] = []
    var runs: [UUID] = []

    var openPanes: [ScopedPane] { panes.filter(\.pane.isOpen) }
  }

  private func store() throws -> CoordinationStore {
    guard let store = tasks.coordination else { throw CoordinationStore.Failure.database }
    return store
  }

  // MARK: - What a close ends

  /// The panes of the Mission, then the shell panes that its members made.
  func scope(of mission: MissionRecord) throws -> Scope {
    let store = try store()
    let members = try store.missionMembers(of: mission.id)
    func name(_ agentID: String?) -> String? { members.first { $0.agentID != nil && $0.agentID == agentID }?.name }
    let own = try store.missionPanes(of: mission.id)
    let all = panes()
    var scope = Scope()
    for id in own {
      guard let pane = all.first(where: { $0.id == id }) else { continue }
      switch try store.missionPane(at: id) {
      case .member(let member): scope.panes.append(.init(pane: pane, member: member.name))
      case .other(_, let detail):
        let place = MissionWorkflowPane(detail: detail)
        scope.panes.append(
          .init(pane: pane, member: name(place?.startedBy), kind: place.map { .workflowRole($0.role) } ?? .member))
      case .coordinator, .none: scope.panes.append(.init(pane: pane, member: nil))
      }
    }
    func isMember(_ maker: PaneMaker?) -> Bool {
      maker.map { name($0.agentID) != nil || own.contains($0.surfaceID) } == true
    }
    for pane in all where !own.contains(pane.id) && isMember(pane.maker) {
      scope.panes.append(.init(pane: pane, member: name(pane.maker?.agentID), kind: .shell))
    }
    let closing = Set(scope.panes.map(\.pane.id))
    scope.runs = runs().filter { session in
      !session.run.status.isTerminal
        && (isMember(session.maker) || !session.boundSurfaceIDs.isDisjoint(with: closing)
          || session.run.context.sourcePaneID.map(closing.contains) == true)
    }.map(\.run.id)
    return scope
  }

  func openWork(of mission: MissionRecord, in scope: Scope) throws -> [MissionOpenWorkItem] {
    try store().openWorkBeforeClose(of: mission.id)
      + scope.runs.map { .init(kind: .workflow, id: $0.uuidString) }
      + scope.panes.filter { !$0.pane.reasons.isEmpty }.map {
        .init(kind: .pane, member: $0.member, id: $0.pane.id.uuidString, reasons: $0.pane.reasons)
      }
  }

  // MARK: - Close

  /// `prowl mission close`. It changes nothing while the Mission has open work.
  func close(
    _ id: String, by closer: MissionParent, clock: any Clock<Duration> = ContinuousClock()
  ) async throws -> MissionClosePayload {
    let store = try store()
    func openWork() throws -> [MissionOpenWorkItem] {
      guard let mission = try store.mission(id: id) else { throw MissionRefusal.notFound }
      guard closer == .person || closer == mission.parent else {
        if case .agent(let agentID) = closer, let change = try store.parentChange(of: id, for: agentID) { throw change }
        throw CommandFailure(
          CLIErrorCode.missionNotPermitted, "Only the agent that started this Mission, or the person, closes it.")
      }
      guard mission.state != .closed else { return [] }
      // Also a lead that starts again, for example at a reopen.
      let isStarting = try store.missionMembers(of: id).contains { $0.isLead && $0.state == .starting }
      guard mission.state != .starting, !isStarting else { throw MissionRefusal.wrongState(.starting) }
      return try self.openWork(of: mission, in: scope(of: mission))
    }
    // The lead often works for some seconds after its report, and the person often typed the decision in its pane.
    try await MissionOpenWork.wait(clock: clock) {
      let work = try openWork()
      return !work.isEmpty && work.allSatisfy { $0.kind == .pane && Self.endsSoon($0.reasons ?? []) }
    }
    let work = try openWork()
    guard work.isEmpty else {
      throw CommandFailure(.missionOpenWork(work, advice: Self.advice(for: work, to: closer)))
    }
    guard let mission = try store.mission(id: id), mission.state != .closed else {
      return MissionClosePayload(mission: id, panes: [], replayed: true)
    }
    let closed = try end([mission], by: closer, actor: CoordinationStore.actor)
    return MissionClosePayload(mission: id, panes: closed.map(\.uuidString), replayed: false)
  }

  /// Both automatic paths recheck live state after the last await. Neither waits or cancels work.
  func closeIfIdle(
    _ id: String, activity: UUID, reason: MissionCloseReason, stillDue: () throws -> Bool
  ) throws {
    try closeIfIdle(id, activity: activity, cause: .idle(reason), stillDue: stillDue)
  }

  func closeAfterMerge(_ link: MissionReportLink, activity: UUID) throws {
    try closeIfIdle(link.report.mission, activity: activity, cause: .merged(link), stillDue: { true })
  }

  private func closeIfIdle(
    _ id: String, activity: UUID, cause: MissionAutomaticClose, stillDue: () throws -> Bool
  ) throws {
    let store = try store()
    guard let mission = try store.mission(id: id), mission.state != .closed,
      try store.missionActivityVersion(of: id) == activity
    else { throw MissionMergeReason.busy }
    guard !store.pauses.holds(id) else { throw MissionMergeReason.paused }
    guard store.worktreeRefusal(mission.worktree) == nil else { throw MissionMergeReason.checkout }
    let scope = try scope(of: mission)
    guard scope.runs.isEmpty else { throw MissionMergeReason.work }
    guard scope.panes.allSatisfy({ $0.pane.reasons.isEmpty }) else { throw MissionMergeReason.protectedPane }
    let members = try store.missionMembers(of: id)
    let live = Set(scope.openPanes.map(\.pane.id))
    for member in members where member.state == .live {
      let current = store.activity(of: member)
      guard let pane = member.pane, live.contains(pane), let agent = member.agentID,
        tasks.liveAgentID(pane) == agent, current.launch == nil, !current.isWorking, !current.isBlocked,
        !current.hasBackgroundWork, current.heldMessages == 0
      else { throw MissionMergeReason.busy }
    }
    guard try store.openWork(of: id).isEmpty else { throw MissionMergeReason.work }
    guard try stillDue() else { throw MissionMergeReason.busy }
    let merges = try tasks.closeIdleMission(id, activity: activity, cause: cause)
    closePanes(scope.panes, thenCheck: merges)
  }

  /// The person closes the Missions with their open work, in the app. The children are before their parents.
  func forceClose(_ missions: [MissionRecord], manualTargets: [Worktree.ID] = []) throws {
    _ = try end(missions, by: .person, actor: TaskParty.person.stored, manualTargets: manualTargets)
  }

  /// After the store, no launch that is in progress can open a pane in the Missions.
  private func end(
    _ missions: [MissionRecord], by closer: MissionParent, actor: String, manualTargets: [Worktree.ID] = []
  ) throws -> [UUID] {
    let scopes = try missions.map(scope)
    let merges = try tasks.closeMissions(missions.map(\.id), by: closer, actor: actor)
    scopes.flatMap(\.runs).forEach(cancelRun)
    // A manual archive or delete owns its targets, even if its script fails immediately.
    let manual = Set(manualTargets.map { PathPolicy.trimmingTrailingSlashes($0) })
    closePanes(scopes.flatMap(\.panes), thenCheck: merges.filter { !manual.contains($0.evidence.tree.id) })
    return scopes.flatMap(\.openPanes).map(\.pane.id)
  }

  private func closePanes(_ closing: [ScopedPane], thenCheck merges: [ReleasedMerge]) {
    for entry in closing { closePane(entry.pane.id) }
    guard !merges.isEmpty else { return }
    // A close removes the surface and its undo record synchronously, even if the process exits later.
    let ids = Set(closing.map(\.pane.id))
    guard ids.isEmpty || !panes().contains(where: { ids.contains($0.id) }) else {
      ProwlLogger("Mission").warning("Skipped merge cleanup because a Mission pane survived its close.")
      return
    }
    for merge in merges { tasks.coordination?.reconsiderMerge(merge) }
  }

  private static func endsSoon(_ reasons: [WorktreeProtectedPane.Reason]) -> Bool {
    !reasons.isEmpty && Set(reasons).isSubset(of: [.agentActive, .recentInput])
  }

  private static func advice(for work: [MissionOpenWorkItem], to closer: MissionParent) -> String {
    let advice = closer == .person ? personAdvice : agentAdvice
    guard work.contains(where: { $0.reasons?.contains(.recentInput) == true }) else { return advice }
    // The end of a task often comes some seconds after a person or an agent typed in the pane.
    let seconds = Int(TerminalCloseConfirmationPolicy.recentEditingThreshold)
    return advice + " recent_input ends \(seconds) seconds after the last input to the pane. Text that an input method "
      + "still composes there must be confirmed or cancelled first. Wait, then try again."
  }

  private static let personAdvice =
    "Settle it first, or close the Mission with this work in Prowl: Close Missions… in the context menu of the "
    + "worktree."

  private static let agentAdvice =
    "Settle it first. Decide the brief (prowl task accept, return or cancel) and answer the questions to you "
    + "(prowl mission reply). The lead settles the other work: ask it with prowl mission assign lead. Only the person "
    + "can close a Mission with open work, in Prowl: Close Missions… in the context menu of its worktree."
}
