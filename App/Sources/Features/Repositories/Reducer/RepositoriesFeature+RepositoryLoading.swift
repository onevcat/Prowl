import ComposableArchitecture
import Foundation
import IdentifiedCollections
import SwiftUI

extension RepositoriesFeature {
  func detectCodeHostsEffect(
    for repositories: IdentifiedArrayOf<Repository>,
    includeUnknown: Bool = false
  ) -> Effect<Action>? {
    let targets =
      repositories
      .filter { $0.capabilities.supportsCodeHost }
      .map { (id: $0.id, location: $0.location) }
    guard !targets.isEmpty else { return nil }
    let repositoryHost = repositoryHost
    return .run { send in
      var detected: [Repository.ID: CodeHost] = [:]
      await withTaskGroup(of: (Repository.ID, CodeHost).self) { group in
        for target in targets {
          group.addTask {
            let host = await repositoryHost.repositoryWebURL(for: target.location)?.host
            return (target.id, CodeHost.from(host: host))
          }
        }
        for await (id, host) in group {
          detected[id] = host
        }
      }
      // `codeHost(for:)` defaults to `.unknown`, so storing `.unknown`
      // explicitly is a no-op. Skip the round trip when nothing is known.
      let meaningful = includeUnknown ? detected : detected.filter { $0.value != .unknown }
      guard !meaningful.isEmpty else { return }
      await send(.codeHostsDetected(meaningful))
    }
  }

  /// The entries that load and show. While remote folders are off (`PROWL_REMOTE_FOLDERS`),
  /// a stored remote folder stays stored but does not load, show or connect (docs-ai 084
  /// D7); the prunes keep its pins and orders (`keepsHiddenRemoteID`). The folder of the
  /// coordinators loads by itself, also when a person added it.
  func shownEntries(_ entries: [PersistedRepositoryEntry]) -> [PersistedRepositoryEntry] {
    entries.filter {
      (remoteFoldersEnabled || !RepositoryLocation.hasRemoteForm($0.path))
        && !Repository.isCoordinatorFolder($0.path)
    }
  }

  /// Whether a prune keeps `id` although it is not loaded: the ID of a remote folder, or
  /// of its worktree, while remote folders are off.
  var keepsHiddenRemoteID: @Sendable (String) -> Bool {
    let hidesRemoteFolders = !remoteFoldersEnabled
    return { hidesRemoteFolders && RepositoryLocation.hasRemoteForm($0) }
  }

  func loadPersistedRepositoryEntries(
    fallbackRoots: [RepositoryLocation] = []
  ) async -> [PersistedRepositoryEntry] {
    let storedEntries = await repositoryPersistence.loadRepositoryEntries()
    let resolvedEntries: [PersistedRepositoryEntry]
    if !storedEntries.isEmpty {
      resolvedEntries = storedEntries
    } else {
      let loadedPaths = await repositoryPersistence.loadRoots()
      let pathSource =
        if !loadedPaths.isEmpty {
          loadedPaths
        } else {
          fallbackRoots.map(\.id)
        }
      resolvedEntries = RepositoryEntryNormalizer.normalize(
        pathSource.map { PersistedRepositoryEntry(path: $0, kind: .git) }
      )
    }
    let upgradedEntries = await upgradedRepositoryEntries(resolvedEntries)
    let normalizedEntries = RepositoryEntryNormalizer.normalize(upgradedEntries)
    guard normalizedEntries != resolvedEntries else {
      return normalizedEntries
    }
    // The checks above take time, and an add or a removal can change the saved list
    // meanwhile. Apply the upgrades to the list as it is now, so that no change is lost.
    let upgradeByPath = Dictionary(
      zip(resolvedEntries.map(\.path), upgradedEntries),
      uniquingKeysWith: { first, _ in first })
    let update = await repositoryPersistence.updateRepositoryEntries { currentEntries in
      let source = currentEntries.isEmpty && storedEntries.isEmpty ? resolvedEntries : currentEntries
      return RepositoryEntryNormalizer.normalize(source.map { upgradeByPath[$0.path] ?? $0 })
    }
    return update.entries
  }

  /// The entries with the kind and the root that the disk shows now, normalized. It does not
  /// save them.
  func upgradedRepositoryEntriesIfNeeded(
    _ entries: [PersistedRepositoryEntry]
  ) async -> [PersistedRepositoryEntry] {
    RepositoryEntryNormalizer.normalize(await upgradedRepositoryEntries(entries))
  }

  /// Each entry with the kind and the root that the disk shows now, in the same order.
  private func upgradedRepositoryEntries(
    _ entries: [PersistedRepositoryEntry]
  ) async -> [PersistedRepositoryEntry] {
    await withTaskGroup(of: (Int, PersistedRepositoryEntry).self) { group in
      for (index, entry) in entries.enumerated() {
        let gitClient = self.gitClient
        group.addTask {
          // A remote entry is not a local path; its host checks it when it loads (docs-ai 084 B3).
          if RepositoryLocation.hasRemoteForm(entry.path) { return (index, entry) }
          let normalizedPath = URL(fileURLWithPath: entry.path)
            .standardizedFileURL
            .path(percentEncoded: false)
          if ProjectWorkspace.load(from: URL(fileURLWithPath: normalizedPath)) != nil {
            return (index, PersistedRepositoryEntry(path: normalizedPath, kind: .plain))
          }
          do {
            let repoRoot = try await gitClient.repoRoot(URL(fileURLWithPath: normalizedPath))
            let normalizedRepoRoot = repoRoot.standardizedFileURL.path(percentEncoded: false)
            if Self.pathsReferToSameFileSystemLocation(normalizedPath, normalizedRepoRoot) {
              return (index, PersistedRepositoryEntry(path: normalizedRepoRoot, kind: .git))
            }
            return (index, PersistedRepositoryEntry(path: normalizedPath, kind: .plain))
          } catch {
            if entry.kind == .git,
              Self.isNotGitRepositoryError(error),
              FileManager.default.fileExists(atPath: normalizedPath)
            {
              return (index, PersistedRepositoryEntry(path: normalizedPath, kind: .plain))
            }
          }
          return (index, PersistedRepositoryEntry(path: normalizedPath, kind: entry.kind))
        }
      }

      var results = [PersistedRepositoryEntry?](repeating: nil, count: entries.count)
      for await (index, entry) in group {
        results[index] = entry
      }
      return results.compactMap { $0 }
    }
  }

  nonisolated static func isNotGitRepositoryError(_ error: any Error) -> Bool {
    if case GitClientError.notRepository = error { return true }
    return false
  }

  nonisolated static func pathsReferToSameFileSystemLocation(_ lhs: String, _ rhs: String) -> Bool {
    let lhsURL = URL(fileURLWithPath: lhs).resolvingSymlinksInPath().standardizedFileURL
    let rhsURL = URL(fileURLWithPath: rhs).resolvingSymlinksInPath().standardizedFileURL
    return lhsURL == rhsURL
  }

  nonisolated static func openRepositoryFailureMessage(path: String, error: any Error) -> String {
    let detail: String
    if case GitClientError.commandFailed(_, let message) = error,
      !message.isEmpty
    {
      detail = message
    } else {
      detail = error.localizedDescription
    }
    return "\(path): \(detail)"
  }

  /// `knownRemoteRepositories` are loaded remote repositories that the load keeps as they
  /// are instead of asking their hosts (docs-ai 084 B3f). Every caller passes
  /// `State.retainedRemoteRepositories`, so no load can evict them or roll them back.
  func loadRepositories(
    fallbackRoots: [RepositoryLocation] = [],
    animated: Bool = false,
    knownRemoteRepositories: [Repository],
    creationGeneration: Int
  ) -> Effect<Action> {
    let repositoryHost = repositoryHost
    return .run { [animated, fallbackRoots] send in
      let entries = await shownEntries(await loadPersistedRepositoryEntries(fallbackRoots: fallbackRoots))
      let roots = entries.map(\.location)
      // A remote prune would add a connection per entry to every reload; the refresh lists
      // a worktree whose folder is gone, so remote entries skip it (docs-ai 084 B3e).
      for entry in entries where entry.kind == .git && entry.location.localURL != nil {
        _ = try? await repositoryHost.pruneWorktrees(in: entry.location)
      }
      let (repositories, failures) = await loadRepositoriesData(
        entries, knownRemoteRepositories: knownRemoteRepositories)
      await send(
        .repositoriesLoaded(
          repositories,
          failures: failures,
          roots: roots,
          animated: animated,
          reusedRemoteRepositoryIDs: Self.reusedIDs(knownRemoteRepositories, in: repositories),
          creationGeneration: creationGeneration
        )
      )
    }
    .cancellable(id: CancelID.load, cancelInFlight: true)
  }

  private struct WorktreesFetchResult: Sendable {
    let entry: PersistedRepositoryEntry
    let repository: Repository?
    let errorMessage: String?
    var isGitUnavailable: Bool = false
    var isHostUnreachable: Bool = false
    var authority: RemoteAuthorityCheck = .unknown
  }

  /// How long a load waits for a remote host before it reports the host unreachable, so a
  /// host that does not answer never holds back the other repositories. The refresh
  /// cadence (B3f) tries it again.
  static let remoteLoadDeadline: Duration = .seconds(10)

  func loadRepositoriesData(
    _ entries: [PersistedRepositoryEntry], knownRemoteRepositories: [Repository] = []
  ) async -> ([Repository], [LoadFailure]) {
    let clock = clock
    let known = Dictionary(knownRemoteRepositories.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let fetchResults = await withTaskGroup(of: WorktreesFetchResult.self) { group in
      for entry in entries {
        let repositoryHost = self.repositoryHost
        group.addTask {
          // A remote folder loads through its host, within a deadline (docs-ai 084 B3e).
          guard case .remote = entry.location else {
            return await Self.loadRepository(entry, host: repositoryHost)
          }
          if let repository = known[entry.location.standardized.id] {
            return WorktreesFetchResult(entry: entry, repository: repository, errorMessage: nil)
          }
          return await Self.withDeadline(Self.remoteLoadDeadline, clock: clock) {
            await Self.loadRepository(entry, host: repositoryHost)
          } onTimeout: {
            WorktreesFetchResult(
              entry: entry, repository: nil,
              errorMessage: RemoteRepositoryHostError.timedOut.localizedDescription, isHostUnreachable: true)
          }
        }
      }

      var resultsByRootID: [Repository.ID: WorktreesFetchResult] = [:]
      for await result in group {
        resultsByRootID[result.entry.location.standardized.id] = result
      }
      return resultsByRootID
    }

    var loaded: [Repository] = []
    var failures: [LoadFailure] = []
    for entry in entries {
      let rootID = entry.location.standardized.id
      guard let result = fetchResults[rootID] else { continue }
      if let repository = result.repository {
        loaded.append(repository)
      } else {
        failures.append(
          LoadFailure(
            rootID: rootID,
            message: result.errorMessage ?? String(localized: "Unknown error"),
            isGitUnavailable: result.isGitUnavailable,
            isHostUnreachable: result.isHostUnreachable,
            authority: result.authority
          )
        )
      }
    }
    // It has no root, so each list that follows the roots leaves it out.
    if let folder = coordinatorFolder.repository { loaded.append(folder) }
    return (loaded, failures)
  }

  /// Loads one entry through `host`, which runs a local location on this Mac and a remote
  /// one on its host. A plain folder loads without a check, as before; a remote one only
  /// needs its host to be known. Workspaces are local only (A4a).
  private nonisolated static func loadRepository(
    _ entry: PersistedRepositoryEntry, host: RepositoryHost
  ) async -> WorktreesFetchResult {
    let location: RepositoryLocation =
      switch entry.location {
      case .local: .local(URL(fileURLWithPath: entry.path).standardizedFileURL)
      case .remote: entry.location
      }
    do {
      switch entry.kind {
      case .git:
        let worktrees = try await host.worktrees(in: location)
        return WorktreesFetchResult(
          entry: entry,
          repository: Repository(
            location: location, name: Repository.name(for: location), kind: .git,
            worktrees: IdentifiedArray(worktrees, uniquingIDsWith: { current, _ in current })),
          errorMessage: nil
        )
      case .plain:
        if location.localURL == nil { try await host.requireRemoteHost(for: location) }
        let workspace = location.localURL.flatMap(ProjectWorkspace.load(from:))
        return WorktreesFetchResult(
          entry: entry,
          repository: Repository(
            location: location, name: workspace?.title ?? Repository.name(for: location), kind: .plain,
            worktrees: IdentifiedArray(), workspace: workspace),
          errorMessage: nil
        )
      }
    } catch {
      return WorktreesFetchResult(
        entry: entry, repository: nil, errorMessage: error.localizedDescription,
        isGitUnavailable: {
          if case GitClientError.unavailable = error { return true }
          return false
        }(),
        isHostUnreachable: isRemoteHostUnreachable(error),
        authority: RemoteAuthorityCheck(error))
    }
  }

  /// `operation`'s result, or `onTimeout`'s when `deadline` passes first. On a timeout this
  /// returns at once and only cancels the operation: a remote wait that does not respond to
  /// cancellation (such as a shared read of the login `PATH`) must not hold the load past
  /// its deadline. A cancelled caller gets `onTimeout`'s result too.
  private nonisolated static func withDeadline(
    _ deadline: Duration, clock: any Clock<Duration>,
    operation: @escaping @Sendable () async -> WorktreesFetchResult,
    onTimeout: @escaping @Sendable () -> WorktreesFetchResult
  ) async -> WorktreesFetchResult {
    let race = DeadlineRace<WorktreesFetchResult>()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        race.start(
          continuation: continuation,
          operation: Task { race.finish(with: await operation()) },
          timer: Task {
            try? await clock.sleep(for: deadline)
            race.finish(with: onTimeout())
          })
      }
    } onCancel: {
      race.finish(with: onTimeout())
    }
  }

  /// Keeps the failures of a load: their messages, and which ones lack git or a reachable
  /// host. `State.currentLoadFailures` reads them back.
  /// Returns the hosts whose rebind mark this load set or cleared, for their holds.
  @discardableResult
  func recordLoadFailures(_ failures: [LoadFailure], state: inout State) -> RebindMarkChange {
    state.loadFailuresByID = Dictionary(
      failures.map { ($0.rootID, $0.message) },
      uniquingKeysWith: { first, _ in first }
    )
    state.gitUnavailableRepositoryIDs = Set(failures.filter(\.isGitUnavailable).map(\.rootID))
    state.loadUnreachableRepositoryIDs = Set(failures.filter(\.isHostUnreachable).map(\.rootID))
    // A failure after the authority check clears the mark; one before it leaves the mark.
    var change = RebindMarkChange.none
    for failure in failures {
      guard let hostProfileID = RepositoryLocation(id: failure.rootID)?.hostProfileID else { continue }
      let step = markRebind(hostProfileID, failure.authority, state: &state)
      change.marked.formUnion(step.marked)
      change.cleared.formUnion(step.cleared)
    }
    // A host marked and cleared by the same load ends as its last failure left it.
    change.marked.formIntersection(state.rebindHostProfileIDs)
    change.cleared.subtract(state.rebindHostProfileIDs)
    return change
  }

  /// While remote folders are off, the prunes keep the hidden remote-form IDs
  /// (`keepsHiddenRemoteID`). A snapshot prunes nothing (`origin`), so a snapshot that a
  /// session without the flag wrote keeps them too; the live load that follows decides.
  func applyRepositories(
    _ repositories: [Repository],
    roots: [RepositoryLocation],
    origin: RepositoryListOrigin,
    state: inout State,
    animated: Bool
  ) -> ApplyRepositoriesResult {
    // An increase in the count can come from any checkout. Only the attempt that
    // owns a pending row can finish it while its repository is still present.
    let repositoryIDs = Set(repositories.map(\.id))
    let filteredPendingWorktrees = state.pendingWorktrees.filter { repositoryIDs.contains($0.repositoryID) }
    let availableWorktreeIDs = Set(repositories.flatMap { $0.worktrees.map(\.id) })
    let isKept = keepsHiddenRemoteID
    let isRemovedByLoad = removedWorktreeIDFilter(
      origin: origin, availableWorktreeIDs: availableWorktreeIDs, state: state)
    let isRemoved: (Worktree.ID) -> Bool = { isRemovedByLoad($0) && !isKept($0) }
    let filteredDeletingIDs = state.deletingWorktreeIDs.intersection(availableWorktreeIDs)
    let filteredSetupScriptIDs = state.pendingSetupScriptWorktreeIDs.filter {
      availableWorktreeIDs.contains($0)
    }
    let filteredFocusIDs = state.pendingTerminalFocusWorktreeIDs.filter {
      availableWorktreeIDs.contains($0)
    }
    let filteredArchivingIDs = state.archivingWorktreeIDs
    let filteredArchiveScriptProgress = state.archiveScriptProgressByWorktreeID.filter {
      availableWorktreeIDs.contains($0.key) || filteredArchivingIDs.contains($0.key)
    }
    let filteredWorktreeInfo = state.worktreeInfoByID.filter {
      availableWorktreeIDs.contains($0.key)
    }
    state.forgetPullRequestRefreshHistory(keeping: availableWorktreeIDs)
    pruneProwlCreatedWorktreeIDs(where: isRemoved, state: &state)
    let identifiedRepositories = IdentifiedArray(uniqueElements: repositories)
    if animated {
      withAnimation {
        state.repositories = identifiedRepositories
        state.pendingWorktrees = filteredPendingWorktrees
        state.deletingWorktreeIDs = filteredDeletingIDs
        state.pendingSetupScriptWorktreeIDs = filteredSetupScriptIDs
        state.pendingTerminalFocusWorktreeIDs = filteredFocusIDs
        state.archivingWorktreeIDs = filteredArchivingIDs
        state.archiveScriptProgressByWorktreeID = filteredArchiveScriptProgress
        state.worktreeInfoByID = filteredWorktreeInfo
      }
    } else {
      state.repositories = identifiedRepositories
      state.pendingWorktrees = filteredPendingWorktrees
      state.deletingWorktreeIDs = filteredDeletingIDs
      state.pendingSetupScriptWorktreeIDs = filteredSetupScriptIDs
      state.pendingTerminalFocusWorktreeIDs = filteredFocusIDs
      state.archivingWorktreeIDs = filteredArchivingIDs
      state.archiveScriptProgressByWorktreeID = filteredArchiveScriptProgress
      state.worktreeInfoByID = filteredWorktreeInfo
    }
    let didPrunePinned = prunePinnedWorktreeIDs(where: isRemoved, state: &state)
    let prunesOrder = origin != .snapshot
    let didPruneRepositoryOrder = prunesOrder && pruneSidebarLayout(roots: roots, state: &state, keeping: isKept)
    let didPruneWorktreeOrder =
      prunesOrder && pruneWorktreeOrderByRepository(roots: roots, state: &state, keeping: isKept)
    let didPruneArchivedWorktrees = pruneArchivedWorktrees(where: isRemoved, state: &state)
    if !state.isShowingArchivedWorktrees, !state.isShowingCanvas,
      !isSidebarSelectionValid(state.selection, state: state)
    {
      state.selection = nil
      state.selectedWorkspaceChildID = nil
    }
    if state.shouldRestoreLastFocusedWorktree {
      state.shouldRestoreLastFocusedWorktree = false
      if state.selection == nil,
        isSelectionValid(state.lastFocusedWorktreeID, state: state)
      {
        state.selection = state.lastFocusedWorktreeID.map(SidebarSelection.worktree)
        state.selectedWorkspaceChildID = nil
      }
    }
    if state.selection == nil, state.shouldSelectFirstAfterReload {
      state.selection = firstAvailableWorktreeID(from: repositories, state: state)
        .map(SidebarSelection.worktree)
      state.selectedWorkspaceChildID = nil
      state.shouldSelectFirstAfterReload = false
    }
    pruneWorkspaceChildInfo(state: &state)
    return ApplyRepositoriesResult(
      didPrunePinned: didPrunePinned,
      didPruneRepositoryOrder: didPruneRepositoryOrder,
      didPruneWorktreeOrder: didPruneWorktreeOrder,
      didPruneArchivedWorktrees: didPruneArchivedWorktrees
    )
  }

  /// The test for a worktree ID that pins, archived worktrees and Prowl-created
  /// marks drop. Call it before the new list replaces `state.repositories`.
  func removedWorktreeIDFilter(
    origin: RepositoryListOrigin,
    availableWorktreeIDs: Set<Worktree.ID>,
    state: State
  ) -> (Worktree.ID) -> Bool {
    switch origin {
    case .snapshot:
      return { _ in false }
    case .live(let failedRootIDs) where failedRootIDs.isEmpty:
      return { !availableWorktreeIDs.contains($0) }
    case .live(let failedRootIDs):
      let removedIDs = Set(
        state.repositories
          .filter { !failedRootIDs.contains($0.id) }
          .flatMap { $0.worktrees.map(\.id) }
      ).subtracting(availableWorktreeIDs)
      return { removedIDs.contains($0) }
    }
  }

  func messageAlert(title: String, message: String) -> AlertState<Alert> {
    AlertState {
      TextState(title)
    } actions: {
      ButtonState(role: .cancel) {
        TextState(String(localized: "OK"))
      }
    } message: {
      TextState(message)
    }
  }

  func confirmationAlertForRepositoryRemoval(
    repositoryID: Repository.ID,
    state: State
  ) -> AlertState<Alert>? {
    guard let repository = state.repositories[id: repositoryID] else {
      return nil
    }
    return AlertState {
      TextState(String(localized: "Remove repository?"))
    } actions: {
      ButtonState(role: .destructive, action: .confirmRemoveRepository(repository.id)) {
        TextState(String(localized: "Remove repository"))
      }
      ButtonState(role: .cancel) {
        TextState(String(localized: "Cancel"))
      }
    } message: {
      TextState(Self.removalMessage(for: repository.location))
    }
  }

  /// What removing a repository does to its data. A remote folder's files stay on its host,
  /// and its host stays in the host list for the next folder there (docs-ai 084 C1).
  static func removalMessage(for location: RepositoryLocation) -> String {
    guard case .remote(let hostProfileID, _) = location else {
      return String(
        localized: "This removes the repository from Prowl. Worktrees and the main repository folder stay on disk.")
    }
    @Shared(.hostProfiles) var hostProfiles: [HostProfile]
    guard let alias = hostProfiles.first(where: { $0.id == hostProfileID })?.alias else {
      return String(
        localized: "This removes the project from Prowl. Its worktrees and files on its host stay as they are.")
    }
    return String(
      localized: """
        This removes the project from Prowl. Its worktrees and files on \(alias) stay as they are, and \
        Prowl stops connecting to \(alias) for it. \(alias) stays in the host list.
        """)
  }

  func selectionDidChange(
    previousSelectionID: Worktree.ID?,
    previousSelectedWorktree: Worktree?,
    selectedWorktreeID: Worktree.ID?,
    selectedWorktree: Worktree?
  ) -> Bool {
    if previousSelectionID != selectedWorktreeID {
      return true
    }
    if previousSelectedWorktree?.location != selectedWorktree?.location {
      return true
    }
    if previousSelectedWorktree?.repositoryLocation != selectedWorktree?.repositoryLocation {
      return true
    }
    return false
  }
}

/// The first of an operation and its deadline to finish resumes the caller; the other is
/// cancelled and its result dropped.
private nonisolated final class DeadlineRace<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Value, Never>?
  private var pending: Value?
  private var tasks: [Task<Void, Never>] = []
  private var isFinished = false

  func start(continuation: CheckedContinuation<Value, Never>, operation: Task<Void, Never>, timer: Task<Void, Never>) {
    let early: Value? = lock.withLock {
      tasks = [operation, timer]
      if isFinished { return pending }
      self.continuation = continuation
      return nil
    }
    if let early {
      operation.cancel()
      timer.cancel()
      continuation.resume(returning: early)
    }
  }

  func finish(with value: Value) {
    let (continuation, tasks): (CheckedContinuation<Value, Never>?, [Task<Void, Never>]) = lock.withLock {
      guard !isFinished else { return (nil, []) }
      isFinished = true
      pending = value
      defer { self.continuation = nil }
      return (self.continuation, self.tasks)
    }
    for task in tasks { task.cancel() }
    continuation?.resume(returning: value)
  }
}

extension RepositoriesFeature {
  /// The kept remote repositories that the load returned.
  nonisolated static func reusedIDs(_ known: [Repository], in loaded: [Repository]) -> Set<Repository.ID> {
    Set(known.map(\.id)).intersection(loaded.map(\.id))
  }
}

extension RepositoriesFeature.State {
  /// The loaded remote repositories that a load keeps as they are once the first live load
  /// is done: their refresh cadence keeps them current (docs-ai 084 B3f).
  var retainedRemoteRepositories: [Repository] {
    isInitialLoadComplete ? Array(repositories.filter { $0.location.localURL == nil }) : []
  }

  /// Whether a load that started at `generation` read a repository before a creation in it
  /// ended. Its list lacks the new worktree, and applying it would close the first tab. A
  /// remote repository that the load kept as it was (`reusedIDs`) was not read.
  func readsBeforeWorktreeCreation(
    _ loaded: [Repository], reusedIDs: Set<Repository.ID>, since generation: Int
  ) -> Bool {
    loaded.contains { repository in
      !reusedIDs.contains(repository.id) && (lastWorktreeCreationGenerations[repository.id] ?? 0) > generation
    }
  }

  /// A poll can update a reused remote repository during the read. Git can also
  /// publish a branch before wt finishes copying files. Keep that checkout out of
  /// the sidebar and CLI targets until its owner can open the first tab with setup.
  func reconciledRepositories(_ loaded: [Repository], reusedIDs: Set<Repository.ID>) -> [Repository] {
    guard !reusedIDs.isEmpty || !worktreeCreationReservations.isEmpty else { return loaded }
    var hidden: [Repository.ID: Set<String>] = [:]
    for reservation in worktreeCreationReservations.values where reservation.hidesCheckout {
      if let name = reservation.name {
        hidden[reservation.repositoryID, default: []].insert(name)
      }
    }
    return loaded.map { snapshot in
      let repository = reusedIDs.contains(snapshot.id) ? (repositories[id: snapshot.id] ?? snapshot) : snapshot
      guard let names = hidden[repository.id] else { return repository }
      var visible = repository.worktrees
      visible.removeAll { names.contains($0.name.lowercased()) }
      return Repository(
        id: repository.id, location: repository.location, name: repository.name, kind: repository.kind,
        worktrees: visible, workspace: repository.workspace)
    }
  }

  /// The failures of the last load, as `recordLoadFailures` kept them.
  var currentLoadFailures: [RepositoriesFeature.LoadFailure] {
    loadFailuresByID.keys.sorted().map { id in
      RepositoriesFeature.LoadFailure(
        rootID: id, message: loadFailuresByID[id] ?? "",
        isGitUnavailable: gitUnavailableRepositoryIDs.contains(id),
        isHostUnreachable: loadUnreachableRepositoryIDs.contains(id),
        // A failure read back from state tells nothing new about the target.
        authority: RepositoryLocation(id: id)?.hostProfileID.map(rebindHostProfileIDs.contains) == true
          ? .changed : .unknown)
    }
  }

  /// How the host of a remote folder answers, for the sidebar (docs-ai 084 C1). A host
  /// profile that needs a rebind pauses every folder on it.
  func remoteHostStatus(for repositoryID: Repository.ID) -> RemoteHostStatus? {
    guard RepositoryLocation.hasRemoteForm(repositoryID),
      let hostProfileID = RepositoryLocation(id: repositoryID)?.hostProfileID
    else { return nil }
    if rebindHostProfileIDs.contains(hostProfileID) { return .needsRebind(hostProfileID) }
    if unreachableRepositoryIDs.contains(repositoryID) { return .unreachable }
    return pollConnectionFailures[repositoryID].map(RemoteHostStatus.connectionFailed)
  }
}

/// The state of a remote folder's host that the sidebar shows (docs-ai 084 C1).
nonisolated enum RemoteHostStatus: Equatable, Sendable {
  /// The host did not answer; a loaded folder shows its last state.
  case unreachable
  /// The SSH configuration reaches another target; the folder waits for a rebind.
  case needsRebind(HostProfile.ID)
  /// The host answered, but Prowl has no usable connection for a reason the user must fix,
  /// such as a refused login or a changed host key; a loaded folder shows its last state.
  case connectionFailed(String)
}
