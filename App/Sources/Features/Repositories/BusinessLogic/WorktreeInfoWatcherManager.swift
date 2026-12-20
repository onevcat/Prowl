import Dispatch
import Foundation
import ProwlCLIShared

@MainActor
final class WorktreeInfoWatcherManager {
  typealias WorktreePhaseOffset = @Sendable (Worktree.ID, Duration) -> Duration
  typealias RepositoryPhaseOffset = @Sendable (RepositoryLocation, Duration) -> Duration
  typealias WorktreeFileEventMonitorFactory =
    @MainActor @Sendable (
      _ worktree: Worktree,
      _ onEvent: @escaping @MainActor @Sendable () -> Void
    ) -> WorktreeFileEventMonitoring?
  typealias PlainRepositoryFileEventMonitorFactory =
    @MainActor @Sendable (
      _ rootURL: URL,
      _ onEvent: @escaping @MainActor @Sendable () -> Void
    ) -> WorktreeFileEventMonitoring?
  typealias WorktreeHeadEventMonitorFactory =
    @MainActor @Sendable (
      _ worktreeID: Worktree.ID,
      _ headURL: URL,
      _ onEvent: @escaping @MainActor @Sendable (DispatchSource.FileSystemEvent) -> Void
    ) -> WorktreeHeadEventMonitoring?
  typealias WorktreeRegistryMonitorFactory =
    @MainActor @Sendable (
      _ repositoryRootURL: URL,
      _ onEvent: @escaping @MainActor @Sendable () -> Void
    ) -> WorktreeRegistryMonitoring?
  typealias RemoteConfigMonitorFactory =
    @MainActor @Sendable (
      _ repositoryRootURL: URL,
      _ onEvent: @escaping @MainActor @Sendable () -> Void
    ) -> RemoteConfigMonitoring?

  private struct HeadWatcher {
    let headURL: URL
    let monitor: WorktreeHeadEventMonitoring
  }

  private struct RefreshTask {
    let interval: Duration
    let task: Task<Void, Never>
  }

  // Times are offsets on the manager's clock, so a shorter interval can be measured against the
  // sleep already under way.
  private struct PullRequestRefreshTask {
    let id: UUID
    let isFocused: Bool
    let task: Task<Void, Never>
    var sleepStartedAt: Duration
    var fireTime: Duration
  }

  private struct PullRequestSelectionCooldownTask {
    let id: UUID
    let task: Task<Void, Never>
  }

  private struct RepeatingTaskRequest {
    let worktreeID: Worktree.ID
    let interval: Duration
    let initialDelay: Duration
    let immediate: Bool
    let forceReschedule: Bool
    let makeEvent: (Worktree.ID) -> WorktreeInfoWatcherClient.Event?
  }

  private struct RefreshTiming: Equatable {
    let focused: Duration
    let unfocused: Duration
    let unfocusedPerWorktree: Duration
  }

  struct LineChangesTiming: Equatable, Sendable {
    let filesChangedDebounce: Duration
    let eventDebounce: Duration

    static let small = LineChangesTiming(filesChangedDebounce: .seconds(1), eventDebounce: .seconds(2))
    static let medium = LineChangesTiming(filesChangedDebounce: .seconds(2), eventDebounce: .seconds(5))
    static let large = LineChangesTiming(filesChangedDebounce: .seconds(5), eventDebounce: .seconds(15))

    static func tier(forIndexEntryCount count: Int) -> LineChangesTiming {
      switch count {
      case ..<5_000: return .small
      case ..<20_000: return .medium
      default: return .large
      }
    }
  }

  typealias IndexEntryCountProvider = @Sendable (URL) -> Int?

  private let defaultLineChangesTiming: LineChangesTiming
  private let repositoryWorktreesEventDebounceInterval: Duration
  private let remoteConfigEventDebounceInterval: Duration
  private let lineChangesSafetyRefreshInterval: Duration
  private let indexEntryCountProvider: IndexEntryCountProvider
  private(set) var repositoryLineChangesTimings: [URL: LineChangesTiming] = [:]
  private var repositoryTimingRefreshTask: Task<Void, Never>?
  private let pullRequestSelectionRefreshCooldown: Duration
  private let refreshTiming: RefreshTiming
  private let lineChangePhaseOffset: WorktreePhaseOffset
  private let pullRequestPhaseOffset: RepositoryPhaseOffset
  private let worktreeFileEventMonitorFactory: WorktreeFileEventMonitorFactory
  private let plainRepositoryFileEventMonitorFactory: PlainRepositoryFileEventMonitorFactory
  private let worktreeHeadEventMonitorFactory: WorktreeHeadEventMonitorFactory
  private let worktreeRegistryMonitorFactory: WorktreeRegistryMonitorFactory
  private let remoteConfigMonitorFactory: RemoteConfigMonitorFactory
  private let sleep: @Sendable (Duration) async throws -> Void
  private let elapsed: @Sendable () -> Duration
  private var worktrees: [Worktree.ID: Worktree] = [:]
  private var headWatchers: [Worktree.ID: HeadWatcher] = [:]
  private var worktreeFileEventMonitors: [Worktree.ID: WorktreeFileEventMonitoring] = [:]
  private var worktreeRegistryMonitors: [URL: WorktreeRegistryMonitoring] = [:]
  private var remoteConfigMonitors: [URL: RemoteConfigMonitoring] = [:]
  private var plainRepositoryMonitors: [URL: WorktreeFileEventMonitoring] = [:]
  private var plainRepositoryRootsWithGitEvent: Set<URL> = []
  private let plainRepositoryDebouncer: KeyedDebouncer<URL>
  private let branchChangedDebouncer: KeyedDebouncer<Worktree.ID>
  private let repositoryWorktreesDebouncer: KeyedDebouncer<URL>
  private let remoteConfigDebouncer: KeyedDebouncer<URL>
  private let restartDebouncer: KeyedDebouncer<Worktree.ID>
  private let lineChangesRefreshDebouncer: KeyedDebouncer<Worktree.ID>
  private var pullRequestTasks: [RepositoryLocation: PullRequestRefreshTask] = [:]
  private var lineChangeSafetyTasks: [Worktree.ID: RefreshTask] = [:]
  private var deferredLineChangeIDs: Set<Worktree.ID> = []
  private var openedWorktreeIDs: Set<Worktree.ID> = []
  private var hasCompletedInitialWorktreeLoad = false
  private var selectedWorktreeID: Worktree.ID?
  private var pullRequestTrackingEnabled = true
  private var pullRequestSelectionCooldownTasksByRepo: [RepositoryLocation: PullRequestSelectionCooldownTask] = [:]
  private var lastSelectedWorktreeIDByRepo: [RepositoryLocation: Worktree.ID] = [:]
  private var eventContinuation: AsyncStream<WorktreeInfoWatcherClient.Event>.Continuation?

  init<C: Clock<Duration>>(
    focusedInterval: Duration = .seconds(30),
    unfocusedInterval: Duration = .seconds(60),
    unfocusedIntervalPerWorktree: Duration = .seconds(2),
    defaultLineChangesTiming: LineChangesTiming = .small,
    repositoryWorktreesEventDebounceInterval: Duration = .seconds(2),
    remoteConfigEventDebounceInterval: Duration = .seconds(2),
    lineChangesSafetyRefreshInterval: Duration = .seconds(300),
    pullRequestSelectionRefreshCooldown: Duration = .seconds(5),
    lineChangePhaseOffset: @escaping WorktreePhaseOffset = WorktreeInfoWatcherManager.defaultLineChangePhaseOffset,
    pullRequestPhaseOffset: @escaping RepositoryPhaseOffset = WorktreeInfoWatcherManager.defaultPullRequestPhaseOffset,
    worktreeFileEventMonitorFactory: @escaping WorktreeFileEventMonitorFactory =
      WorktreeInfoWatcherManager.defaultWorktreeFileEventMonitorFactory,
    plainRepositoryFileEventMonitorFactory: @escaping PlainRepositoryFileEventMonitorFactory =
      WorktreeInfoWatcherManager.defaultPlainRepositoryFileEventMonitorFactory,
    worktreeHeadEventMonitorFactory: @escaping WorktreeHeadEventMonitorFactory =
      WorktreeInfoWatcherManager.defaultWorktreeHeadEventMonitorFactory,
    worktreeRegistryMonitorFactory: @escaping WorktreeRegistryMonitorFactory =
      WorktreeInfoWatcherManager.defaultWorktreeRegistryMonitorFactory,
    remoteConfigMonitorFactory: @escaping RemoteConfigMonitorFactory =
      WorktreeInfoWatcherManager.defaultRemoteConfigMonitorFactory,
    indexEntryCountProvider: @escaping IndexEntryCountProvider = { GitClient.indexEntryCount(at: $0) },
    clock: C = ContinuousClock()
  ) {
    refreshTiming = RefreshTiming(
      focused: focusedInterval,
      unfocused: unfocusedInterval,
      unfocusedPerWorktree: unfocusedIntervalPerWorktree
    )
    self.defaultLineChangesTiming = defaultLineChangesTiming
    self.repositoryWorktreesEventDebounceInterval = repositoryWorktreesEventDebounceInterval
    self.remoteConfigEventDebounceInterval = remoteConfigEventDebounceInterval
    self.lineChangesSafetyRefreshInterval = lineChangesSafetyRefreshInterval
    self.pullRequestSelectionRefreshCooldown = pullRequestSelectionRefreshCooldown
    self.lineChangePhaseOffset = lineChangePhaseOffset
    self.pullRequestPhaseOffset = pullRequestPhaseOffset
    self.worktreeFileEventMonitorFactory = worktreeFileEventMonitorFactory
    self.plainRepositoryFileEventMonitorFactory = plainRepositoryFileEventMonitorFactory
    self.worktreeHeadEventMonitorFactory = worktreeHeadEventMonitorFactory
    self.worktreeRegistryMonitorFactory = worktreeRegistryMonitorFactory
    self.remoteConfigMonitorFactory = remoteConfigMonitorFactory
    self.indexEntryCountProvider = indexEntryCountProvider
    self.sleep = { duration in
      try await clock.sleep(for: duration)
    }
    let origin = clock.now
    self.elapsed = { origin.duration(to: clock.now) }
    branchChangedDebouncer = KeyedDebouncer(interval: .milliseconds(200), clock: clock)
    repositoryWorktreesDebouncer = KeyedDebouncer(interval: repositoryWorktreesEventDebounceInterval, clock: clock)
    remoteConfigDebouncer = KeyedDebouncer(interval: remoteConfigEventDebounceInterval, clock: clock)
    restartDebouncer = KeyedDebouncer(interval: .seconds(5), clock: clock)
    plainRepositoryDebouncer = KeyedDebouncer(interval: .seconds(1), clock: clock)
    // Callers always pass an explicit per-worktree delay; the instance interval
    // is only a nominal default.
    lineChangesRefreshDebouncer = KeyedDebouncer(interval: defaultLineChangesTiming.eventDebounce, clock: clock)
  }

  func handleCommand(_ command: WorktreeInfoWatcherClient.Command) {
    switch command {
    case .setWorktrees(let worktrees):
      setWorktrees(worktrees)
    case .setOpenedWorktreeIDs(let worktreeIDs):
      setOpenedWorktreeIDs(worktreeIDs)
    case .setSelectedWorktreeID(let worktreeID):
      setSelectedWorktreeID(worktreeID)
    case .refreshLineChanges:
      rereadRepositoryTimings()
      scheduleLineChangesRefreshForAllWorktrees()
    case .setPullRequestTrackingEnabled(let isEnabled):
      setPullRequestTrackingEnabled(isEnabled)
    case .setPlainRepositoryRoots(let roots):
      setPlainRepositoryRoots(roots)
    case .stop:
      stopAll()
    }
  }

  func eventStream() -> AsyncStream<WorktreeInfoWatcherClient.Event> {
    eventContinuation?.finish()
    let (stream, continuation) = AsyncStream.makeStream(of: WorktreeInfoWatcherClient.Event.self)
    eventContinuation = continuation
    return stream
  }

  private func setWorktrees(_ worktrees: [Worktree]) {
    let isInitialWorktreeLoad = !hasCompletedInitialWorktreeLoad && self.worktrees.isEmpty && !worktrees.isEmpty
    var worktreesByID: [Worktree.ID: Worktree] = [:]
    var uniqueWorktrees: [Worktree] = []
    for worktree in worktrees where worktreesByID[worktree.id] == nil {
      worktreesByID[worktree.id] = worktree
      uniqueWorktrees.append(worktree)
    }
    let desiredIDs = Set(worktreesByID.keys)
    let currentIDs = Set(self.worktrees.keys)
    let previousIDsByRepository = Dictionary(grouping: self.worktrees.values, by: \.repositoryLocation)
      .mapValues { Set($0.map(\.id)) }
    let removedIDs = currentIDs.subtracting(desiredIDs)
    for id in removedIDs {
      stopWatcher(for: id)
    }
    if !removedIDs.isEmpty {
      deferredLineChangeIDs.subtract(removedIDs)
      openedWorktreeIDs.subtract(removedIDs)
    }
    let newIDs = desiredIDs.subtracting(currentIDs)
    if !newIDs.isEmpty && !isInitialWorktreeLoad {
      deferredLineChangeIDs.formUnion(newIDs)
    }
    let previousWorktrees = self.worktrees
    self.worktrees = worktreesByID
    for worktree in uniqueWorktrees {
      configureWatcher(for: worktree)
      if isInitialWorktreeLoad {
        emitLineChangesChanged(worktreeID: worktree.id)
      } else if newIDs.contains(worktree.id) {
        scheduleLineChangesRefresh(worktreeID: worktree.id, delay: deferredLineChangesRefreshDelay(for: worktree))
      } else if previousWorktrees[worktree.id] != worktree, !deferredLineChangeIDs.contains(worktree.id) {
        // An unchanged worktree keeps its counts: a batch delete sends one list for each deleted
        // worktree, and a refresh of every worktree each time starts thousands of git processes.
        emitLineChangesChanged(worktreeID: worktree.id)
      }
      syncLineChangesActivity(for: worktree.id)
    }
    if isInitialWorktreeLoad {
      hasCompletedInitialWorktreeLoad = true
    }
    let repositories = Set(uniqueWorktrees.map(\.repositoryLocation))
    // The local monitors watch only repositories on this Mac, keyed by the standardized root.
    // A remote repository's changes come from its host's refresh (docs-ai 084 B3).
    let localRoots = Set(repositories.compactMap { $0.localURL?.standardizedFileURL })
    refreshRepositoryTimings(for: localRoots)
    syncWorktreeRegistryMonitors(localRoots: localRoots)
    syncRemoteConfigMonitors(localRoots: localRoots)
    let currentIDsByRepository = Dictionary(grouping: uniqueWorktrees, by: \.repositoryLocation)
      .mapValues { Set($0.map(\.id)) }
    for repository in repositories {
      // Only a repository whose worktrees changed needs fresh pull request state now; the others
      // keep their schedule, so adding one worktree does not re-query every repository.
      let changed = previousIDsByRepository[repository] != currentIDsByRepository[repository]
      updatePullRequestSchedule(repository: repository, immediate: changed)
    }
    let obsoleteRepositories = pullRequestTasks.keys.filter { !repositories.contains($0) }
    for repository in obsoleteRepositories {
      pullRequestTasks.removeValue(forKey: repository)?.task.cancel()
    }
    let obsoleteCooldownRepositories = pullRequestSelectionCooldownTasksByRepo.keys.filter {
      !repositories.contains($0)
    }
    for repository in obsoleteCooldownRepositories {
      cancelPullRequestSelectionCooldown(for: repository)
    }
    let obsoleteSelectionRepositories = lastSelectedWorktreeIDByRepo.keys.filter {
      !repositories.contains($0)
    }
    for repository in obsoleteSelectionRepositories {
      lastSelectedWorktreeIDByRepo.removeValue(forKey: repository)
    }
  }

  private func setOpenedWorktreeIDs(_ worktreeIDs: Set<Worktree.ID>) {
    let validIDs = worktreeIDs.intersection(worktrees.keys)
    guard validIDs != openedWorktreeIDs else {
      return
    }
    let affectedIDs = openedWorktreeIDs.symmetricDifference(validIDs)
    openedWorktreeIDs = validIDs
    for worktreeID in affectedIDs {
      syncLineChangesActivity(for: worktreeID)
    }
  }

  private func setSelectedWorktreeID(_ worktreeID: Worktree.ID?) {
    guard selectedWorktreeID != worktreeID else {
      return
    }
    let previousWorktreeID = selectedWorktreeID
    let previousRepository = previousWorktreeID.flatMap { worktrees[$0]?.repositoryLocation }
    selectedWorktreeID = worktreeID
    let nextRepository = worktreeID.flatMap { worktrees[$0]?.repositoryLocation }
    if let previousWorktreeID {
      syncLineChangesActivity(for: previousWorktreeID)
    }
    if let worktreeID {
      emitLineChangesChanged(worktreeID: worktreeID)
      syncLineChangesActivity(for: worktreeID)
    }
    // When switching to a different worktree, cancel any active cooldown so the PR refresh
    // fires immediately. Re-selecting the same worktree still respects the cooldown.
    if let previousRepository, previousRepository == nextRepository {
      handlePullRequestRefreshOnSelection(repository: previousRepository, worktreeID: worktreeID)
      return
    }
    if let previousRepository {
      updatePullRequestSchedule(repository: previousRepository, immediate: false)
    }
    if let nextRepository {
      handlePullRequestRefreshOnSelection(repository: nextRepository, worktreeID: worktreeID)
    }
  }

  private func configureWatcher(for worktree: Worktree) {
    guard
      let worktreeURL = worktree.location.localURL,
      let headURL = GitWorktreeHeadResolver.headURL(
        for: worktreeURL,
        fileManager: .default
      )
    else {
      stopWatcher(for: worktree.id)
      return
    }
    if let existing = headWatchers[worktree.id], existing.headURL == headURL {
      return
    }
    stopWatcher(for: worktree.id)
    startWatcher(worktreeID: worktree.id, headURL: headURL)
  }

  private func startWatcher(worktreeID: Worktree.ID, headURL: URL) {
    guard
      let monitor = worktreeHeadEventMonitorFactory(
        worktreeID, headURL,
        { [weak self] event in
          self?.handleEvent(worktreeID: worktreeID, event: event)
        })
    else {
      return
    }
    headWatchers[worktreeID] = HeadWatcher(headURL: headURL, monitor: monitor)
  }

  private func handleEvent(
    worktreeID: Worktree.ID,
    event: DispatchSource.FileSystemEvent
  ) {
    if event.contains(.delete) || event.contains(.rename) {
      stopHeadWatcher(for: worktreeID)
      scheduleRestart(worktreeID: worktreeID)
      scheduleBranchChanged(worktreeID: worktreeID)
      return
    }
    scheduleBranchChanged(worktreeID: worktreeID)
    scheduleFilesChanged(worktreeID: worktreeID)
  }

  private func scheduleBranchChanged(worktreeID: Worktree.ID) {
    branchChangedDebouncer.schedule(worktreeID) { [weak self] in
      self?.emit(.branchChanged(worktreeID: worktreeID))
    }
  }

  private func scheduleFilesChanged(worktreeID: Worktree.ID) {
    // Route through scheduleLineChangesRefresh so the scheduled task calls
    // emitLineChangesChanged (which clears deferredLineChangeIDs) instead of
    // emitting directly. Keep filesChangedDebounce for fast HEAD-change refresh.
    let delay = lineChangesTiming(for: worktreeID).filesChangedDebounce
    scheduleLineChangesRefresh(worktreeID: worktreeID, delay: delay)
  }

  private func scheduleRestart(worktreeID: Worktree.ID) {
    restartDebouncer.schedule(worktreeID) { [weak self] in
      self?.restartWatcher(worktreeID: worktreeID)
    }
  }

  private func restartWatcher(worktreeID: Worktree.ID) {
    guard headWatchers[worktreeID] == nil else {
      return
    }
    guard let worktree = worktrees[worktreeID] else {
      return
    }
    configureWatcher(for: worktree)
    scheduleBranchChanged(worktreeID: worktreeID)
  }

  private func stopHeadWatcher(for worktreeID: Worktree.ID) {
    if let watcher = headWatchers.removeValue(forKey: worktreeID) {
      watcher.monitor.cancel()
    }
  }

  private func stopWatcher(for worktreeID: Worktree.ID) {
    stopHeadWatcher(for: worktreeID)
    stopWorktreeFileEventMonitor(for: worktreeID)
    branchChangedDebouncer.cancel(worktreeID)
    restartDebouncer.cancel(worktreeID)
    lineChangeSafetyTasks.removeValue(forKey: worktreeID)?.task.cancel()
    lineChangesRefreshDebouncer.cancel(worktreeID)
  }

  private func setPlainRepositoryRoots(_ roots: [URL]) {
    let desiredRoots = Set(roots.map { $0.standardizedFileURL })
    let currentRoots = Set(plainRepositoryMonitors.keys)
    for root in currentRoots.subtracting(desiredRoots) {
      plainRepositoryMonitors[root]?.cancel()
      plainRepositoryMonitors.removeValue(forKey: root)
      plainRepositoryRootsWithGitEvent.remove(root)
      plainRepositoryDebouncer.cancel(root)
    }
    for root in desiredRoots.subtracting(currentRoots) {
      guard
        let monitor = plainRepositoryFileEventMonitorFactory(
          root,
          { [weak self] in
            self?.handlePlainRepositoryFileEvent(root)
          }
        )
      else {
        continue
      }
      plainRepositoryMonitors[root] = monitor
    }
  }

  private func handlePlainRepositoryFileEvent(_ root: URL) {
    plainRepositoryDebouncer.schedule(root) { [weak self] in
      guard let self else { return }
      let dotGitURL = root.appending(path: ".git")
      guard FileManager.default.fileExists(atPath: dotGitURL.path(percentEncoded: false)) else {
        plainRepositoryRootsWithGitEvent.remove(root)
        return
      }
      guard plainRepositoryRootsWithGitEvent.insert(root).inserted else { return }
      emit(.plainRepositoryBecameGitRepository(root))
    }
  }

  private func stopAll() {
    repositoryTimingRefreshTask?.cancel()
    repositoryTimingRefreshTask = nil
    for watcher in headWatchers.values {
      watcher.monitor.cancel()
    }
    branchChangedDebouncer.cancelAll()
    restartDebouncer.cancelAll()
    lineChangesRefreshDebouncer.cancelAll()
    repositoryWorktreesDebouncer.cancelAll()
    remoteConfigDebouncer.cancelAll()
    for task in pullRequestTasks.values {
      task.task.cancel()
    }
    for task in lineChangeSafetyTasks.values {
      task.task.cancel()
    }
    for monitor in worktreeFileEventMonitors.values {
      monitor.cancel()
    }
    for monitor in worktreeRegistryMonitors.values {
      monitor.cancel()
    }
    for monitor in remoteConfigMonitors.values {
      monitor.cancel()
    }
    for monitor in plainRepositoryMonitors.values {
      monitor.cancel()
    }
    plainRepositoryDebouncer.cancelAll()
    headWatchers.removeAll()
    worktreeFileEventMonitors.removeAll()
    worktreeRegistryMonitors.removeAll()
    remoteConfigMonitors.removeAll()
    plainRepositoryMonitors.removeAll()
    plainRepositoryRootsWithGitEvent.removeAll()
    pullRequestTasks.removeAll()
    lineChangeSafetyTasks.removeAll()
    deferredLineChangeIDs.removeAll()
    openedWorktreeIDs.removeAll()
    hasCompletedInitialWorktreeLoad = false
    cancelAllPullRequestSelectionCooldownTasks()
    lastSelectedWorktreeIDByRepo.removeAll()
    worktrees.removeAll()
    selectedWorktreeID = nil
    pullRequestTrackingEnabled = true
    eventContinuation?.finish()
  }

  private func setPullRequestTrackingEnabled(_ enabled: Bool) {
    guard pullRequestTrackingEnabled != enabled else {
      return
    }
    pullRequestTrackingEnabled = enabled
    if enabled {
      let repositories = Set(worktrees.values.map(\.repositoryLocation))
      for repository in repositories {
        updatePullRequestSchedule(repository: repository, immediate: true)
      }
      return
    }
    for task in pullRequestTasks.values {
      task.task.cancel()
    }
    pullRequestTasks.removeAll()
    cancelAllPullRequestSelectionCooldownTasks()
  }

  private func updatePullRequestSchedule(repository: RepositoryLocation, immediate: Bool) {
    guard pullRequestTrackingEnabled else {
      pullRequestTasks.removeValue(forKey: repository)?.task.cancel()
      return
    }
    let worktreeIDs = repositoryWorktreeIDs(for: repository)
    guard !worktreeIDs.isEmpty else {
      pullRequestTasks.removeValue(forKey: repository)?.task.cancel()
      return
    }
    let isFocused = selectedWorktreeID.map { worktreeIDs.contains($0) } ?? false
    let interval = pullRequestInterval(isFocused: isFocused)
    if let existing = pullRequestTasks[repository], existing.isFocused == isFocused, !immediate {
      // A running timer reads the interval again after each refresh, so a longer interval needs no
      // restart; restarting would push an unchanged repository's refresh back every time a
      // worktree appears elsewhere. A shorter one brings the refresh forward to when the shorter
      // interval, counted from the same start, would have fired.
      let shortenedFireTime = existing.sleepStartedAt + interval
      guard shortenedFireTime < existing.fireTime else {
        return
      }
      let remaining = shortenedFireTime - elapsed()
      if remaining > .zero {
        startPullRequestTimer(repository: repository, isFocused: isFocused, firstDelay: remaining)
        return
      }
      emitPullRequestRefresh(repository: repository)
      startPullRequestTimer(repository: repository, isFocused: isFocused, firstDelay: interval)
      return
    }
    if immediate {
      emitPullRequestRefresh(repository: repository)
    }
    let firstDelay = interval + pullRequestPhaseOffset(repository, interval)
    startPullRequestTimer(repository: repository, isFocused: isFocused, firstDelay: firstDelay)
  }

  private func startPullRequestTimer(repository: RepositoryLocation, isFocused: Bool, firstDelay: Duration) {
    pullRequestTasks[repository]?.task.cancel()
    let id = UUID()
    let sleep = self.sleep
    let task = Task { [weak self, sleep] in
      var delay = firstDelay
      while !Task.isCancelled {
        do {
          try await sleep(delay)
        } catch {
          return
        }
        let nextDelay = await MainActor.run { () -> Duration? in
          // A timer replaced while its sleep was ending must not refresh as well as its successor.
          guard let self, !Task.isCancelled, self.pullRequestTasks[repository]?.id == id else {
            return nil
          }
          self.emitPullRequestRefresh(repository: repository)
          let next = self.pullRequestInterval(isFocused: isFocused)
          self.recordPullRequestSleep(repository: repository, id: id, delay: next)
          return next
        }
        guard let nextDelay else {
          return
        }
        delay = nextDelay
      }
    }
    let now = elapsed()
    pullRequestTasks[repository] = PullRequestRefreshTask(
      id: id,
      isFocused: isFocused,
      task: task,
      sleepStartedAt: now,
      fireTime: now + firstDelay
    )
  }

  private func recordPullRequestSleep(repository: RepositoryLocation, id: UUID, delay: Duration) {
    guard pullRequestTasks[repository]?.id == id else {
      return
    }
    let now = elapsed()
    pullRequestTasks[repository]?.sleepStartedAt = now
    pullRequestTasks[repository]?.fireTime = now + delay
  }

  // Every repository's background refresh lands in one batched query per host, so its size, and
  // the server time GitHub charges the shared account for it, grows with the total worktree count.
  // Spacing the sweep out by the same count keeps that cost per hour flat.
  private func pullRequestInterval(isFocused: Bool) -> Duration {
    if isFocused {
      return refreshTiming.focused
    }
    let trackedWorktreeCount = worktrees.count
    return max(refreshTiming.unfocused, refreshTiming.unfocusedPerWorktree * trackedWorktreeCount)
  }

  private func repositoryWorktreeIDs(for repository: RepositoryLocation) -> [Worktree.ID] {
    worktrees
      .values
      .filter { $0.repositoryLocation == repository }
      .map(\.id)
      .sorted()
  }

  private func emitPullRequestRefresh(repository: RepositoryLocation) {
    guard pullRequestTrackingEnabled else {
      return
    }
    let worktreeIDs = repositoryWorktreeIDs(for: repository)
    guard !worktreeIDs.isEmpty else {
      return
    }
    emit(.repositoryPullRequestRefresh(repository: repository, worktreeIDs: worktreeIDs))
  }

  private func scheduleLineChangesRefreshForAllWorktrees() {
    for worktree in worktrees.values {
      scheduleLineChangesRefresh(worktreeID: worktree.id, delay: lineChangesRefreshDelay(for: worktree))
    }
  }

  private func scheduleLineChangesRefresh(
    worktreeID: Worktree.ID,
    delay: Duration
  ) {
    guard worktrees[worktreeID] != nil else {
      return
    }
    lineChangesRefreshDebouncer.schedule(worktreeID, after: delay) { [weak self] in
      self?.emitLineChangesChanged(worktreeID: worktreeID)
    }
  }

  private func scheduleLineChangesDebouncedRefresh(worktreeID: Worktree.ID) {
    scheduleLineChangesRefresh(worktreeID: worktreeID, delay: lineChangesTiming(for: worktreeID).eventDebounce)
  }

  private func updateLineChangesSafetySchedule(worktreeID: Worktree.ID) {
    guard isLineChangesActive(worktreeID), worktrees[worktreeID] != nil else {
      lineChangeSafetyTasks.removeValue(forKey: worktreeID)?.task.cancel()
      return
    }
    let request = RepeatingTaskRequest(
      worktreeID: worktreeID,
      interval: lineChangesSafetyRefreshInterval,
      initialDelay: lineChangesSafetyRefreshInterval,
      immediate: false,
      forceReschedule: false,
      makeEvent: { [weak self] worktreeID in
        self?.makeLineChangesChangedEvent(worktreeID: worktreeID)
      }
    )
    updateRepeatingTask(request, tasks: &lineChangeSafetyTasks)
  }

  private func lineChangesRefreshDelay(for worktree: Worktree) -> Duration {
    let interval = worktree.id == selectedWorktreeID ? refreshTiming.focused : refreshTiming.unfocused
    return lineChangePhaseOffset(worktree.id, interval)
  }

  private func deferredLineChangesRefreshDelay(for worktree: Worktree) -> Duration {
    let interval = worktree.id == selectedWorktreeID ? refreshTiming.focused : refreshTiming.unfocused
    return interval + lineChangePhaseOffset(worktree.id, interval)
  }

  private func emitLineChangesChanged(worktreeID: Worktree.ID) {
    guard let event = makeLineChangesChangedEvent(worktreeID: worktreeID) else {
      return
    }
    emit(event)
  }

  private func makeLineChangesChangedEvent(worktreeID: Worktree.ID) -> WorktreeInfoWatcherClient.Event? {
    guard worktrees[worktreeID]?.location.localURL != nil else {
      return nil
    }
    deferredLineChangeIDs.remove(worktreeID)
    return .filesChanged(worktreeID: worktreeID)
  }

  private func syncLineChangesActivity(for worktreeID: Worktree.ID) {
    guard let worktree = worktrees[worktreeID], isLineChangesActive(worktreeID) else {
      stopWorktreeFileEventMonitor(for: worktreeID)
      lineChangeSafetyTasks.removeValue(forKey: worktreeID)?.task.cancel()
      return
    }
    startWorktreeFileEventMonitorIfNeeded(for: worktree)
    updateLineChangesSafetySchedule(worktreeID: worktreeID)
  }

  /// Line counts are read only for local worktrees: a remote worktree's counts come from
  /// its host's refresh (B3).
  private func isLineChangesActive(_ worktreeID: Worktree.ID) -> Bool {
    guard worktrees[worktreeID]?.location.localURL != nil else { return false }
    return selectedWorktreeID == worktreeID || openedWorktreeIDs.contains(worktreeID)
  }

  private func lineChangesTiming(for worktreeID: Worktree.ID) -> LineChangesTiming {
    guard let worktree = worktrees[worktreeID] else { return defaultLineChangesTiming }
    guard let root = worktree.repositoryLocation.localURL?.standardizedFileURL else {
      return defaultLineChangesTiming
    }
    return repositoryLineChangesTimings[root] ?? defaultLineChangesTiming
  }

  private func refreshRepositoryTimings(for localRoots: Set<URL>) {
    let obsoleteRoots = repositoryLineChangesTimings.keys.filter { !localRoots.contains($0) }
    for root in obsoleteRoots {
      repositoryLineChangesTimings.removeValue(forKey: root)
    }
    for root in localRoots where repositoryLineChangesTimings[root] == nil {
      if let count = indexEntryCountProvider(root) {
        repositoryLineChangesTimings[root] = LineChangesTiming.tier(forIndexEntryCount: count)
      }
    }
  }

  /// Rereads the index count of every current local root, so a repository that crossed a tier
  /// boundary gets new delays. The reads run off the main actor: a root on a slow or mounted
  /// volume must not stall app activation. A newer refresh supersedes an earlier one, a root
  /// removed during the read is ignored, and a failed read keeps the last known tier.
  private func rereadRepositoryTimings() {
    repositoryTimingRefreshTask?.cancel()
    let roots = localRepositoryRoots()
    guard !roots.isEmpty else {
      repositoryTimingRefreshTask = nil
      return
    }
    let provider = indexEntryCountProvider
    repositoryTimingRefreshTask = Task { [weak self] in
      let counts = await Self.readIndexEntryCounts(for: roots, using: provider)
      guard !Task.isCancelled, let self else { return }
      let currentRoots = self.localRepositoryRoots()
      for (root, count) in counts where currentRoots.contains(root) {
        self.repositoryLineChangesTimings[root] = LineChangesTiming.tier(forIndexEntryCount: count)
      }
    }
  }

  private func localRepositoryRoots() -> Set<URL> {
    Set(worktrees.values.compactMap { $0.repositoryLocation.localURL?.standardizedFileURL })
  }

  nonisolated private static let indexEntryCountQueue = DispatchQueue(
    label: "com.onevcat.prowl.worktree-info.index-entry-count",
    qos: .utility
  )

  // A dispatch queue, not a detached task: the provider blocks on file I/O, and a blocked
  // task would hold a cooperative thread.
  nonisolated private static func readIndexEntryCounts(
    for roots: Set<URL>,
    using provider: @escaping IndexEntryCountProvider
  ) async -> [URL: Int] {
    await withCheckedContinuation { continuation in
      indexEntryCountQueue.async {
        var counts: [URL: Int] = [:]
        for root in roots {
          if let count = provider(root) {
            counts[root] = count
          }
        }
        continuation.resume(returning: counts)
      }
    }
  }

  private func startWorktreeFileEventMonitorIfNeeded(for worktree: Worktree) {
    guard worktreeFileEventMonitors[worktree.id] == nil, worktree.location.localURL != nil else {
      return
    }
    worktreeFileEventMonitors[worktree.id] = worktreeFileEventMonitorFactory(worktree) { [weak self] in
      self?.scheduleLineChangesDebouncedRefresh(worktreeID: worktree.id)
    }
  }

  private func stopWorktreeFileEventMonitor(for worktreeID: Worktree.ID) {
    worktreeFileEventMonitors.removeValue(forKey: worktreeID)?.cancel()
  }

  private func syncWorktreeRegistryMonitors(localRoots: Set<URL>) {
    let obsoleteRoots = worktreeRegistryMonitors.keys.filter { !localRoots.contains($0) }
    for root in obsoleteRoots {
      worktreeRegistryMonitors.removeValue(forKey: root)?.cancel()
      repositoryWorktreesDebouncer.cancel(root)
    }
    for root in localRoots where worktreeRegistryMonitors[root] == nil {
      worktreeRegistryMonitors[root] = worktreeRegistryMonitorFactory(root) { [weak self] in
        self?.scheduleRepositoryWorktreesChanged(root: root)
      }
    }
  }

  private func syncRemoteConfigMonitors(localRoots: Set<URL>) {
    let obsoleteRoots = remoteConfigMonitors.keys.filter { !localRoots.contains($0) }
    for root in obsoleteRoots {
      remoteConfigMonitors.removeValue(forKey: root)?.cancel()
      remoteConfigDebouncer.cancel(root)
    }
    for root in localRoots where remoteConfigMonitors[root] == nil {
      remoteConfigMonitors[root] = remoteConfigMonitorFactory(root) { [weak self] in
        self?.scheduleRepositoryRemoteConfigurationChanged(root: root)
      }
    }
  }

  private func scheduleRepositoryWorktreesChanged(root: URL) {
    repositoryWorktreesDebouncer.schedule(root) { [weak self] in
      self?.emit(.repositoryWorktreesChanged(repository: .local(root)))
    }
  }

  private func scheduleRepositoryRemoteConfigurationChanged(root: URL) {
    remoteConfigDebouncer.schedule(root) { [weak self] in
      self?.emit(.repositoryRemoteConfigurationChanged(repository: .local(root)))
    }
  }

  private func updateRepeatingTask(
    _ request: RepeatingTaskRequest,
    tasks: inout [Worktree.ID: RefreshTask]
  ) {
    let worktreeID = request.worktreeID
    if let existing = tasks[worktreeID], existing.interval == request.interval, !request.forceReschedule {
      if request.immediate {
        if let event = request.makeEvent(worktreeID) {
          emit(event)
        }
      }
      return
    }
    tasks[worktreeID]?.task.cancel()
    if request.immediate {
      if let event = request.makeEvent(worktreeID) {
        emit(event)
      }
    }
    let sleep = self.sleep
    let task = Task { [weak self, sleep] in
      do {
        try await sleep(request.initialDelay)
      } catch {
        return
      }
      while !Task.isCancelled {
        await MainActor.run {
          guard let event = request.makeEvent(worktreeID) else {
            return
          }
          self?.emit(event)
        }
        do {
          try await sleep(request.interval)
        } catch {
          return
        }
      }
    }
    tasks[worktreeID] = RefreshTask(interval: request.interval, task: task)
  }

  nonisolated private static func defaultLineChangePhaseOffset(
    worktreeID: Worktree.ID,
    interval: Duration
  ) -> Duration {
    stablePhaseOffset(seed: worktreeID, interval: interval)
  }

  nonisolated private static func defaultPullRequestPhaseOffset(
    repository: RepositoryLocation,
    interval: Duration
  ) -> Duration {
    // PR refresh is now coalesced by PullRequestRefreshCoordinator, so emitting
    // every repo on the same tick maximises the chance of folding into a single
    // batched GraphQL query. The injectable parameter is kept so tests can still
    // stagger emits when they need to assert ordering.
    .zero
  }

  private static func defaultWorktreeFileEventMonitorFactory(
    worktree: Worktree,
    onEvent: @escaping @MainActor @Sendable () -> Void
  ) -> WorktreeFileEventMonitoring? {
    guard let rootURL = worktree.location.localURL else { return nil }
    return FSEventsWorktreeFileEventMonitor(rootURL: rootURL, onEvent: onEvent)
  }

  private static func defaultPlainRepositoryFileEventMonitorFactory(
    rootURL: URL,
    onEvent: @escaping @MainActor @Sendable () -> Void
  ) -> WorktreeFileEventMonitoring? {
    FSEventsWorktreeFileEventMonitor(rootURL: rootURL, onEvent: onEvent)
  }

  private static func defaultWorktreeHeadEventMonitorFactory(
    worktreeID _: Worktree.ID,
    headURL: URL,
    onEvent: @escaping @MainActor @Sendable (DispatchSource.FileSystemEvent) -> Void
  ) -> WorktreeHeadEventMonitoring? {
    DispatchSourceWorktreeHeadEventMonitor(headURL: headURL, onEvent: onEvent)
  }

  private static func defaultWorktreeRegistryMonitorFactory(
    repositoryRootURL: URL,
    onEvent: @escaping @MainActor @Sendable () -> Void
  ) -> WorktreeRegistryMonitoring? {
    GitWorktreeRegistryMonitor(repositoryRootURL: repositoryRootURL, onEvent: onEvent)
  }

  private static func defaultRemoteConfigMonitorFactory(
    repositoryRootURL: URL,
    onEvent: @escaping @MainActor @Sendable () -> Void
  ) -> RemoteConfigMonitoring? {
    GitRemoteConfigMonitor(repositoryRootURL: repositoryRootURL, onEvent: onEvent)
  }

  nonisolated private static func stablePhaseOffset(seed: String, interval: Duration) -> Duration {
    let intervalMilliseconds = durationMilliseconds(interval)
    guard intervalMilliseconds > 0 else {
      return .zero
    }
    let hash = stableHash(seed)
    return .milliseconds(Int64(hash % UInt64(intervalMilliseconds)))
  }

  nonisolated private static func durationMilliseconds(_ duration: Duration) -> Int64 {
    let components = duration.components
    let millisecondsFromSeconds = components.seconds * 1_000
    let millisecondsFromAttoseconds = Int64(components.attoseconds / 1_000_000_000_000_000)
    return millisecondsFromSeconds + millisecondsFromAttoseconds
  }

  nonisolated private static func stableHash(_ string: String) -> UInt64 {
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in string.utf8 {
      hash ^= UInt64(byte)
      hash &*= 1_099_511_628_211
    }
    return hash
  }

  private func emit(_ event: WorktreeInfoWatcherClient.Event) {
    if case .filesChanged(let worktreeID) = event,
      deferredLineChangeIDs.contains(worktreeID)
    {
      return
    }
    eventContinuation?.yield(event)
  }

  private func handlePullRequestRefreshOnSelection(
    repository: RepositoryLocation,
    worktreeID: Worktree.ID?
  ) {
    let lastWorktreeForRepo = lastSelectedWorktreeIDByRepo[repository]
    if lastWorktreeForRepo != worktreeID {
      cancelPullRequestSelectionCooldown(for: repository)
    }
    updatePullRequestSchedule(
      repository: repository,
      immediate: shouldImmediatelyRefreshPullRequests(repository: repository)
    )
    if let worktreeID {
      lastSelectedWorktreeIDByRepo[repository] = worktreeID
    }
  }

  private func cancelPullRequestSelectionCooldown(for repository: RepositoryLocation) {
    pullRequestSelectionCooldownTasksByRepo.removeValue(forKey: repository)?.task.cancel()
  }

  private func cancelAllPullRequestSelectionCooldownTasks() {
    for task in pullRequestSelectionCooldownTasksByRepo.values {
      task.task.cancel()
    }
    pullRequestSelectionCooldownTasksByRepo.removeAll()
  }

  private func shouldImmediatelyRefreshPullRequests(repository: RepositoryLocation) -> Bool {
    guard pullRequestSelectionCooldownTasksByRepo[repository] == nil else {
      return false
    }
    let cooldown = pullRequestSelectionRefreshCooldown
    let sleep = self.sleep
    let taskID = UUID()
    let task = Task { [weak self, sleep, taskID] in
      do {
        try await sleep(cooldown)
      } catch {
        return
      }
      await MainActor.run {
        guard
          let self,
          self.pullRequestSelectionCooldownTasksByRepo[repository]?.id == taskID
        else {
          return
        }
        self.pullRequestSelectionCooldownTasksByRepo.removeValue(forKey: repository)
      }
    }
    pullRequestSelectionCooldownTasksByRepo[repository] = PullRequestSelectionCooldownTask(
      id: taskID,
      task: task
    )
    return true
  }
}
