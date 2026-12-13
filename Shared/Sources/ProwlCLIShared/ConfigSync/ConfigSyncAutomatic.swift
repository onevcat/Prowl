import Foundation

/// Automatic sync of the app (docs-ai 102 S5), stored in `sync.json`. Setup in the app turns it on,
/// `prowl sync setup` turns it off, and the CLI never shows it. Only the shared library changes it,
/// under the operation lock.
nonisolated public struct ConfigSyncAutoSync: Codable, Equatable, Sendable {
  public typealias Pause = ConfigSyncAutoSyncPause
  public typealias Episode = ConfigSyncAutoSyncEpisode

  public var enabled: Bool
  /// The redacted origin when automatic sync was turned on: a run to another repository pauses.
  public var destination: String?
  public var pause: Pause?
  public var episode: Episode?

  public init(enabled: Bool, destination: String? = nil, pause: Pause? = nil, episode: Episode? = nil) {
    self.enabled = enabled
    self.destination = destination
    self.pause = pause
    self.episode = episode
  }

  /// Failures that a later run can fix by itself: a retry, no pause, until the episode is 24 h old.
  public static let transientCodes: Set<String> = [
    ConfigSyncErrorCode.remoteUnreachable, ConfigSyncErrorCode.timedOut, ConfigSyncErrorCode.busy,
    ConfigSyncErrorCode.changedDuringRun, ConfigSyncErrorCode.pushRejected, ConfigSyncErrorCode.behindRemote,
  ]

  public static let transientLimit: TimeInterval = 24 * 60 * 60
}

/// Automatic sync stopped and waits for the user.
nonisolated public struct ConfigSyncAutoSyncPause: Codable, Equatable, Sendable {
  public var code: String
  public var message: String
  public var since: Date

  public init(code: String, message: String, since: Date) {
    self.code = code
    self.message = message
    self.since = since
  }

  enum CodingKeys: String, CodingKey {
    case code
    case message
    case since
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    code = try container.decode(String.self, forKey: .code)
    message = try container.decode(String.self, forKey: .message)
    since = try ConfigSyncDate.decode(container, .since)
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(code, forKey: .code)
    try container.encode(message, forKey: .message)
    try container.encode(ConfigSyncDate.string(since), forKey: .since)
  }
}

/// One failure episode: from the first failed automatic run to a successful `sync`. It holds the
/// one notification of the episode.
nonisolated public struct ConfigSyncAutoSyncEpisode: Codable, Equatable, Sendable {
  public var since: Date
  public var notified: Bool

  public init(since: Date, notified: Bool) {
    self.since = since
    self.notified = notified
  }

  enum CodingKeys: String, CodingKey {
    case since
    case notified
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    since = try ConfigSyncDate.decode(container, .since)
    notified = try container.decode(Bool.self, forKey: .notified)
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(ConfigSyncDate.string(since), forKey: .since)
    try container.encode(notified, forKey: .notified)
  }
}

/// The result of one automatic run.
nonisolated public enum AutomaticSyncOutcome: Equatable, Sendable {
  public enum SkipReason: Equatable, Sendable {
    case notConnected
    case disabled
    case paused
    /// A merge, a rebase or an unmerged file: the user is in the middle of it.
    case gitWork
  }

  case skipped(SkipReason)
  case synced(SyncTransferPayload)
  /// A transient failure: try again later.
  case retry(code: String)
  /// Automatic sync stopped. `notify` is true for the first pause of the episode only.
  case paused(code: String, message: String, notify: Bool)
}

/// What the local check finds to send, without the network and without the lock. Only an edit
/// that is not committed yet is the work of the user for sure: a clean tree with commits ahead is
/// also what a manual pull leaves, so a change event does not send it (the next remote refresh does).
nonisolated public enum SyncLocalCheck: Equatable, Sendable {
  /// A changed path that is not committed.
  case edited
  /// A clean tree with commits ahead of the cache ref.
  case committed
  /// A clean tree with no commit ahead, also a clean tree without a commit.
  case nothing
  /// Commits without a cache ref to compare with, or a failed check: only a run can tell.
  case unknown
}

/// The automatic sync state of `sync.json` and the folder, read without the network and the lock.
nonisolated public struct AutomaticSyncSnapshot: Equatable, Sendable {
  public var isConnected: Bool
  public var autoSync: ConfigSyncAutoSync?
  /// A merge that a sync stopped in, with a valid record.
  public var hasSyncConflict: Bool
  /// Any Git operation or unmerged file in the folder.
  public var hasGitWork: Bool
  /// The last run from the app or the CLI: the engine sees manual runs and recoveries in it.
  public var lastRun: SyncLastRun?

  public init(
    isConnected: Bool, autoSync: ConfigSyncAutoSync?, hasSyncConflict: Bool, hasGitWork: Bool,
    lastRun: SyncLastRun? = nil
  ) {
    self.isConnected = isConnected
    self.autoSync = autoSync
    self.hasSyncConflict = hasSyncConflict
    self.hasGitWork = hasGitWork
    self.lastRun = lastRun
  }

  public static let notConnected = Self(isConnected: false, autoSync: nil, hasSyncConflict: false, hasGitWork: false)

  public var isEnabled: Bool { isConnected && autoSync?.enabled == true }

  /// The Settings badge and the paused headline: only with automatic sync on (S5, R8).
  public var needsAttention: Bool { isEnabled && (autoSync?.pause != nil || hasSyncConflict) }
}

nonisolated enum ConfigSyncDate {
  static func string(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

  static func decode<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) throws -> Date {
    let stamp = try container.decode(String.self, forKey: key)
    guard let date = ISO8601DateFormatter().date(from: stamp) else {
      throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Not ISO 8601.")
    }
    return date
  }
}

extension ConfigSync {
  /// One automatic `sync`. It checks again under the lock that automatic sync may run: it is on and
  /// not paused, the origin is the one that the user turned it on for, and no Git work is in the
  /// folder. It never approves a finding and never finishes a merge.
  public func automaticSync(now: @Sendable () -> Date = Date.init) async throws -> AutomaticSyncOutcome {
    let lock: ConfigSyncLock
    do {
      lock = try ConfigSyncLock(paths: paths)
    } catch {
      return .retry(code: ConfigSyncErrorCode.busy)
    }
    defer { withExtendedLifetime(lock) {} }
    guard var state = try? loadState(), state.backend == GitConfigSyncBackend.id, state.git != nil else {
      return .skipped(.notConnected)
    }
    guard let auto = state.autoSync, auto.enabled else { return .skipped(.disabled) }
    guard auto.pause == nil else { return .skipped(.paused) }
    let backend = git
    let unmerged = (try? await backend.unmergedPaths()) ?? []
    guard backend.gitOperation() == nil, unmerged.isEmpty else { return .skipped(.gitWork) }
    let origin = try? await backend.origin().map(ConfigSyncGitRemote.redacted)
    guard origin != nil, origin == auto.destination else {
      let outcome = Self.pause(
        &state, code: ConfigSyncErrorCode.originChanged,
        message: "The repository address of the settings folder changed. Resume to sync with the new address.",
        now: now())
      try? state.save(to: paths.state)
      return outcome
    }

    var outcome = AutomaticSyncOutcome.retry(code: ConfigSyncErrorCode.failed)
    do {
      let payload = try await recordingLocked(
        SyncTransferAction.sync.rawValue, dryRun: false, state: &state,
        adjust: { state, error in
          guard let error else { return }
          let failure = error as? ConfigSyncError
          let code = failure?.code ?? ConfigSyncErrorCode.failed
          let message = failure?.message ?? "The sync did not finish."
          outcome = Self.failed(&state, code: code, message: message, now: now())
        },
        { state in try await backend.transfer(.sync, dryRun: false, allowFindings: false, state: &state) })
      return .synced(payload)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      return outcome
    }
  }

  /// Turns automatic sync on for the current origin, or off. Off also ends a pause and an episode.
  public func setAutomaticSync(_ enabled: Bool) async throws {
    let lock = try ConfigSyncLock(paths: paths)
    defer { withExtendedLifetime(lock) {} }
    guard var state = try loadState(), state.backend == GitConfigSyncBackend.id, state.git != nil else {
      throw GitConfigSyncBackend.notConnected()
    }
    let origin = enabled ? try await git.origin().map(ConfigSyncGitRemote.redacted) : nil
    state.autoSync = ConfigSyncAutoSync(enabled: enabled, destination: origin)
    try state.save(to: paths.state)
  }

  /// **Resume Automatic Sync**: ends the pause, not the episode, so the episode does not notify again.
  /// It checks the folder under the lock: while Git work is there, the pause stays. Resume is also
  /// the consent to the current origin, which `ORIGIN_CHANGED` asks for.
  public func resumeAutomaticSync() async throws {
    let lock = try ConfigSyncLock(paths: paths)
    defer { withExtendedLifetime(lock) {} }
    guard var state = try loadState(), state.autoSync?.pause != nil else { return }
    let backend = git
    let unmerged = try await backend.unmergedPaths()
    guard backend.gitOperation() == nil, unmerged.isEmpty else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.gitOperationInProgress,
        "A merge or another Git operation is in progress in the settings folder. Finish or undo it first.")
    }
    state.autoSync?.pause = nil
    state.autoSync?.destination = try await backend.origin().map(ConfigSyncGitRemote.redacted)
    try state.save(to: paths.state)
  }

  /// A pause that the app decides (the loop breaker). `true` when it is the first of its episode.
  public func pauseAutomaticSync(code: String, message: String, now: Date = Date()) throws -> Bool {
    let lock = try ConfigSyncLock(paths: paths)
    defer { withExtendedLifetime(lock) {} }
    guard var state = try loadState(), state.autoSync?.enabled == true else { return false }
    let outcome = Self.pause(&state, code: code, message: message, now: now)
    try state.save(to: paths.state)
    if case .paused(_, _, let notify) = outcome { return notify }
    return false
  }

  public func automaticSnapshot() async -> AutomaticSyncSnapshot {
    guard let state = try? loadState(), state.backend == GitConfigSyncBackend.id, state.git != nil else {
      return .notConnected
    }
    let backend = git
    let unmerged = (try? await backend.unmergedPaths()) ?? []
    let operation = backend.gitOperation()
    let conflict = operation == "merge" ? (try? await backend.validPendingConflict(state.pendingConflict)) ?? nil : nil
    return AutomaticSyncSnapshot(
      isConnected: true, autoSync: state.autoSync, hasSyncConflict: conflict != nil,
      hasGitWork: operation != nil || !unmerged.isEmpty, lastRun: state.lastRun)
  }

  /// Whether a change in `config/` left something to send.
  public func localCheck() async -> SyncLocalCheck {
    guard let state = try? loadState(), let branch = state.git?.branch else { return .nothing }
    let backend = git
    guard let changed = try? await backend.changedPaths() else { return .unknown }
    if !changed.isEmpty { return .edited }
    guard let head = try? await backend.git(["rev-parse", "--verify", "--quiet", "HEAD"]) else { return .unknown }
    // A clean folder without a commit has nothing to send.
    guard head.succeeded else { return .nothing }
    let cache = GitConfigSyncBackend.cacheRef(branch)
    guard let ahead = try? await backend.git(["rev-list", "--count", "\(cache)..HEAD"]), ahead.succeeded else {
      return .unknown
    }
    return (Int(ahead.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1) > 0 ? .committed : .nothing
  }

  /// Rules of `sync.json` after each recorded run: a successful `sync` ends the episode and the
  /// pause; Undo the Pull with automatic sync on pauses it, so that it does not make the same
  /// conflict again.
  static func applyAutomaticRules(action: String, succeeded: Bool, state: inout ConfigSyncState) {
    guard succeeded, action == SyncTransferAction.sync.rawValue, state.autoSync != nil else { return }
    state.autoSync?.pause = nil
    state.autoSync?.episode = nil
  }

  /// An abort that ended a merge, with automatic sync on: the pause says so (it replaces the
  /// conflict reason), and the episode keeps its one notification. An abort with no merge changes
  /// nothing.
  static func pauseAfterUndo(_ state: inout ConfigSyncState) {
    guard state.autoSync?.enabled == true else { return }
    state.autoSync?.pause = ConfigSyncAutoSync.Pause(
      code: ConfigSyncErrorCode.pullUndone,
      message: "You undid a pull. Automatic sync waits until you sync again or resume it.", since: Date())
  }

  private static func failed(
    _ state: inout ConfigSyncState, code: String, message: String, now: Date
  ) -> AutomaticSyncOutcome {
    guard ConfigSyncAutoSync.transientCodes.contains(code) else {
      return pause(&state, code: code, message: message, now: now)
    }
    let episode = state.autoSync?.episode ?? ConfigSyncAutoSync.Episode(since: now, notified: false)
    state.autoSync?.episode = episode
    guard now.timeIntervalSince(episode.since) >= ConfigSyncAutoSync.transientLimit else {
      return .retry(code: code)
    }
    return pause(&state, code: code, message: message, now: now)
  }

  private static func pause(
    _ state: inout ConfigSyncState, code: String, message: String, now: Date
  ) -> AutomaticSyncOutcome {
    var episode = state.autoSync?.episode ?? ConfigSyncAutoSync.Episode(since: now, notified: false)
    let notify = !episode.notified
    episode.notified = true
    state.autoSync?.episode = episode
    state.autoSync?.pause = ConfigSyncAutoSync.Pause(code: code, message: message, since: now)
    return .paused(code: code, message: message, notify: notify)
  }
}
