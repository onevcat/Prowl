import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// Automatic sync while the app is open (docs-ai 102 S5).
@MainActor
struct ConfigAutoSyncFeatureTests {
  private nonisolated static let enabled = AutomaticSyncSnapshot(
    isConnected: true, autoSync: ConfigSyncAutoSync(enabled: true, destination: "r"), hasSyncConflict: false,
    hasGitWork: false)

  private nonisolated static func payload(
    pull: SyncPullResult.Result = .upToDate, push: SyncPushResult.Result = .upToDate
  ) -> SyncTransferPayload {
    SyncTransferPayload(
      dryRun: false, configPath: "/c", committedPaths: [],
      pull: SyncPullResult(result: pull, incomingCommits: 0, incomingPaths: []),
      push: SyncPushResult(result: push, destination: "r", branch: "main", outgoingCommits: 0, firstPush: false),
      warnings: [])
  }

  /// A fake world: the clock, the wall time that moves with it, the runs, the checks and the
  /// notifications.
  private final class World: @unchecked Sendable {
    let clock = TestClock()
    let time = LockIsolated(Date(timeIntervalSince1970: 1_000_000))
    let runs = LockIsolated(0)
    let outcomes = LockIsolated<[AutomaticSyncOutcome]>([])
    let check = LockIsolated(SyncLocalCheck.nothing)
    let notified = LockIsolated<[String]>([])
    let loopPauses = LockIsolated(0)
    /// Fails the loop pause write this many times first (the lock is taken).
    let busyPauseWrites = LockIsolated(0)
    let snapshot = LockIsolated(ConfigAutoSyncFeatureTests.enabled)

    func advance(_ seconds: Int) async {
      time.withValue { $0 = $0.addingTimeInterval(TimeInterval(seconds)) }
      await clock.advance(by: .seconds(seconds))
    }
  }

  private func makeStore(_ world: World) -> TestStoreOf<ConfigAutoSyncFeature> {
    var client = ConfigSyncClient.testValue
    client.automaticSync = {
      world.runs.withValue { $0 += 1 }
      let outcome = world.outcomes.withValue { $0.isEmpty ? .synced(Self.payload()) : $0.removeFirst() }
      // A sync commits the edits, so the tree is clean after it (a skip writes nothing).
      if case .synced = outcome { world.check.setValue(.nothing) }
      return outcome
    }
    client.localCheck = { world.check.value }
    client.automaticSnapshot = { world.snapshot.value }
    client.pauseAutomaticSync = { _, _ in
      if world.busyPauseWrites.value > 0 {
        world.busyPauseWrites.withValue { $0 -= 1 }
        throw ConfigSyncFailure(code: ConfigSyncErrorCode.busy, message: "Busy.")
      }
      world.loopPauses.withValue { $0 += 1 }
      return true
    }
    var notifications = SystemNotificationClient.testValue
    notifications.send = { title, _, _, _ in world.notified.withValue { $0.append(title) } }
    let store = TestStore(initialState: ConfigAutoSyncFeature.State()) {
      ConfigAutoSyncFeature()
    } withDependencies: {
      $0.configSyncClient = client
      $0[SystemNotificationClient.self] = notifications
      $0.continuousClock = world.clock
      $0.date = DateGenerator { world.time.value }
    }
    store.exhaustivity = .off
    return store
  }

  /// Starts the engine and lets the launch run and its window end.
  private func launched(_ world: World) async -> TestStoreOf<ConfigAutoSyncFeature> {
    let store = makeStore(world)
    await store.send(.start)
    await store.receive(\.snapshotLoaded)
    await world.advance(15)
    await store.receive(\.runFinished)
    await world.advance(3)
    await store.receive(\.ownWindowEnded)
    await store.receive(\.localChecked)
    return store
  }

  @Test(.dependencies) func launchRunsOnceAfterTheDelayAndAnEmptyFolderThenWaits() async {
    let world = World()
    let store = await launched(world)
    #expect(world.runs.value == 1)

    // Nothing to send: no run through several windows and quiet periods.
    await world.advance(300)
    #expect(world.runs.value == 1)

    world.check.setValue(.edited)
    await store.send(.changed(.config))
    await world.advance(20)
    await store.receive(\.debounceEnded)
    await store.receive(\.localChecked)
    await store.receive(\.runFinished)
    #expect(world.runs.value == 2)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.dependencies) func aBurstOfChangesRunsAtMostTwoMinutesAfterItsStart() async {
    let world = World()
    let store = await launched(world)
    world.check.setValue(.edited)
    for _ in 0..<12 {
      await store.send(.changed(.config))
      await world.advance(10)
    }
    // 120 s after the first change, although a change came 10 s ago.
    await store.receive(\.debounceEnded)
    await store.receive(\.runFinished)
    #expect(world.runs.value == 2)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.dependencies) func ownWritesAreNotTriggersButALateEditIsSent() async {
    let world = World()
    let store = makeStore(world)
    await store.send(.start)
    await store.receive(\.snapshotLoaded)
    await world.advance(15)
    await store.receive(\.runFinished)
    // A change in the window (the run's own write, or a user edit): no debounce.
    await store.send(.changed(.config))
    #expect(store.state.burstStartedAt == nil)
    world.check.setValue(.edited)
    await world.advance(3)
    await store.receive(\.ownWindowEnded)
    await store.receive(\.localChecked)
    await store.receive(\.runFinished)
    #expect(world.runs.value == 2)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.dependencies) func theFollowUpDoesNotRunOnUncertainty() async {
    let world = World()
    world.check.setValue(.unknown)
    let store = await launched(world)
    await world.advance(60)
    #expect(world.runs.value == 1)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.dependencies) func aReturnToTheAppRunsWhenTheLastRunIsOld() async {
    let world = World()
    let store = await launched(world)
    await store.send(.appBecameActive)
    await store.receive(\.snapshotLoaded)
    #expect(world.runs.value == 1)

    await world.advance(5 * 60)
    await store.send(.appBecameActive)
    await store.receive(\.runFinished)
    #expect(world.runs.value == 2)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.dependencies) func aRetryWaitGatesTheOtherTriggersAndBacksOff() async {
    let world = World()
    world.outcomes.setValue([.retry(code: ConfigSyncErrorCode.remoteUnreachable)])
    let store = await launched(world)
    #expect(store.state.isWaitingForRetry)

    world.check.setValue(.edited)
    await store.send(.changed(.config))
    await world.advance(20)
    await store.send(.appBecameActive)
    #expect(world.runs.value == 1)

    world.outcomes.setValue([.retry(code: ConfigSyncErrorCode.remoteUnreachable)])
    await world.advance(40)
    await store.receive(\.retryDelayEnded)
    await store.receive(\.runFinished)
    #expect(world.runs.value == 2)
    // The second wait is 5 minutes. (Nothing is left to send after the retry that works.)
    world.check.setValue(.nothing)
    await world.advance(4 * 60)
    #expect(world.runs.value == 2)
    await world.advance(60)
    await store.receive(\.retryDelayEnded)
    await store.receive(\.runFinished)
    #expect(world.runs.value == 3)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.dependencies) func aPauseNotifiesOnlyWhenTheEpisodeSaysSo() async {
    let world = World()
    world.outcomes.setValue([
      .paused(code: ConfigSyncErrorCode.mergeConflict, message: "Conflict.", notify: true)
    ])
    let store = await launched(world)
    #expect(world.notified.value.count == 1)

    world.outcomes.setValue([.paused(code: ConfigSyncErrorCode.identityMissing, message: "Name.", notify: false)])
    await store.send(.resumed)
    await store.receive(\.runFinished)
    #expect(world.notified.value.count == 1)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.dependencies) func noRunWhileDisabledPausedOrInGitWork() async {
    let world = World()
    world.snapshot.setValue(
      AutomaticSyncSnapshot(
        isConnected: true, autoSync: ConfigSyncAutoSync(enabled: false), hasSyncConflict: false, hasGitWork: false))
    let store = makeStore(world)
    await store.send(.start)
    await store.receive(\.snapshotLoaded)
    await world.advance(15)
    #expect(world.runs.value == 0)

    world.snapshot.setValue(
      AutomaticSyncSnapshot(
        isConnected: true,
        autoSync: ConfigSyncAutoSync(
          enabled: true, pause: .init(code: ConfigSyncErrorCode.pullUndone, message: "Undone.", since: Date())),
        hasSyncConflict: false, hasGitWork: false))
    await store.send(.changed(.state))
    await store.receive(\.snapshotLoaded)
    await store.send(.run(.receive))
    #expect(world.runs.value == 0)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.dependencies) func theWritesOfAManualPullAreNotSent() async {
    let world = World()
    let store = await launched(world)
    // Only Bring In Changes merged: a clean tree with commits ahead. Its writes come as change
    // events, before or after its record in sync.json.
    world.check.setValue(.committed)
    await store.send(.changed(.config))
    await world.advance(20)
    await store.receive(\.localChecked)
    world.snapshot.withValue {
      $0.lastRun = SyncLastRun(action: "pull", finishedAt: world.time.value, result: "ok", errorCode: nil)
    }
    await store.send(.changed(.state))
    await store.receive(\.snapshotLoaded)
    await store.send(.changed(.config))
    await world.advance(60)
    #expect(world.runs.value == 1)

    // The pull reached the remote: a return to the app soon after does not push.
    await store.send(.appBecameActive)
    await store.receive(\.activationChecked)
    #expect(world.runs.value == 1)

    // An edit is sent; the run commits it, so the tree is clean after it.
    world.check.setValue(.edited)
    await store.send(.changed(.config))
    await world.advance(20)
    await store.receive(\.runFinished)
    world.check.setValue(.nothing)
    #expect(world.runs.value == 2)

    // Five minutes after the pull, a return to the app brings in and sends.
    await world.advance(5 * 60)
    await store.send(.appBecameActive)
    await store.receive(\.runFinished)
    #expect(world.runs.value == 3)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.dependencies) func aSkipDoesNotScheduleTheNextAttempt() async {
    let world = World()
    // A conflict from Sync Now is open: unmerged files are edits, and every run is a skip.
    world.outcomes.setValue(Array(repeating: .skipped(.gitWork), count: 10))
    world.check.setValue(.edited)
    let store = makeStore(world)
    await store.send(.start)
    await store.receive(\.snapshotLoaded)
    await world.advance(15)
    await store.receive(\.runFinished)
    await world.advance(30)
    #expect(world.runs.value == 1)
    #expect(store.state.status.finishedRuns == 0)

    // The user resolves a file: one more attempt, then quiet again.
    await store.send(.changed(.config))
    await world.advance(20)
    await store.receive(\.runFinished)
    await world.advance(30)
    #expect(world.runs.value == 2)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.dependencies) func aManualSyncEndsTheRetryWait() async {
    let world = World()
    world.outcomes.setValue([
      .retry(code: ConfigSyncErrorCode.remoteUnreachable), .retry(code: ConfigSyncErrorCode.remoteUnreachable),
      .retry(code: ConfigSyncErrorCode.remoteUnreachable), .retry(code: ConfigSyncErrorCode.remoteUnreachable),
    ])
    let store = await launched(world)
    for delay in [60, 300, 900] {
      await world.advance(delay)
      await store.receive(\.runFinished)
    }
    #expect(store.state.isWaitingForRetry)
    // Sync Now works; the engine sees it in sync.json.
    world.snapshot.withValue {
      $0.lastRun = SyncLastRun(action: "sync", finishedAt: world.time.value, result: "ok", errorCode: nil)
    }
    await store.send(.changed(.state))
    await store.receive(\.snapshotLoaded)
    #expect(!store.state.isWaitingForRetry)
    world.check.setValue(.edited)
    await world.advance(5)
    await store.send(.changed(.config))
    await world.advance(20)
    await store.receive(\.runFinished)
    #expect(world.runs.value == 5)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.dependencies) func anOldGitWorkSnapshotDoesNotStopARun() async {
    let world = World()
    let store = await launched(world)
    // The engine saw a rebase; it ended in a terminal, which changes only `.git`.
    world.snapshot.withValue { $0.hasGitWork = true }
    await store.send(.changed(.state))
    await store.receive(\.snapshotLoaded)
    world.snapshot.withValue { $0.hasGitWork = false }
    await world.advance(5 * 60)
    await store.send(.appBecameActive)
    await store.receive(\.runFinished)
    #expect(world.runs.value == 2)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.dependencies) func aBreakerPauseWaitsForTheLockAndStopsRunsMeanwhile() async {
    let world = World()
    world.busyPauseWrites.setValue(2)
    let store = await launched(world)
    for _ in 0..<5 {
      world.outcomes.setValue([.synced(Self.payload(pull: .fastForward)), .synced(Self.payload(push: .pushed))])
      world.check.setValue(.nothing)
      await store.send(.run(.receive))
      await store.receive(\.runFinished)
      world.check.setValue(.edited)
      await world.advance(3)
      await store.receive(\.ownWindowEnded)
      await store.receive(\.localChecked)
      await store.receive(\.runFinished)
      world.check.setValue(.nothing)
    }
    #expect(store.state.isBreakerTripped)
    let runs = world.runs.value
    await store.send(.run(.receive))
    #expect(world.runs.value == runs)
    await world.advance(3)
    await store.receive(\.loopPauseWritten)
    #expect(world.loopPauses.value == 1)
    #expect(world.notified.value.count == 1)
    #expect(!store.state.isBreakerTripped)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.dependencies) func ordinaryEditsDoNotTripTheBreaker() async {
    let world = World()
    world.check.setValue(.edited)
    let store = await launched(world)
    world.outcomes.setValue(Array(repeating: .synced(Self.payload(push: .pushed)), count: 13))
    for _ in 0..<13 {
      world.check.setValue(.edited)
      await store.send(.changed(.config))
      await world.advance(20)
      await store.receive(\.runFinished)
      await world.advance(3)
      await store.receive(\.ownWindowEnded)
      await store.receive(\.localChecked)
      await world.advance(40)
    }
    // One run for each edit, and no run that follows a run by itself.
    #expect(world.runs.value == 14)
    #expect(world.loopPauses.value == 0)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(.dependencies) func repeatedEchoPushesPause() async {
    let world = World()
    let store = await launched(world)
    // Each round: a run brings in changes, the stores write the files again, and the follow-up
    // pushes them.
    for _ in 0..<5 {
      world.outcomes.setValue([.synced(Self.payload(pull: .fastForward)), .synced(Self.payload(push: .pushed))])
      world.check.setValue(.nothing)
      await store.send(.run(.receive))
      await store.receive(\.runFinished)
      world.check.setValue(.edited)
      await world.advance(3)
      await store.receive(\.ownWindowEnded)
      await store.receive(\.localChecked)
      await store.receive(\.runFinished)
      world.check.setValue(.nothing)
      await world.advance(3)
      await store.receive(\.ownWindowEnded)
    }
    #expect(world.loopPauses.value == 1)
    #expect(world.notified.value.count == 1)
    await store.skipInFlightEffects(strict: false)
  }
}

struct ConfigSyncWatchTests {
  @Test func classifiesConfigStateAndNoise() {
    let root = "/r"
    #expect(ConfigSyncWatch.classify("/r/config/profiles/a/profile.json", root: root) == .config)
    #expect(ConfigSyncWatch.classify("/r/config", root: root) == .config)
    #expect(ConfigSyncWatch.classify("/r/sync.json", root: root) == .state)
    #expect(ConfigSyncWatch.classify("/r/config/.git/index", root: root) == nil)
    #expect(ConfigSyncWatch.classify("/r/config/.DS_Store", root: root) == nil)
    #expect(ConfigSyncWatch.classify("/r/sync.lock", root: root) == nil)
    #expect(ConfigSyncWatch.classify("/r/configs/x", root: root) == nil)
    #expect(ConfigSyncWatch.classify("/r/logs/run.md", root: root) == nil)
  }

  @Test func watchesConfigAndStateButNotTheRoot() {
    // The default worktrees are in `<root>/repos`: a stream on the root gets every build event.
    #expect(ConfigSyncWatch.watchedPaths(root: "/r") == ["/r/config", "/r/sync.json"])
  }

  @Test(.timeLimit(.minutes(1))) func reportsAChangeInState() async throws {
    let root = URL.temporaryDirectory.appending(path: "sync-watch-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
      at: root.appending(path: "config", directoryHint: .isDirectory), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let changes = ConfigSyncWatch.changes(root: root)
    // `sync.json` does not exist when the stream starts, and each write replaces it.
    let writer = Task {
      var count = 0
      while !Task.isCancelled {
        count += 1
        try? Data("\(count)".utf8).write(to: root.appending(path: "sync.json"), options: .atomic)
        try? await Task.sleep(for: externalPollInterval)
      }
    }
    defer { writer.cancel() }
    // The folder `config/` was made just before the stream started, and FSEvents can still
    // report that. The first event is then `.config`; the change in state follows it.
    var reported: ConfigSyncChange?
    for await change in changes where change == .state {
      reported = change
      break
    }
    #expect(reported == .state)
  }

  @Test(.timeLimit(.minutes(1))) func reportsAConfigThatARenamePutsInPlace() async throws {
    let root = URL.temporaryDirectory.appending(path: "sync-watch-\(UUID().uuidString)", directoryHint: .isDirectory)
    let config = root.appending(path: "config", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let changes = ConfigSyncWatch.changes(root: root)
    // `--replace-local` moves a new folder to `config/`.
    let writer = Task {
      var count = 0
      while !Task.isCancelled {
        count += 1
        let next = root.appending(path: "config-\(count)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: config)
        try? FileManager.default.moveItem(at: next, to: config)
        try? await Task.sleep(for: externalPollInterval)
      }
    }
    defer { writer.cancel() }
    var iterator = changes.makeAsyncIterator()
    #expect(await iterator.next() == .config)
  }

  @Test(.timeLimit(.minutes(1))) func reportsAChangeInConfig() async throws {
    let root = URL.temporaryDirectory.appending(path: "sync-watch-\(UUID().uuidString)", directoryHint: .isDirectory)
    let config = root.appending(path: "config", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let changes = ConfigSyncWatch.changes(root: root)
    // FSEvents starts asynchronously: write until the first event arrives.
    let writer = Task {
      var count = 0
      while !Task.isCancelled {
        count += 1
        try? Data("\(count)".utf8).write(to: config.appending(path: "commands.json"))
        try? await Task.sleep(for: externalPollInterval)
      }
    }
    defer { writer.cancel() }
    var iterator = changes.makeAsyncIterator()
    #expect(await iterator.next() == .config)
  }
}
