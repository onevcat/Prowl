import ComposableArchitecture
import Foundation
import ProwlCLIShared

/// What the Settings page and its sidebar read about automatic sync.
nonisolated struct ConfigAutoSyncStatus: Equatable, Sendable {
  var snapshot: AutomaticSyncSnapshot = .notConnected
  var isRunning = false
  /// Counts the finished engine runs: the Settings page reads the status again when it changes.
  var finishedRuns = 0

  var needsAttention: Bool { snapshot.needsAttention }
}

nonisolated extension SharedReaderKey where Self == InMemoryKey<ConfigAutoSyncStatus>.Default {
  static var configAutoSync: Self { Self[.inMemory("configAutoSync"), default: .init()] }
}

/// Automatic sync while the app is open (docs-ai 102 S5). Each trigger has one rule by intent:
/// a remote refresh runs without the local check, a local change runs when the check finds
/// something (or cannot tell), and the follow-up of a run runs only when the check finds something.
/// `ConfigSync.automaticSync()` checks consent, the destination and Git work again under the lock.
@Reducer
struct ConfigAutoSyncFeature {
  enum Intent: Equatable, Sendable {
    /// Launch or a return to the app: bring in remote changes.
    case receive
    /// A change in `config/`.
    case send
    /// The check at the end of a run's own window.
    case followUp
    case retry
    /// **Resume Automatic Sync**.
    case resume

    var passesRetryWait: Bool { self == .retry || self == .resume }
  }

  @ObservableState
  struct State: Equatable {
    @Shared(.configAutoSync) var status
    var isRunning = false
    var queued: Intent?
    var hasLaunchRun = false
    /// From the start of a run to `ownWindow` after its end: a change event is the run's own write.
    var isInOwnWindow = false
    var burstStartedAt: Date?
    /// When the change that the running run sends arrived.
    var runChangeAt: Date?
    var lastRemoteRunAt: Date?
    /// The end of the last run that brought in changes.
    var lastIncomingAt: Date?
    var echoPushes: [Date] = []
    var retryAttempt = 0
    var isWaitingForRetry = false
    /// A change event came during a run that turned out to be a skip: it is a new burst then.
    var changedWhileRunning = false
    /// The loop breaker tripped and its pause is not stored yet: no run until it is.
    var isBreakerTripped = false
  }

  enum Action: Equatable {
    case start
    case changed(ConfigSyncChange)
    case snapshotLoaded(AutomaticSyncSnapshot)
    case launchDelayEnded
    case debounceEnded
    case localChecked(SyncLocalCheck, Intent)
    case appBecameActive
    case activationChecked
    case retryDelayEnded
    case resumed
    case run(Intent)
    case runFinished(Result<AutomaticSyncOutcome, ConfigSyncFailure>, Intent)
    case ownWindowEnded
    case loopPauseWritten(notify: Bool)
    case loopPauseFailed
  }

  static let launchDelay = Duration.seconds(15)
  static let quietPeriod: TimeInterval = 20
  static let burstLimit: TimeInterval = 120
  static let activationAge: TimeInterval = 5 * 60
  static let ownWindow = Duration.seconds(3)
  static let echoWindow: TimeInterval = 60
  static let echoLimit = 5
  static let echoPeriod: TimeInterval = 60 * 60
  static let retryDelays: [Duration] = [.seconds(60), .seconds(5 * 60), .seconds(15 * 60), .seconds(60 * 60)]

  private nonisolated enum CancelID {
    case watch
    case launch
    case debounce
    case retry
    case window
  }

  @Dependency(ConfigSyncClient.self) private var client
  @Dependency(SystemNotificationClient.self) private var notifications
  @Dependency(\.continuousClock) private var clock
  @Dependency(\.date.now) private var now

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .start:
        return .merge(
          loadSnapshot(),
          .run { [client] send in
            for await change in client.changes() { await send(.changed(change)) }
          }
          .cancellable(id: CancelID.watch, cancelInFlight: true),
          .run { [clock] send in
            try await clock.sleep(for: Self.launchDelay)
            await send(.launchDelayEnded)
          }
          .cancellable(id: CancelID.launch, cancelInFlight: true)
        )

      case .changed(.state):
        return loadSnapshot()

      case .changed(.config):
        // The run's own writes; the check at the end of the window finds a change that is left.
        if state.isRunning { state.changedWhileRunning = true }
        guard !state.isRunning, !state.isInOwnWindow else { return .none }
        let start = state.burstStartedAt ?? now
        state.burstStartedAt = start
        let wait = min(Self.quietPeriod, max(0, Self.burstLimit - now.timeIntervalSince(start)))
        return .run { [clock] send in
          try await clock.sleep(for: .milliseconds(Int(wait * 1000)))
          await send(.debounceEnded)
        }
        .cancellable(id: CancelID.debounce, cancelInFlight: true)

      case .snapshotLoaded(let snapshot):
        let previous = state.status.snapshot
        state.$status.withLock { $0.snapshot = snapshot }
        var effects: [Effect<Action>] = []
        if let run = snapshot.lastRun, run != previous.lastRun, run.result == "ok" {
          // A pull, push or sync of the page or the CLI reached the remote too.
          let transfers: Set<String> = [
            SyncTransferAction.sync.rawValue, SyncTransferAction.pull.rawValue, SyncTransferAction.push.rawValue,
          ]
          if transfers.contains(run.action) {
            state.lastRemoteRunAt = max(state.lastRemoteRunAt ?? run.finishedAt, run.finishedAt)
          }
          // A successful sync ends the episode, so the retry wait ends too.
          if run.action == SyncTransferAction.sync.rawValue { effects.append(resetRetry(&state)) }
        }
        if snapshot.isConnected != previous.isConnected || snapshot.isEnabled != previous.isEnabled {
          effects.append(resetRetry(&state))
        }
        return .merge(effects)

      case .launchDelayEnded:
        state.hasLaunchRun = true
        return .send(.run(.receive))

      case .debounceEnded:
        state.runChangeAt = state.burstStartedAt
        state.burstStartedAt = nil
        return check(.send)

      case .localChecked(let result, let intent):
        // An edit is sent; a clean tree with commits ahead (a manual pull's merge) waits for the
        // next remote refresh. The follow-up of a run sends only an edit.
        let runs = result == .edited || (intent == .send && result == .unknown)
        return runs ? .send(.run(intent)) : .none

      case .appBecameActive:
        // Before the launch run, `.start` reads the snapshot and the launch run follows. After it,
        // the snapshot is read first: a manual run in the meantime is a remote contact.
        guard state.hasLaunchRun else { return .none }
        return .concatenate(loadSnapshot(), .send(.activationChecked))

      case .activationChecked:
        let isOld = state.lastRemoteRunAt.map { now.timeIntervalSince($0) >= Self.activationAge } ?? true
        return isOld ? .send(.run(.receive)) : .none

      case .retryDelayEnded:
        state.isWaitingForRetry = false
        return .send(.run(.retry))

      case .resumed:
        state.isWaitingForRetry = false
        return .concatenate(
          .run { [client] send in await send(.snapshotLoaded(await client.automaticSnapshot())) },
          .send(.run(.resume)))

      case .run(let intent):
        // Git work changes only `.git`, so the snapshot can be old: the check under the lock decides.
        let snapshot = state.status.snapshot
        guard snapshot.isEnabled, snapshot.autoSync?.pause == nil, !state.isBreakerTripped else { return .none }
        guard !state.isWaitingForRetry || intent.passesRetryWait else { return .none }
        guard !state.isRunning else {
          // A remote refresh covers a send too: the run commits and pushes what it finds.
          if state.queued == nil || intent != .followUp { state.queued = intent }
          return .none
        }
        state.isRunning = true
        state.isInOwnWindow = true
        state.changedWhileRunning = false
        state.$status.withLock { $0.isRunning = true }
        return .merge(
          .cancel(id: CancelID.window),
          .cancel(id: CancelID.debounce),
          .run { [client] send in
            let result: Result<AutomaticSyncOutcome, ConfigSyncFailure>
            do {
              result = .success(try await client.automaticSync())
            } catch {
              result = .failure(ConfigSyncFailure(error))
            }
            await send(.runFinished(result, intent))
          })

      case .runFinished(.success(.skipped), _):
        // Nothing was written and the remote was not reached: no own window, no follow-up, and
        // no refresh of the page. The next independent trigger tries again.
        state.isRunning = false
        state.isInOwnWindow = false
        state.$status.withLock { $0.isRunning = false }
        var effects: [Effect<Action>] = [loadSnapshot()]
        if state.changedWhileRunning {
          state.changedWhileRunning = false
          effects.append(.send(.changed(.config)))
        }
        if let queued = state.queued {
          state.queued = nil
          effects.append(.send(.run(queued)))
        }
        return .merge(effects)

      case .runFinished(let result, let intent):
        state.isRunning = false
        state.burstStartedAt = nil
        state.$status.withLock {
          $0.isRunning = false
          $0.finishedRuns += 1
        }
        var effects: [Effect<Action>] = [
          loadSnapshot(),
          .run { [clock] send in
            try await clock.sleep(for: Self.ownWindow)
            await send(.ownWindowEnded)
          }
          .cancellable(id: CancelID.window, cancelInFlight: true),
        ]
        switch result {
        case .success(.synced(let payload)):
          effects.append(synced(payload, intent: intent, state: &state))
        case .success(.retry), .failure:
          effects.append(scheduleRetry(&state))
        case .success(.paused(_, let message, let notify)):
          if notify { effects.append(notifyPause(message)) }
        case .success(.skipped):
          break
        }
        state.runChangeAt = nil
        if let queued = state.queued {
          state.queued = nil
          effects.append(.send(.run(queued)))
        }
        return .merge(effects)

      case .ownWindowEnded:
        state.isInOwnWindow = false
        state.runChangeAt = now
        return check(.followUp)

      case .loopPauseFailed:
        // The lock was taken (the page, the CLI): try again; no run until the pause is stored.
        return writeLoopPause(after: .seconds(1))

      case .loopPauseWritten(let notify):
        state.isBreakerTripped = false
        return .merge(
          loadSnapshot(),
          notify
            ? notifyPause(String(localized: "Your settings keep changing on more than one Mac.")) : .none)
      }
    }
  }

  private func synced(_ payload: SyncTransferPayload, intent: Intent, state: inout State) -> Effect<Action> {
    state.retryAttempt = 0
    state.isWaitingForRetry = false
    state.lastRemoteRunAt = now
    var effects: [Effect<Action>] = [.cancel(id: CancelID.retry)]
    // An echo push: the change that it sends came soon after a run that brought in changes (the
    // stores wrote the pulled files again). Ordinary edits do not count.
    if payload.push?.result == .pushed, intent == .send || intent == .followUp,
      let change = state.runChangeAt, let incoming = state.lastIncomingAt,
      change >= incoming, change.timeIntervalSince(incoming) < Self.echoWindow
    {
      state.echoPushes = state.echoPushes.filter { now.timeIntervalSince($0) < Self.echoPeriod } + [now]
      if state.echoPushes.count >= Self.echoLimit {
        state.echoPushes = []
        state.isBreakerTripped = true
        effects.append(writeLoopPause(after: .zero))
      }
    }
    let incoming: Set<SyncPullResult.Result> = [.fastForward, .merged, .mergeCompleted]
    if let pull = payload.pull, incoming.contains(pull.result) { state.lastIncomingAt = now }
    return .merge(effects)
  }

  private func writeLoopPause(after delay: Duration) -> Effect<Action> {
    .run { [client, clock] send in
      if delay > .zero { try await clock.sleep(for: delay) }
      do {
        let notify = try await client.pauseAutomaticSync(
          ConfigSyncErrorCode.autoSyncLoop,
          "Your settings keep changing: two writers change the same files again and again.")
        await send(.loopPauseWritten(notify: notify))
      } catch {
        await send(.loopPauseFailed)
      }
    }
  }

  private func resetRetry(_ state: inout State) -> Effect<Action> {
    state.retryAttempt = 0
    state.isWaitingForRetry = false
    return .cancel(id: CancelID.retry)
  }

  private func scheduleRetry(_ state: inout State) -> Effect<Action> {
    let delay = Self.retryDelays[min(state.retryAttempt, Self.retryDelays.count - 1)]
    state.retryAttempt += 1
    state.isWaitingForRetry = true
    return .run { [clock] send in
      try await clock.sleep(for: delay)
      await send(.retryDelayEnded)
    }
    .cancellable(id: CancelID.retry, cancelInFlight: true)
  }

  private func check(_ intent: Intent) -> Effect<Action> {
    .run { [client] send in await send(.localChecked(await client.localCheck(), intent)) }
  }

  private func loadSnapshot() -> Effect<Action> {
    .run { [client] send in await send(.snapshotLoaded(await client.automaticSnapshot())) }
  }

  private func notifyPause(_ message: String) -> Effect<Action> {
    .run { [notifications] _ in
      await notifications.send(String(localized: "Automatic sync is paused"), message, nil, nil)
    }
  }
}
