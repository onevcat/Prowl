import ComposableArchitecture
import Foundation

/// The exact set that the person saw, including children in other worktrees, in close order.
nonisolated struct MissionProtection: Equatable, Sendable {
  var worktreeIDs: [Worktree.ID] = []
  var missions: [MissionRecord] = []
  var panes: [String: [UUID]] = [:]
  var error: String?
}

/// Both directions run on the main actor. Never suspend between a lookup and registration
/// (or between the lookup and setting the archive/delete bit in the reducer).
enum MissionWorktreeGuard: DependencyKey, Sendable {
  case empty
  case checking(CoordinationStore, closePane: @MainActor @Sendable (UUID) -> Void)
  case unavailable(MissionCheckFailure)

  init(
    dispatch: AgentDispatchStore, missionsEnabled: Bool,
    closePane: @escaping @MainActor @Sendable (UUID) -> Void
  ) {
    if let store = dispatch.coordination {
      self = .checking(store, closePane: closePane)
    } else {
      self = .unavailable(dispatch.isStoreOccupied ? .occupied : .openFailed(missionsEnabled: missionsEnabled))
    }
  }

  nonisolated static let liveValue = Self.unavailable(.readFailed)
  nonisolated static let testValue = Self.empty

  func protection(for ids: [Worktree.ID]) throws -> MissionProtection? {
    if case .unavailable(let failure) = self { throw failure }
    guard case .checking(let store, _) = self else { return nil }
    var seen: Set<String> = []
    var result = MissionProtection(worktreeIDs: ids)
    func include(_ mission: MissionRecord) throws {
      guard seen.insert(mission.id).inserted else { return }
      for child in try store.childMissions(of: mission.id) { try include(child) }
      result.missions.append(mission)
      result.panes[mission.id] = try store.missionPanes(of: mission.id)
    }
    for id in ids {
      for mission in try store.missions(using: id) { try include(mission) }
    }
    return result.missions.isEmpty ? nil : result
  }

  func archiveFailure(for id: Worktree.ID) -> WorktreeArchiveFailure? {
    do {
      return try protection(for: [id]).map { .missionInUse($0.missions.map(\.id)) }
    } catch {
      return .missionCheckFailed(error as? MissionCheckFailure ?? .readFailed)
    }
  }

  /// A prompt cannot authorize the close of a team that started after it appeared.
  func close(_ confirmed: MissionProtection) throws -> MissionProtection? {
    guard case .checking(let store, let closePane) = self, confirmed.error == nil else { return nil }
    let current = try protection(for: confirmed.worktreeIDs)
    guard current == confirmed else { return current }
    for mission in confirmed.missions {
      try store.closeMission(id: mission.id, actor: "person")
      for pane in confirmed.panes[mission.id, default: []] { closePane(pane) }
    }
    return nil
  }
}

extension RepositoriesFeature.State {
  func missionWorktreeRefusal(_ saved: MissionWorktree) -> MissionRefusal? {
    // The filesystem can change the trailing slash of a location ID when the folder disappears.
    let matches: (String) -> Bool = { PathPolicy.trimmingTrailingSlashes($0) == saved.id }
    if deletingWorktreeIDs.contains(where: matches) { return .worktreeBusy("deleting") }
    if archivingWorktreeIDs.contains(where: matches) { return .worktreeBusy("archiving") }
    if archivedWorktrees.contains(where: { matches($0.id) }) { return .worktreeBusy("archived") }
    guard let id = terminalStateIDs.first(where: matches), let worktree = terminalWorktree(for: id),
      let current = try? CoordinationStore.currentWorktree(worktree), saved.isSame(as: current) == true
    else { return .worktreeMissing }
    if removingRepositoryIDs.contains(worktree.repositoryLocation.id) { return .worktreeBusy("repository_removing") }
    return nil
  }
}

extension RepositoriesFeature {
  /// Automatic cleanup drops the request. A manual batch still settles each row, even if
  /// the user dismisses the dialog without closing a single Mission.
  func blocksCleanup(_ id: Worktree.ID, automatic: Bool, state: inout State) -> Bool {
    // Only a person in the app may proceed without a store. CLI requests use archiveFailure instead.
    if !automatic, case .unavailable(.openFailed(missionsEnabled: false)) = missionGuard { return false }
    let problem: MissionProtection
    do {
      guard let blocked = try missionGuard.protection(for: [id]) else { return false }
      guard !automatic else { return true }
      if let existing = state.missionProtection, !existing.worktreeIDs.contains(id) {
        problem = try missionGuard.protection(for: existing.worktreeIDs + [id]) ?? blocked
      } else {
        problem = blocked
      }
    } catch {
      guard !automatic else { return true }
      let message: String =
        switch error as? MissionCheckFailure {
        case .occupied:
          String(
            localized: "Another Prowl instance owns the coordination data. Use that instance to clean up this worktree."
          )
        case .openFailed:
          String(
            localized: "Could not open coordination data. Repair the storage and restart Prowl before trying again.")
        case .readFailed, nil:
          String(localized: "Could not check which Missions use this worktree. Try again.")
        }
      problem = MissionProtection(error: message)
    }
    state.missionProtection = problem
    state.recordMergedWorktreeCleanupOutcome(
      .failed(problem.error ?? String(localized: "In use by a Mission")), for: id)
    return true
  }
}
