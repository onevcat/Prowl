import Clocks
import ConcurrencyExtras
import Foundation
import Testing

@testable import Prowl

@MainActor
struct WorktreeInfoWatcherManagerTests {
  @Test func emitsLineChangesImmediatelyOnInitialWorktreeLoad() async throws {
    let tempWorktree = try makeTempWorktree()
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600)
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees([tempWorktree.worktree]))

    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: tempWorktree.worktree.id) == 1)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: tempWorktree.tempRoot)
  }

  @Test func remoteWorktreesGetNoLocalMonitorsTimersOrEvents() async throws {
    let clock = TestClock()
    let localCalls = LockIsolated<[String]>([])
    let remote = RemoteRepositoryFixtures.gitRepository()
    let remoteWorktree = try #require(remote.worktrees.first)
    // Keep the normal refresh cadence. The clock must cross the 300 s safety
    // refresh, but the test only needs to observe a second pull request refresh.
    let manager = WorktreeInfoWatcherManager(
      lineChangePhaseOffset: { _, _ in .zero },
      pullRequestPhaseOffset: { _, _ in .zero },
      worktreeFileEventMonitorFactory: { _, _ in
        localCalls.withValue { $0.append("files") }
        return nil
      },
      worktreeHeadEventMonitorFactory: { _, _, _ in
        localCalls.withValue { $0.append("head") }
        return nil
      },
      worktreeRegistryMonitorFactory: { _, _ in
        localCalls.withValue { $0.append("registry") }
        return nil
      },
      remoteConfigMonitorFactory: { _, _ in
        localCalls.withValue { $0.append("config") }
        return nil
      },
      indexEntryCountProvider: { _ in
        localCalls.withValue { $0.append("index") }
        return nil
      },
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setWorktrees([remoteWorktree]))
    manager.handleCommand(.setSelectedWorktreeID(remoteWorktree.id))
    manager.handleCommand(.setOpenedWorktreeIDs([remoteWorktree.id]))
    manager.handleCommand(.refreshLineChanges)
    await drainAsyncEvents(120)

    #expect(localCalls.value.isEmpty)
    // The batched refresh carries a remote repository's line counts (B3f); its pull
    // requests follow the same cadence as a local repository's.
    #expect(collector.filesChangedCount(worktreeID: remoteWorktree.id) == 0)
    #expect(collector.pullRequestRefreshCount(repository: remote.location) >= 1)
    let refreshesBefore = collector.pullRequestRefreshCount(repository: remote.location)

    await clock.advance(by: .seconds(400))
    await drainAsyncEvents(120)
    #expect(localCalls.value.isEmpty)
    #expect(collector.filesChangedCount(worktreeID: remoteWorktree.id) == 0)
    #expect(collector.pullRequestRefreshCount(repository: remote.location) > refreshesBefore)

    manager.handleCommand(.stop)
    await task.value
  }

  /// A remote repository's pull requests count against the same request budget, so its
  /// worktree slows the unfocused sweep as a local one does (docs-ai 084 B3f).
  @Test func remoteWorktreesShareTheUnfocusedPullRequestBudget() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow"])
    let remote = RemoteRepositoryFixtures.gitRepository()
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .milliseconds(80),
      unfocusedIntervalPerWorktree: .milliseconds(100),
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setWorktrees(tempRepository.worktrees + remote.worktrees))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: tempRepository.tempRoot) == 1)

    // Two tracked worktrees at 100 ms each: the sweep runs every 200 ms.
    await clock.advance(by: .milliseconds(100))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: tempRepository.tempRoot) == 1)
    await clock.advance(by: .milliseconds(100))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: tempRepository.tempRoot) == 2)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

  @Test func worktreesAddedAfterInitialLoadRefreshLineChangesOnce() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow", "swift"])
    let firstWorktree = try #require(tempRepository.worktrees.first)
    let secondWorktree = try #require(tempRepository.worktrees.dropFirst().first)
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .milliseconds(80),
      unfocusedInterval: .milliseconds(80),
      lineChangePhaseOffset: { _, _ in .zero },
      pullRequestPhaseOffset: { _, _ in .zero },
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees([firstWorktree]))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: firstWorktree.id) == 1)

    manager.handleCommand(.setWorktrees([firstWorktree, secondWorktree]))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: secondWorktree.id) == 0)

    await clock.advance(by: .milliseconds(79))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: secondWorktree.id) == 0)

    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: secondWorktree.id) == 1)

    await clock.advance(by: .milliseconds(80))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: secondWorktree.id) == 1)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

  @Test func aWorktreeListUpdateRefreshesOnlyTheWorktreesThatChanged() async throws {
    let clock = TestClock()
    let shrinking = try makeTempRepository(worktreeNames: ["finch", "sparrow", "swift"])
    let other = try makeTempRepository(worktreeNames: ["robin", "wren"])
    defer {
      try? FileManager.default.removeItem(at: shrinking.tempRoot)
      try? FileManager.default.removeItem(at: other.tempRoot)
    }
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees(shrinking.worktrees + other.worktrees))
    // A batch delete sends one shorter list for each deleted worktree.
    manager.handleCommand(.setWorktrees(shrinking.worktrees.dropLast() + other.worktrees))
    manager.handleCommand(.setWorktrees(shrinking.worktrees.dropLast(2) + other.worktrees))
    await drainAsyncEvents(120)
    for worktree in shrinking.worktrees + other.worktrees {
      #expect(collector.filesChangedCount(worktreeID: worktree.id) == 1)
    }

    let robin = try #require(other.worktrees.first)
    let renamed = Worktree(
      id: robin.id,
      name: "renamed",
      detail: robin.detail,
      location: robin.location,
      repositoryLocation: robin.repositoryLocation
    )
    manager.handleCommand(
      .setWorktrees(shrinking.worktrees.dropLast(2) + [renamed] + other.worktrees.dropFirst()))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: robin.id) == 2)
    for worktree in shrinking.worktrees + other.worktrees.dropFirst() {
      #expect(collector.filesChangedCount(worktreeID: worktree.id) == 1)
    }

    manager.handleCommand(.stop)
    await task.value
  }

  @Test func buildsWorktreeLookupWithoutTrappingOnDuplicateID() async throws {
    let tempWorktree = try makeTempWorktree()
    let duplicate = Worktree(
      id: tempWorktree.worktree.id,
      name: "eagle-duplicate",
      detail: "duplicate",
      workingDirectory: tempWorktree.worktree.localURL!,
      repositoryRootURL: tempWorktree.worktree.repositoryLocalURL!
    )
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600)
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees([tempWorktree.worktree, duplicate]))

    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: tempWorktree.worktree.id) == 1)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: tempWorktree.tempRoot)
  }

  @Test func staggersDeferredLineChangesAcrossWorktrees() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow", "swift", "eagle"])
    let firstWorktree = try #require(tempRepository.worktrees.first)
    let secondWorktree = try #require(tempRepository.worktrees.dropFirst().first)
    let thirdWorktree = try #require(tempRepository.worktrees.dropFirst(2).first)
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .milliseconds(80),
      unfocusedInterval: .milliseconds(80),
      lineChangePhaseOffset: { worktreeID, _ in
        switch worktreeID {
        case secondWorktree.id:
          return .milliseconds(10)
        case thirdWorktree.id:
          return .milliseconds(40)
        default:
          return .zero
        }
      },
      pullRequestPhaseOffset: { _, _ in .zero },
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees([firstWorktree]))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: firstWorktree.id) == 1)

    manager.handleCommand(.setWorktrees([firstWorktree, secondWorktree, thirdWorktree]))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: secondWorktree.id) == 0)
    #expect(collector.filesChangedCount(worktreeID: thirdWorktree.id) == 0)

    await clock.advance(by: .milliseconds(89))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: secondWorktree.id) == 0)
    #expect(collector.filesChangedCount(worktreeID: thirdWorktree.id) == 0)

    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: secondWorktree.id) == 1)
    #expect(collector.filesChangedCount(worktreeID: thirdWorktree.id) == 0)

    await clock.advance(by: .milliseconds(29))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: thirdWorktree.id) == 0)

    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: thirdWorktree.id) == 1)

    await clock.advance(by: .milliseconds(120))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: secondWorktree.id) == 1)
    #expect(collector.filesChangedCount(worktreeID: thirdWorktree.id) == 1)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

  @Test func activeWorktreeRefreshesLineChangesAfterFileEventDebounce() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow", "swift"])
    let activeWorktree = try #require(tempRepository.worktrees.first)
    let inactiveWorktree = try #require(tempRepository.worktrees.dropFirst().first)
    let monitorStore = TestWorktreeFileEventMonitorStore()
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      defaultLineChangesTiming: .init(filesChangedDebounce: .seconds(3_600), eventDebounce: .milliseconds(80)),
      lineChangesSafetyRefreshInterval: .seconds(3_600),
      lineChangePhaseOffset: { _, _ in .zero },
      pullRequestPhaseOffset: { _, _ in .zero },
      worktreeFileEventMonitorFactory: monitorStore.makeMonitor,
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees([activeWorktree, inactiveWorktree]))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: activeWorktree.id) == 1)
    #expect(collector.filesChangedCount(worktreeID: inactiveWorktree.id) == 1)
    #expect(monitorStore.monitor(for: activeWorktree.id) == nil)
    #expect(monitorStore.monitor(for: inactiveWorktree.id) == nil)

    manager.handleCommand(.setOpenedWorktreeIDs([activeWorktree.id]))
    let monitor = try #require(monitorStore.monitor(for: activeWorktree.id))
    #expect(monitorStore.monitor(for: inactiveWorktree.id) == nil)

    monitor.emit()
    await clock.advance(by: .milliseconds(79))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: activeWorktree.id) == 1)

    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: activeWorktree.id) == 2)
    #expect(collector.filesChangedCount(worktreeID: inactiveWorktree.id) == 1)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

  @Test func activeWorktreeUsesSlowSafetyLineChangesRefresh() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow"])
    let worktree = try #require(tempRepository.worktrees.first)
    let monitorStore = TestWorktreeFileEventMonitorStore()
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      lineChangesSafetyRefreshInterval: .milliseconds(80),
      lineChangePhaseOffset: { _, _ in .zero },
      pullRequestPhaseOffset: { _, _ in .zero },
      worktreeFileEventMonitorFactory: monitorStore.makeMonitor,
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees([worktree]))
    manager.handleCommand(.setOpenedWorktreeIDs([worktree.id]))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: worktree.id) == 1)

    await clock.advance(by: .milliseconds(79))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: worktree.id) == 1)

    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: worktree.id) == 2)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

  @Test func repositoryRegistryEventRefreshesWorktreesAfterDebounce() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow"])
    let registryMonitorStore = TestWorktreeRegistryMonitorStore()
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      repositoryWorktreesEventDebounceInterval: .milliseconds(80),
      lineChangePhaseOffset: { _, _ in .zero },
      pullRequestPhaseOffset: { _, _ in .zero },
      worktreeRegistryMonitorFactory: registryMonitorStore.makeMonitor,
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees(tempRepository.worktrees))
    await drainAsyncEvents(120)
    #expect(collector.repositoryWorktreesChangedCount(repositoryRootURL: tempRepository.tempRoot) == 0)

    let monitor = try #require(registryMonitorStore.monitor(for: tempRepository.tempRoot))
    monitor.emit()
    await clock.advance(by: .milliseconds(79))
    await drainAsyncEvents(120)
    #expect(collector.repositoryWorktreesChangedCount(repositoryRootURL: tempRepository.tempRoot) == 0)

    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.repositoryWorktreesChangedCount(repositoryRootURL: tempRepository.tempRoot) == 1)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

  @Test func repositoryRemoteConfigEventEmitsChangedEventAfterDebounce() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow"])
    let remoteConfigMonitorStore = TestRemoteConfigMonitorStore()
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      remoteConfigEventDebounceInterval: .milliseconds(80),
      lineChangePhaseOffset: { _, _ in .zero },
      pullRequestPhaseOffset: { _, _ in .zero },
      remoteConfigMonitorFactory: remoteConfigMonitorStore.makeMonitor,
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setWorktrees(tempRepository.worktrees))
    await drainAsyncEvents(120)
    #expect(collector.repositoryRemoteConfigurationChangedCount(repositoryRootURL: tempRepository.tempRoot) == 0)

    let monitor = try #require(remoteConfigMonitorStore.monitor(for: tempRepository.tempRoot))
    monitor.emit()
    await clock.advance(by: .milliseconds(79))
    await drainAsyncEvents(120)
    #expect(collector.repositoryRemoteConfigurationChangedCount(repositoryRootURL: tempRepository.tempRoot) == 0)

    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.repositoryRemoteConfigurationChangedCount(repositoryRootURL: tempRepository.tempRoot) == 1)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

  @Test func removedRepositoryCancelsRegistryMonitor() async throws {
    let firstRepository = try makeTempRepository(worktreeNames: ["sparrow"])
    let secondRepository = try makeTempRepository(worktreeNames: ["swift"])
    let registryMonitorStore = TestWorktreeRegistryMonitorStore()
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      worktreeRegistryMonitorFactory: registryMonitorStore.makeMonitor
    )
    let (_, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees(firstRepository.worktrees + secondRepository.worktrees))
    await drainAsyncEvents(120)
    let removedMonitor = try #require(registryMonitorStore.monitor(for: firstRepository.tempRoot))
    #expect(!removedMonitor.isCanceled)

    manager.handleCommand(.setWorktrees(secondRepository.worktrees))
    await drainAsyncEvents(120)
    #expect(removedMonitor.isCanceled)
    #expect(registryMonitorStore.monitor(for: secondRepository.tempRoot)?.isCanceled == false)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: firstRepository.tempRoot)
    try FileManager.default.removeItem(at: secondRepository.tempRoot)
  }

  @Test func staggersPeriodicPullRequestRefreshAcrossRepositories() async throws {
    let clock = TestClock()
    let firstRepository = try makeTempRepository(worktreeNames: ["sparrow"])
    let secondRepository = try makeTempRepository(worktreeNames: ["swift"])
    let firstWorktree = try #require(firstRepository.worktrees.first)
    let secondWorktree = try #require(secondRepository.worktrees.first)
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .milliseconds(80),
      unfocusedInterval: .milliseconds(80),
      unfocusedIntervalPerWorktree: .zero,
      lineChangePhaseOffset: { _, _ in .zero },
      pullRequestPhaseOffset: { repository, _ in
        switch repository {
        case .local(firstRepository.tempRoot):
          return .milliseconds(10)
        case .local(secondRepository.tempRoot):
          return .milliseconds(40)
        default:
          return .zero
        }
      },
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setWorktrees([firstWorktree, secondWorktree]))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: firstRepository.tempRoot) == 1)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: secondRepository.tempRoot) == 1)

    await clock.advance(by: .milliseconds(89))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: firstRepository.tempRoot) == 1)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: secondRepository.tempRoot) == 1)

    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: firstRepository.tempRoot) == 2)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: secondRepository.tempRoot) == 1)

    await clock.advance(by: .milliseconds(29))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: secondRepository.tempRoot) == 1)

    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: secondRepository.tempRoot) == 2)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: firstRepository.tempRoot)
    try FileManager.default.removeItem(at: secondRepository.tempRoot)
  }

  @Test func addingAWorktreeRefreshesOnlyItsRepository() async throws {
    let clock = TestClock()
    let changedRepository = try makeTempRepository(worktreeNames: ["sparrow", "swift"])
    let otherRepository = try makeTempRepository(worktreeNames: ["finch"])
    let firstWorktree = try #require(changedRepository.worktrees.first)
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setWorktrees([firstWorktree] + otherRepository.worktrees))
    await drainAsyncEvents()
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: changedRepository.tempRoot) == 1)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: otherRepository.tempRoot) == 1)

    manager.handleCommand(.setWorktrees(changedRepository.worktrees + otherRepository.worktrees))
    await drainAsyncEvents()
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: changedRepository.tempRoot) == 2)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: otherRepository.tempRoot) == 1)

    // An unchanged worktree set refreshes nothing.
    manager.handleCommand(.setWorktrees(changedRepository.worktrees + otherRepository.worktrees))
    await drainAsyncEvents()
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: changedRepository.tempRoot) == 2)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: otherRepository.tempRoot) == 1)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: changedRepository.tempRoot)
    try FileManager.default.removeItem(at: otherRepository.tempRoot)
  }

  @Test func backgroundRefreshSlowsWithTheNumberOfWorktrees() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow", "swift", "finch"])
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .milliseconds(80),
      unfocusedIntervalPerWorktree: .milliseconds(100),
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setWorktrees(tempRepository.worktrees))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: tempRepository.tempRoot) == 1)

    // Three worktrees at 100 ms each: the sweep runs every 300 ms, not every 80 ms.
    await clock.advance(by: .milliseconds(299))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: tempRepository.tempRoot) == 1)

    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: tempRepository.tempRoot) == 2)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

  @Test func worktreeAddedElsewhereDoesNotPostponeAnUnchangedRepository() async throws {
    let clock = TestClock()
    let steadyRepository = try makeTempRepository(worktreeNames: ["sparrow"])
    let growingRepository = try makeTempRepository(worktreeNames: ["finch"])
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .milliseconds(50),
      unfocusedIntervalPerWorktree: .milliseconds(100),
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setWorktrees(steadyRepository.worktrees))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: steadyRepository.tempRoot) == 1)

    // A second worktree elsewhere raises the sweep interval from 100 ms to 200 ms; the steady
    // repository's refresh that was already due at 100 ms still runs then.
    await clock.advance(by: .milliseconds(60))
    manager.handleCommand(.setWorktrees(steadyRepository.worktrees + growingRepository.worktrees))
    await drainAsyncEvents(120)
    await clock.advance(by: .milliseconds(40))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: steadyRepository.tempRoot) == 2)

    // After that refresh, the new interval applies.
    await clock.advance(by: .milliseconds(199))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: steadyRepository.tempRoot) == 2)
    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: steadyRepository.tempRoot) == 3)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: steadyRepository.tempRoot)
    try FileManager.default.removeItem(at: growingRepository.tempRoot)
  }

  @Test func removingWorktreesElsewhereBringsAnUnchangedRepositoryForward() async throws {
    let clock = TestClock()
    let steadyRepository = try makeTempRepository(worktreeNames: ["sparrow"])
    let shrinkingRepository = try makeTempRepository(worktreeNames: ["finch", "wren"])
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .milliseconds(50),
      unfocusedIntervalPerWorktree: .milliseconds(100),
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    // Three worktrees: the sweep runs every 300 ms.
    manager.handleCommand(.setWorktrees(steadyRepository.worktrees + shrinkingRepository.worktrees))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: steadyRepository.tempRoot) == 1)

    // Down to one worktree at 40 ms: the steady repository's refresh moves from 300 ms to 100 ms.
    await clock.advance(by: .milliseconds(40))
    manager.handleCommand(.setWorktrees(steadyRepository.worktrees))
    await drainAsyncEvents(120)
    await clock.advance(by: .milliseconds(59))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: steadyRepository.tempRoot) == 1)
    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.pullRequestRefreshCount(repositoryRootURL: steadyRepository.tempRoot) == 2)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: steadyRepository.tempRoot)
    try FileManager.default.removeItem(at: shrinkingRepository.tempRoot)
  }

  @Test func selectionRefreshUsesCooldownWithinRepository() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow", "swift"])
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      pullRequestSelectionRefreshCooldown: .milliseconds(500),
      clock: clock
    )
    let refreshCount = makeSelectionRefreshCounter(manager, repositoryRootURL: tempRepository.tempRoot)

    manager.handleCommand(.setWorktrees(tempRepository.worktrees))
    let baselineCount = await refreshCount()
    #expect(baselineCount == 1)
    let firstWorktree = try #require(tempRepository.worktrees.first)
    let secondWorktree = try #require(tempRepository.worktrees.dropFirst().first)

    await clock.advance(by: .milliseconds(500))

    // Selecting first worktree triggers immediate refresh.
    manager.handleCommand(.setSelectedWorktreeID(firstWorktree.id))
    let afterFirstSelection = await refreshCount()
    #expect(afterFirstSelection == baselineCount + 1)

    // Switching to a different worktree cancels cooldown and triggers immediate refresh.
    manager.handleCommand(.setSelectedWorktreeID(secondWorktree.id))
    let afterSwitch = await refreshCount()
    #expect(afterSwitch == baselineCount + 2)

    // Switching back to first worktree also triggers immediate refresh (different worktree).
    manager.handleCommand(.setSelectedWorktreeID(firstWorktree.id))
    let afterSwitchBack = await refreshCount()
    #expect(afterSwitchBack == baselineCount + 3)

    manager.handleCommand(.stop)
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

  @Test func reselectingSameWorktreeRespectsCooldown() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow", "swift"])
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      pullRequestSelectionRefreshCooldown: .milliseconds(500),
      clock: clock
    )
    let refreshCount = makeSelectionRefreshCounter(manager, repositoryRootURL: tempRepository.tempRoot)

    manager.handleCommand(.setWorktrees(tempRepository.worktrees))
    let baselineCount = await refreshCount()
    #expect(baselineCount == 1)
    let firstWorktree = try #require(tempRepository.worktrees.first)

    await clock.advance(by: .milliseconds(500))

    // Selecting worktree triggers immediate refresh and starts cooldown.
    manager.handleCommand(.setSelectedWorktreeID(firstWorktree.id))
    let afterFirstSelection = await refreshCount()
    #expect(afterFirstSelection == baselineCount + 1)

    // Deselect then re-select the same worktree within cooldown — should NOT refresh.
    manager.handleCommand(.setSelectedWorktreeID(nil))
    manager.handleCommand(.setSelectedWorktreeID(firstWorktree.id))
    let insideCooldown = await refreshCount()
    #expect(insideCooldown == baselineCount + 1)

    // After cooldown expires, re-selecting the same worktree should refresh.
    await clock.advance(by: .milliseconds(500))
    manager.handleCommand(.setSelectedWorktreeID(nil))
    manager.handleCommand(.setSelectedWorktreeID(firstWorktree.id))
    let afterCooldown = await refreshCount()
    #expect(afterCooldown == baselineCount + 2)

    manager.handleCommand(.stop)
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

  @Test func lineChangesTimingTierSelectsCorrectTier() {
    let small = WorktreeInfoWatcherManager.LineChangesTiming.tier(forIndexEntryCount: 500)
    #expect(small == .small)

    let smallBoundary = WorktreeInfoWatcherManager.LineChangesTiming.tier(forIndexEntryCount: 4_999)
    #expect(smallBoundary == .small)

    let medium = WorktreeInfoWatcherManager.LineChangesTiming.tier(forIndexEntryCount: 5_000)
    #expect(medium == .medium)

    let mediumBoundary = WorktreeInfoWatcherManager.LineChangesTiming.tier(forIndexEntryCount: 19_999)
    #expect(mediumBoundary == .medium)

    let large = WorktreeInfoWatcherManager.LineChangesTiming.tier(forIndexEntryCount: 20_000)
    #expect(large == .large)

    let veryLarge = WorktreeInfoWatcherManager.LineChangesTiming.tier(forIndexEntryCount: 100_000)
    #expect(veryLarge == .large)
  }

  @Test func largeRepoUsesLongerEventDebounce() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow"])
    let worktree = try #require(tempRepository.worktrees.first)
    let monitorStore = TestWorktreeFileEventMonitorStore()
    let largeTiming = WorktreeInfoWatcherManager.LineChangesTiming.large
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      defaultLineChangesTiming: largeTiming,
      lineChangesSafetyRefreshInterval: .seconds(3_600),
      lineChangePhaseOffset: { _, _ in .zero },
      pullRequestPhaseOffset: { _, _ in .zero },
      worktreeFileEventMonitorFactory: monitorStore.makeMonitor,
      indexEntryCountProvider: { _ in nil },
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees([worktree]))
    manager.handleCommand(.setOpenedWorktreeIDs([worktree.id]))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: worktree.id) == 1)

    manager.handleCommand(.refreshLineChanges)
    let monitor = try #require(monitorStore.monitor(for: worktree.id))
    monitor.emit()

    await clock.advance(by: largeTiming.eventDebounce - .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: worktree.id) == 1)

    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: worktree.id) == 2)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

  @Test func plainRepositoryMonitorFailuresDoNotSkipRemainingRoots() {
    let roots = (0..<3).map { index in
      URL(fileURLWithPath: "/tmp/plain-repository-\(index)", isDirectory: true)
    }
    let monitorStore = TestPlainRepositoryFileEventMonitorStore(failedRoots: Set(roots))
    let manager = WorktreeInfoWatcherManager(
      plainRepositoryFileEventMonitorFactory: monitorStore.makeMonitor
    )

    manager.handleCommand(.setPlainRepositoryRoots(roots))

    #expect(Set(monitorStore.attemptedRoots) == Set(roots.map(\.standardizedFileURL)))
    manager.handleCommand(.stop)
  }

  @Test func plainRepositoryMonitorsTrackRootChangesAndStop() throws {
    let firstRoot = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let secondRoot = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let monitorStore = TestPlainRepositoryFileEventMonitorStore()
    let manager = WorktreeInfoWatcherManager(
      plainRepositoryFileEventMonitorFactory: monitorStore.makeMonitor
    )

    manager.handleCommand(.setPlainRepositoryRoots([firstRoot, secondRoot]))
    let firstMonitor = try #require(monitorStore.monitor(for: firstRoot))
    let secondMonitor = try #require(monitorStore.monitor(for: secondRoot))

    manager.handleCommand(.setPlainRepositoryRoots([secondRoot]))
    #expect(firstMonitor.isCanceled)
    #expect(!secondMonitor.isCanceled)

    manager.handleCommand(.stop)
    #expect(secondMonitor.isCanceled)
  }

  @Test func plainRepositoryGitEventEmitsOnceUntilDotGitDisappears() async throws {
    let clock = TestClock()
    let root = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let dotGitURL = root.appending(path: ".git", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: dotGitURL, withIntermediateDirectories: true)
    let monitorStore = TestPlainRepositoryFileEventMonitorStore()
    let manager = WorktreeInfoWatcherManager(
      plainRepositoryFileEventMonitorFactory: monitorStore.makeMonitor,
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setPlainRepositoryRoots([root]))
    let monitor = try #require(monitorStore.monitor(for: root))

    monitor.emit()
    await drainAsyncEvents()
    await clock.advance(by: .seconds(1))
    await drainAsyncEvents(120)
    #expect(collector.plainRepositoryGitEventCount(rootURL: root) == 1)

    monitor.emit()
    await drainAsyncEvents()
    await clock.advance(by: .seconds(1))
    await drainAsyncEvents(120)
    #expect(collector.plainRepositoryGitEventCount(rootURL: root) == 1)

    try FileManager.default.removeItem(at: dotGitURL)
    monitor.emit()
    await drainAsyncEvents()
    await clock.advance(by: .seconds(1))
    await drainAsyncEvents(120)
    #expect(collector.plainRepositoryGitEventCount(rootURL: root) == 1)

    try FileManager.default.createDirectory(at: dotGitURL, withIntermediateDirectories: true)
    monitor.emit()
    await drainAsyncEvents()
    await clock.advance(by: .seconds(1))
    await drainAsyncEvents(120)
    #expect(collector.plainRepositoryGitEventCount(rootURL: root) == 2)

    manager.handleCommand(.stop)
    await task.value
  }

  @Test func adaptiveTimingResolvesFromIndexEntryCount() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow"])
    let worktree = try #require(tempRepository.worktrees.first)
    let monitorStore = TestWorktreeFileEventMonitorStore()
    let mediumTiming = WorktreeInfoWatcherManager.LineChangesTiming.medium
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      lineChangesSafetyRefreshInterval: .seconds(3_600),
      lineChangePhaseOffset: { _, _ in .zero },
      pullRequestPhaseOffset: { _, _ in .zero },
      worktreeFileEventMonitorFactory: monitorStore.makeMonitor,
      indexEntryCountProvider: { _ in 10_000 },
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees([worktree]))
    manager.handleCommand(.setOpenedWorktreeIDs([worktree.id]))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: worktree.id) == 1)

    let monitor = try #require(monitorStore.monitor(for: worktree.id))
    monitor.emit()

    await clock.advance(by: mediumTiming.eventDebounce - .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: worktree.id) == 1)

    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: worktree.id) == 2)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

  @Test func refreshLineChangesUpdatesHeadAndFileEventTiming() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow"])
    defer { try? FileManager.default.removeItem(at: tempRepository.tempRoot) }
    let worktree = try #require(tempRepository.worktrees.first)
    let root = tempRepository.tempRoot.standardizedFileURL
    let fileMonitorStore = TestWorktreeFileEventMonitorStore()
    let headMonitorStore = TestWorktreeHeadEventMonitorStore()
    let count = LockIsolated<Int?>(4_999)
    let reads = LockIsolated(0)
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      lineChangesSafetyRefreshInterval: .seconds(3_600),
      // The foreground refresh must not fire while a test waits for the reread.
      lineChangePhaseOffset: { _, interval in interval },
      worktreeFileEventMonitorFactory: fileMonitorStore.makeMonitor,
      worktreeHeadEventMonitorFactory: headMonitorStore.makeMonitor,
      indexEntryCountProvider: { _ in
        reads.withValue { $0 += 1 }
        return count.value
      },
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())
    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees([worktree]))
    manager.handleCommand(.setOpenedWorktreeIDs([worktree.id]))
    await drainAsyncEvents(120)
    let fileMonitor = try #require(fileMonitorStore.monitor(for: worktree.id))
    let headMonitor = try #require(headMonitorStore.monitor(for: worktree.id))
    let refreshes: [(Int?, WorktreeInfoWatcherManager.LineChangesTiming)] = [
      (5_000, .medium),
      (20_000, .large),
      (nil, .large),
      (4_999, .small),
    ]
    var expectedEvents = 1
    #expect(collector.filesChangedCount(worktreeID: worktree.id) == expectedEvents)

    for (entryCount, timing) in refreshes {
      count.withValue { $0 = entryCount }
      let readsBefore = reads.value
      manager.handleCommand(.refreshLineChanges)
      await waitUntil { reads.value > readsBefore && manager.repositoryLineChangesTimings[root] == timing }
      await drainAsyncEvents(120)
      fileMonitor.emit()
      await clock.advance(by: timing.eventDebounce - .milliseconds(1))
      await drainAsyncEvents(120)
      #expect(collector.filesChangedCount(worktreeID: worktree.id) == expectedEvents)
      await clock.advance(by: .milliseconds(1))
      await drainAsyncEvents(120)
      expectedEvents += 1
      #expect(collector.filesChangedCount(worktreeID: worktree.id) == expectedEvents)

      headMonitor.emit(.write)
      await clock.advance(by: timing.filesChangedDebounce - .milliseconds(1))
      await drainAsyncEvents(120)
      #expect(collector.filesChangedCount(worktreeID: worktree.id) == expectedEvents)
      await clock.advance(by: .milliseconds(1))
      await drainAsyncEvents(120)
      expectedEvents += 1
      #expect(collector.filesChangedCount(worktreeID: worktree.id) == expectedEvents)
    }

    manager.handleCommand(.stop)
    await task.value
  }

  @Test func refreshLineChangesRereadsOnlyCurrentLocalRoots() async throws {
    let first = try makeTempRepository(worktreeNames: ["sparrow", "swift"])
    let second = try makeTempRepository(worktreeNames: ["finch"])
    defer {
      try? FileManager.default.removeItem(at: first.tempRoot)
      try? FileManager.default.removeItem(at: second.tempRoot)
    }
    let remote = RemoteRepositoryFixtures.gitRepository()
    let reads = LockIsolated<[URL]>([])
    let manager = WorktreeInfoWatcherManager(
      indexEntryCountProvider: { root in
        reads.withValue { $0.append(root) }
        return 4_999
      }, clock: TestClock()
    )
    defer { manager.handleCommand(.stop) }
    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    let worktrees = first.worktrees + second.worktrees + remote.worktrees
    let roots = Set([first.tempRoot, second.tempRoot].map(\.standardizedFileURL))
    manager.handleCommand(.setWorktrees(worktrees))
    #expect(reads.value.count == 2)
    #expect(Set(reads.value) == roots)
    reads.withValue { $0.removeAll() }

    manager.handleCommand(.setWorktrees(worktrees))
    #expect(reads.value.isEmpty)
    manager.handleCommand(.refreshLineChanges)
    await waitUntil { reads.value.count == 2 }
    #expect(Set(reads.value) == roots)
    reads.withValue { $0.removeAll() }

    manager.handleCommand(.setWorktrees(second.worktrees + remote.worktrees))
    manager.handleCommand(.refreshLineChanges)
    await waitUntil { !reads.value.isEmpty }
    #expect(reads.value == [second.tempRoot.standardizedFileURL])
    reads.withValue { $0.removeAll() }

    manager.handleCommand(.setWorktrees(Array(remote.worktrees)))
    manager.handleCommand(.refreshLineChanges)
    #expect(reads.value.isEmpty)
    manager.handleCommand(.setWorktrees(first.worktrees))
    #expect(reads.value == [first.tempRoot.standardizedFileURL])
  }

  @Test func refreshLineChangesReadsIndexOffTheMainThread() async throws {
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow"])
    defer { try? FileManager.default.removeItem(at: tempRepository.tempRoot) }
    let root = tempRepository.tempRoot.standardizedFileURL
    let suspendsRead = LockIsolated(false)
    let readOnMainThread = LockIsolated<Bool?>(nil)
    let gate = DispatchSemaphore(value: 0)
    let manager = WorktreeInfoWatcherManager(
      indexEntryCountProvider: { _ in
        guard suspendsRead.value else { return 4_999 }
        readOnMainThread.setValue(Thread.isMainThread)
        // Blocking the main thread would hang the test instead of failing it.
        if !Thread.isMainThread {
          gate.wait()
        }
        return 20_000
      }, clock: TestClock()
    )
    defer { manager.handleCommand(.stop) }
    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees(tempRepository.worktrees))
    #expect(manager.repositoryLineChangesTimings[root] == .small)

    suspendsRead.setValue(true)
    manager.handleCommand(.refreshLineChanges)
    #expect(manager.repositoryLineChangesTimings[root] == .small)
    await waitUntil { readOnMainThread.value != nil }
    #expect(readOnMainThread.value == false)
    #expect(manager.repositoryLineChangesTimings[root] == .small)

    gate.signal()
    await waitUntil { manager.repositoryLineChangesTimings[root] == .large }
  }

  @Test func refreshLineChangesIgnoresRootsRemovedDuringRead() async throws {
    let first = try makeTempRepository(worktreeNames: ["sparrow"])
    let second = try makeTempRepository(worktreeNames: ["finch"])
    defer {
      try? FileManager.default.removeItem(at: first.tempRoot)
      try? FileManager.default.removeItem(at: second.tempRoot)
    }
    let firstRoot = first.tempRoot.standardizedFileURL
    let secondRoot = second.tempRoot.standardizedFileURL
    let suspendsRead = LockIsolated(false)
    let suspendedReads = LockIsolated(0)
    let gate = DispatchSemaphore(value: 0)
    let manager = WorktreeInfoWatcherManager(
      indexEntryCountProvider: { _ in
        guard suspendsRead.value, !Thread.isMainThread else { return 4_999 }
        suspendedReads.withValue { $0 += 1 }
        gate.wait()
        return 20_000
      }, clock: TestClock()
    )
    defer { manager.handleCommand(.stop) }
    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees(first.worktrees + second.worktrees))
    #expect(manager.repositoryLineChangesTimings[firstRoot] == .small)
    #expect(manager.repositoryLineChangesTimings[secondRoot] == .small)

    suspendsRead.setValue(true)
    manager.handleCommand(.refreshLineChanges)
    await waitUntil { suspendedReads.value == 1 }
    manager.handleCommand(.setWorktrees(second.worktrees))
    #expect(manager.repositoryLineChangesTimings[firstRoot] == nil)

    gate.signal()
    await waitUntil { suspendedReads.value == 2 }
    gate.signal()
    await waitUntil { manager.repositoryLineChangesTimings[secondRoot] == .large }
    #expect(manager.repositoryLineChangesTimings[firstRoot] == nil)
  }

  @Test func canceledSelectionCooldownDoesNotClearReplacementCooldown() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow", "swift"])
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      pullRequestSelectionRefreshCooldown: .milliseconds(500),
      clock: clock
    )
    let refreshCount = makeSelectionRefreshCounter(manager, repositoryRootURL: tempRepository.tempRoot)

    manager.handleCommand(.setWorktrees(tempRepository.worktrees))
    let baselineCount = await refreshCount()
    #expect(baselineCount == 1)

    let firstWorktree = try #require(tempRepository.worktrees.first)
    let secondWorktree = try #require(tempRepository.worktrees.dropFirst().first)

    manager.handleCommand(.setSelectedWorktreeID(firstWorktree.id))
    let afterFirstSelectionCount = await refreshCount()
    #expect(afterFirstSelectionCount == baselineCount + 1)

    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setPullRequestTrackingEnabled(true))
    manager.handleCommand(.setSelectedWorktreeID(secondWorktree.id))
    let afterReplacementCooldownCount = await refreshCount()
    #expect(afterReplacementCooldownCount == afterFirstSelectionCount + 2)

    // Switching back to first worktree triggers refresh (different worktree).
    manager.handleCommand(.setSelectedWorktreeID(firstWorktree.id))
    let afterSwitchBack = await refreshCount()
    #expect(afterSwitchBack == afterReplacementCooldownCount + 1)

    manager.handleCommand(.stop)
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

  @Test func deferredWorktreeEmitsFilesChangedOnSelection() async throws {
    // Regression test: worktrees added after initial load go into deferredLineChangeIDs,
    // which previously blocked all .filesChanged events until the 5-minute safety refresh.
    // After the fix, selecting a deferred worktree calls emitLineChangesChanged which
    // clears the deferred flag and immediately emits .filesChanged.
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow", "swift"])
    let firstWorktree = try #require(tempRepository.worktrees.first)
    let secondWorktree = try #require(tempRepository.worktrees.dropFirst().first)
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      lineChangePhaseOffset: { _, _ in .zero },
      pullRequestPhaseOffset: { _, _ in .zero },
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    // Load only the first worktree initially — second will be deferred when added.
    manager.handleCommand(.setWorktrees([firstWorktree]))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: firstWorktree.id) == 1)

    // Add second worktree — it goes into deferredLineChangeIDs, no filesChanged yet.
    manager.handleCommand(.setWorktrees([firstWorktree, secondWorktree]))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: secondWorktree.id) == 0)

    // Selecting the deferred worktree clears the deferred flag and emits immediately.
    manager.handleCommand(.setSelectedWorktreeID(secondWorktree.id))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: secondWorktree.id) == 1)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

  @Test func headWatcherEventClearsDeferredLineChangesAfterFilesChangedDebounce() async throws {
    let clock = TestClock()
    let tempRepository = try makeTempRepository(worktreeNames: ["sparrow", "swift"])
    let firstWorktree = try #require(tempRepository.worktrees.first)
    let secondWorktree = try #require(tempRepository.worktrees.dropFirst().first)
    let headMonitorStore = TestWorktreeHeadEventMonitorStore()
    let manager = WorktreeInfoWatcherManager(
      focusedInterval: .seconds(3_600),
      unfocusedInterval: .seconds(3_600),
      defaultLineChangesTiming: .init(filesChangedDebounce: .milliseconds(80), eventDebounce: .seconds(3_600)),
      lineChangePhaseOffset: { _, _ in .zero },
      pullRequestPhaseOffset: { _, _ in .zero },
      worktreeHeadEventMonitorFactory: headMonitorStore.makeMonitor,
      clock: clock
    )
    let (collector, task) = startCollecting(manager.eventStream())

    manager.handleCommand(.setPullRequestTrackingEnabled(false))
    manager.handleCommand(.setWorktrees([firstWorktree]))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: firstWorktree.id) == 1)

    manager.handleCommand(.setWorktrees([firstWorktree, secondWorktree]))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: secondWorktree.id) == 0)

    let monitor = try #require(headMonitorStore.monitor(for: secondWorktree.id))
    monitor.emit(.write)
    await drainAsyncEvents(120)

    await clock.advance(by: .milliseconds(79))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: secondWorktree.id) == 0)

    await clock.advance(by: .milliseconds(1))
    await drainAsyncEvents(120)
    #expect(collector.filesChangedCount(worktreeID: secondWorktree.id) == 1)

    manager.handleCommand(.stop)
    await task.value
    try FileManager.default.removeItem(at: tempRepository.tempRoot)
  }

}

// Selection commands emit synchronously. A new subscription finishes the
// previous stream. Count all buffered events up to that boundary, including
// duplicates, without racing a separate collector task.
@MainActor
private func makeSelectionRefreshCounter(
  _ manager: WorktreeInfoWatcherManager, repositoryRootURL: URL
) -> @MainActor () async -> Int {
  var stream = manager.eventStream()
  let collector = EventCollector()
  return {
    let pending = stream
    stream = manager.eventStream()
    for await event in pending {
      collector.append(event)
    }
    return collector.pullRequestRefreshCount(repositoryRootURL: repositoryRootURL)
  }
}

@MainActor
final class EventCollector {
  private var events: [WorktreeInfoWatcherClient.Event] = []

  func append(_ event: WorktreeInfoWatcherClient.Event) {
    events.append(event)
  }

  func filesChangedCount(worktreeID: Worktree.ID) -> Int {
    events.reduce(into: 0) { result, event in
      if case .filesChanged(let id) = event, id == worktreeID {
        result += 1
      }
    }
  }

  func pullRequestRefreshCount(repository expected: RepositoryLocation) -> Int {
    events.reduce(into: 0) { result, event in
      if case .repositoryPullRequestRefresh(let repository, _) = event, repository == expected {
        result += 1
      }
    }
  }

  func pullRequestRefreshCount(repositoryRootURL: URL) -> Int {
    events.reduce(into: 0) { result, event in
      if case .repositoryPullRequestRefresh(let repository, _) = event, repository.localURL == repositoryRootURL {
        result += 1
      }
    }
  }

  func repositoryWorktreesChangedCount(repositoryRootURL: URL) -> Int {
    let expectedURL = repositoryRootURL.standardizedFileURL
    return events.reduce(into: 0) { result, event in
      if case .repositoryWorktreesChanged(let repository) = event,
        repository.localURL?.standardizedFileURL == expectedURL
      {
        result += 1
      }
    }
  }

  func repositoryRemoteConfigurationChangedCount(repositoryRootURL: URL) -> Int {
    let expectedURL = repositoryRootURL.standardizedFileURL
    return events.reduce(into: 0) { result, event in
      if case .repositoryRemoteConfigurationChanged(let repository) = event,
        repository.localURL?.standardizedFileURL == expectedURL
      {
        result += 1
      }
    }
  }

  func plainRepositoryGitEventCount(rootURL: URL) -> Int {
    let expectedURL = rootURL.standardizedFileURL
    return events.reduce(into: 0) { result, event in
      if case .plainRepositoryBecameGitRepository(let emittedURL) = event,
        emittedURL.standardizedFileURL == expectedURL
      {
        result += 1
      }
    }
  }
}

private struct TempWorktree {
  let worktree: Worktree
  let tempRoot: URL
  let headURL: URL
}

private struct TempRepository {
  let worktrees: [Worktree]
  let tempRoot: URL
}

private func makeTempWorktree() throws -> TempWorktree {
  let fileManager = FileManager.default
  let tempRoot = fileManager.temporaryDirectory.appending(path: UUID().uuidString)
  let worktreeDirectory = tempRoot.appending(path: "wt")
  let gitDirectory = worktreeDirectory.appending(path: ".git")
  try fileManager.createDirectory(at: gitDirectory, withIntermediateDirectories: true)
  let headURL = gitDirectory.appending(path: "HEAD")
  try "ref: refs/heads/main\n".write(to: headURL, atomically: true, encoding: .utf8)
  let worktree = Worktree(
    id: worktreeDirectory.path(percentEncoded: false),
    name: "eagle",
    detail: "detail",
    workingDirectory: worktreeDirectory,
    repositoryRootURL: tempRoot
  )
  return TempWorktree(worktree: worktree, tempRoot: tempRoot, headURL: headURL)
}

private func makeTempRepository(worktreeNames: [String]) throws -> TempRepository {
  let fileManager = FileManager.default
  let tempRoot = fileManager.temporaryDirectory.appending(path: UUID().uuidString)
  var worktrees: [Worktree] = []
  for name in worktreeNames {
    let worktreeDirectory = tempRoot.appending(path: name)
    let gitDirectory = worktreeDirectory.appending(path: ".git")
    try fileManager.createDirectory(at: gitDirectory, withIntermediateDirectories: true)
    let headURL = gitDirectory.appending(path: "HEAD")
    try "ref: refs/heads/\(name)\n".write(to: headURL, atomically: true, encoding: .utf8)
    let worktree = Worktree(
      id: worktreeDirectory.path(percentEncoded: false),
      name: name,
      detail: "detail",
      workingDirectory: worktreeDirectory,
      repositoryRootURL: tempRoot
    )
    worktrees.append(worktree)
  }
  return TempRepository(worktrees: worktrees, tempRoot: tempRoot)
}

private func startCollecting(
  _ stream: AsyncStream<WorktreeInfoWatcherClient.Event>
) -> (EventCollector, Task<Void, Never>) {
  let collector = EventCollector()
  let task = Task {
    for await event in stream {
      if Task.isCancelled {
        break
      }
      collector.append(event)
    }
  }
  return (collector, task)
}

private func drainAsyncEvents(_ iterations: Int = 20) async {
  for _ in 0..<iterations {
    await Task.yield()
  }
}

@MainActor
private final class TestWorktreeHeadEventMonitorStore {
  private var monitors: [Worktree.ID: TestWorktreeHeadEventMonitor] = [:]

  func makeMonitor(
    worktreeID: Worktree.ID,
    headURL _: URL,
    onEvent: @escaping @MainActor @Sendable (DispatchSource.FileSystemEvent) -> Void
  ) -> WorktreeHeadEventMonitoring? {
    let monitor = TestWorktreeHeadEventMonitor(onEvent: onEvent)
    monitors[worktreeID] = monitor
    return monitor
  }

  func monitor(for worktreeID: Worktree.ID) -> TestWorktreeHeadEventMonitor? {
    monitors[worktreeID]
  }
}

@MainActor
private final class TestWorktreeHeadEventMonitor: WorktreeHeadEventMonitoring {
  private let onEvent: @MainActor @Sendable (DispatchSource.FileSystemEvent) -> Void
  private(set) var isCanceled = false

  init(onEvent: @escaping @MainActor @Sendable (DispatchSource.FileSystemEvent) -> Void) {
    self.onEvent = onEvent
  }

  func emit(_ event: DispatchSource.FileSystemEvent) {
    onEvent(event)
  }

  func cancel() {
    isCanceled = true
  }
}

@MainActor
private final class TestWorktreeFileEventMonitorStore {
  private var monitors: [Worktree.ID: TestWorktreeFileEventMonitor] = [:]

  func makeMonitor(
    worktree: Worktree,
    onEvent: @escaping @MainActor @Sendable () -> Void
  ) -> WorktreeFileEventMonitoring? {
    let monitor = TestWorktreeFileEventMonitor(onEvent: onEvent)
    monitors[worktree.id] = monitor
    return monitor
  }

  func monitor(for worktreeID: Worktree.ID) -> TestWorktreeFileEventMonitor? {
    monitors[worktreeID]
  }
}

@MainActor
private final class TestWorktreeFileEventMonitor: WorktreeFileEventMonitoring {
  private let onEvent: @MainActor @Sendable () -> Void
  private(set) var isCanceled = false

  init(onEvent: @escaping @MainActor @Sendable () -> Void) {
    self.onEvent = onEvent
  }

  func emit() {
    onEvent()
  }

  func cancel() {
    isCanceled = true
  }
}

@MainActor
private final class TestPlainRepositoryFileEventMonitorStore {
  private let failedRoots: Set<URL>
  private var monitors: [URL: TestWorktreeFileEventMonitor] = [:]
  private(set) var attemptedRoots: [URL] = []

  init(failedRoots: Set<URL> = []) {
    self.failedRoots = Set(failedRoots.map(\.standardizedFileURL))
  }

  func makeMonitor(
    rootURL: URL,
    onEvent: @escaping @MainActor @Sendable () -> Void
  ) -> WorktreeFileEventMonitoring? {
    let root = rootURL.standardizedFileURL
    attemptedRoots.append(root)
    guard !failedRoots.contains(root) else { return nil }
    let monitor = TestWorktreeFileEventMonitor(onEvent: onEvent)
    monitors[root] = monitor
    return monitor
  }

  func monitor(for rootURL: URL) -> TestWorktreeFileEventMonitor? {
    monitors[rootURL.standardizedFileURL]
  }
}

@MainActor
private final class TestWorktreeRegistryMonitorStore {
  private var monitors: [URL: TestWorktreeRegistryMonitor] = [:]

  func makeMonitor(
    repositoryRootURL: URL,
    onEvent: @escaping @MainActor @Sendable () -> Void
  ) -> WorktreeRegistryMonitoring? {
    let monitor = TestWorktreeRegistryMonitor(onEvent: onEvent)
    monitors[repositoryRootURL.standardizedFileURL] = monitor
    return monitor
  }

  func monitor(for repositoryRootURL: URL) -> TestWorktreeRegistryMonitor? {
    monitors[repositoryRootURL.standardizedFileURL]
  }
}

@MainActor
private final class TestWorktreeRegistryMonitor: WorktreeRegistryMonitoring {
  private let onEvent: @MainActor @Sendable () -> Void
  private(set) var isCanceled = false

  init(onEvent: @escaping @MainActor @Sendable () -> Void) {
    self.onEvent = onEvent
  }

  func emit() {
    onEvent()
  }

  func cancel() {
    isCanceled = true
  }
}

@MainActor
private final class TestRemoteConfigMonitorStore {
  private var monitors: [URL: TestRemoteConfigMonitor] = [:]

  func makeMonitor(
    repositoryRootURL: URL,
    onEvent: @escaping @MainActor @Sendable () -> Void
  ) -> RemoteConfigMonitoring? {
    let monitor = TestRemoteConfigMonitor(onEvent: onEvent)
    monitors[repositoryRootURL.standardizedFileURL] = monitor
    return monitor
  }

  func monitor(for repositoryRootURL: URL) -> TestRemoteConfigMonitor? {
    monitors[repositoryRootURL.standardizedFileURL]
  }
}

@MainActor
private final class TestRemoteConfigMonitor: RemoteConfigMonitoring {
  private let onEvent: @MainActor @Sendable () -> Void
  private(set) var isCanceled = false

  init(onEvent: @escaping @MainActor @Sendable () -> Void) {
    self.onEvent = onEvent
  }

  func emit() {
    onEvent()
  }

  func cancel() {
    isCanceled = true
  }
}
