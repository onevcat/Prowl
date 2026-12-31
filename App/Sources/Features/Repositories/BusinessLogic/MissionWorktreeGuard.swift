import ComposableArchitecture
import Foundation
import ProwlCLIShared

/// What the person saw before a forced close: the Missions in close order, also the children in other worktrees, and
/// the work that ends with them.
nonisolated struct MissionProtection: Equatable, Sendable {
  /// An open pane that closes with the Mission, also when nothing protects it.
  struct Pane: Equatable, Sendable {
    let id: UUID
    var kind = MissionPaneKind.member
    var member: String?
    var title = ""
  }

  var worktreeIDs: [Worktree.ID] = []
  var missions: [MissionRecord] = []
  /// By the ID of the Mission.
  var panes: [String: [Pane]] = [:]
  var openWork: [String: [MissionOpenWorkItem]] = [:]
  /// The person asked for the close itself. False when the Missions stop an archive or a delete.
  var isRequested = false
  /// The list shows again, because something is new after the person read it.
  var isUpdated = false
  var error: String?

  /// What the person agreed to end with one item. Recent input alone is no work that runs.
  private static func facts(of item: MissionOpenWorkItem) -> [String] {
    let name = "\(item.kind.rawValue) \(item.id ?? "") \(item.assignment ?? 0) \(item.submission ?? 0)"
    return [name] + (item.reasons ?? []).filter { $0 != .recentInput }.map { "\(name) \($0.rawValue)" }
  }

  /// Work that ended does not need a new confirmation.
  func isCovered(by confirmed: MissionProtection) -> Bool {
    func isSubset<Value: Hashable>(_ values: (MissionProtection) -> [Value]) -> Bool {
      Set(values(self)).isSubset(of: values(confirmed))
    }
    return isSubset { $0.missions.map(\.id) } && isSubset { $0.panes.values.joined().map(\.id) }
      && isSubset { $0.openWork.values.joined().flatMap(Self.facts) }
  }
}

/// Both directions run on the main actor. Never suspend between a lookup and registration
/// (or between the lookup and setting the archive/delete bit in the reducer).
enum MissionWorktreeGuard: DependencyKey, Sendable {
  case empty
  case checking(MissionCloser)
  case unavailable(MissionCheckFailure)

  init(closer: MissionCloser, missionsEnabled: Bool) {
    if closer.tasks.coordination != nil {
      self = .checking(closer)
    } else {
      self = .unavailable(closer.tasks.isStoreOccupied ? .occupied : .openFailed(missionsEnabled: missionsEnabled))
    }
  }

  nonisolated static let liveValue = Self.unavailable(.readFailed)
  nonisolated static let testValue = Self.empty

  /// The Missions that a close of these worktrees ends.
  func missions(using ids: [Worktree.ID]) throws -> [MissionRecord] {
    if case .unavailable(let failure) = self { throw failure }
    guard case .checking(let closer) = self else { return [] }
    guard let store = closer.tasks.coordination else { throw CoordinationStore.Failure.database }
    return try store.missionTrees(of: ids.flatMap(store.missions(using:)))
  }

  func protection(for ids: [Worktree.ID]) throws -> MissionProtection? {
    let missions = try missions(using: ids)
    guard case .checking(let closer) = self, !missions.isEmpty else { return nil }
    var result = MissionProtection(worktreeIDs: ids, missions: missions)
    for mission in missions {
      let scope = try closer.scope(of: mission)
      result.panes[mission.id] = scope.openPanes.map {
        .init(id: $0.pane.id, kind: $0.kind, member: $0.member, title: $0.pane.title)
      }
      // The list has the child Missions themselves.
      result.openWork[mission.id] = try closer.openWork(of: mission, in: scope).filter { $0.kind != .child }
    }
    return result
  }

  func archiveFailure(for id: Worktree.ID) -> WorktreeArchiveFailure? {
    do {
      let missions = try missions(using: [id]).map(\.id)
      return missions.isEmpty ? nil : .missionInUse(missions)
    } catch {
      return .missionCheckFailed(error as? MissionCheckFailure ?? .readFailed)
    }
  }

  /// A prompt cannot authorize the close of work that started after it appeared.
  func close(_ confirmed: MissionProtection) throws -> MissionProtection? {
    guard case .checking(let closer) = self, confirmed.error == nil,
      var current = try protection(for: confirmed.worktreeIDs)
    else { return nil }
    guard current.isCovered(by: confirmed) else {
      current.isUpdated = true
      current.isRequested = confirmed.isRequested
      return current
    }
    try closer.forceClose(current.missions, manualTargets: confirmed.isRequested ? [] : confirmed.worktreeIDs)
    return nil
  }
}

extension RepositoriesFeature.State {
  /// What `missionWorktreeRefusal` depends on.
  struct MissionWorktreeInputs: Equatable {
    let repositories: IdentifiedArrayOf<Repository>
    let archived: [ArchivedWorktree]
    let archiving: Set<Worktree.ID>
    let deleting: Set<Worktree.ID>
    let removing: Set<Repository.ID>
  }

  /// It is nil while Recently Closed is closed, so that other changes cost nothing then.
  var closedMissionInputs: MissionWorktreeInputs? {
    guard missions.closed.isOpen else { return nil }
    return .init(
      repositories: repositories, archived: archivedWorktrees, archiving: archivingWorktreeIDs,
      deleting: deletingWorktreeIDs, removing: removingRepositoryIDs)
  }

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
  static func missionCheckError(_ error: any Error) -> String {
    switch error as? MissionCheckFailure {
    case .occupied:
      String(
        localized: "Another Prowl instance owns the coordination data. Use that instance to clean up this worktree.")
    case .openFailed:
      String(localized: "Could not open coordination data. Repair the storage and restart Prowl before trying again.")
    case .readFailed, nil:
      String(localized: "Could not check which Missions use this worktree. Try again.")
    }
  }

  /// Only a blocked automatic merge is reconsidered. A manual batch still settles each row, even if
  /// the user dismisses the dialog without closing a single Mission.
  func blocksCleanup(_ id: Worktree.ID, automatic: Bool, afterMerge: Bool = true, state: inout State) -> Bool {
    // Only a person in the app may proceed without a store. CLI requests use archiveFailure instead.
    if !automatic, case .unavailable(.openFailed(missionsEnabled: false)) = missionGuard { return false }
    let problem: MissionProtection
    do {
      guard try !missionGuard.missions(using: [id]).isEmpty else { return false }
      if automatic {
        if afterMerge, case .checking(let closer) = missionGuard, let merge = state.blockedMerge(for: id) {
          try closer.tasks.coordination?.rememberBlockedMerge(merge)
        }
        return true
      }
      let others = (state.missionProtection?.worktreeIDs ?? []).filter { $0 != id }
      problem = try missionGuard.protection(for: others + [id]) ?? MissionProtection()
    } catch {
      guard !automatic else { return true }
      problem = MissionProtection(error: Self.missionCheckError(error))
    }
    state.missionProtection = problem
    state.recordMergedWorktreeCleanupOutcome(
      .failed(problem.error ?? String(localized: "In use by a Mission")), for: id)
    return true
  }
}
