import Foundation

/// The entry point of config sync for the CLI and for Settings (docs-ai 102). Each operation holds
/// `<root>/sync.lock`, so one operation runs at a time.
nonisolated public struct ConfigSync: Sendable {
  public let paths: ConfigSyncPaths
  public let shell: ConfigSyncShell
  /// Moves a folder to the Trash. Tests replace it so that they do not fill the user's Trash.
  public let trash: @Sendable (URL) throws -> Void

  public init(
    paths: ConfigSyncPaths, shell: ConfigSyncShell,
    trash: @escaping @Sendable (URL) throws -> Void = {
      try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }
  ) {
    self.paths = paths
    self.shell = shell
    self.trash = trash
  }

  var git: GitConfigSyncBackend { GitConfigSyncBackend(paths: paths, shell: shell) }

  public func status() async throws -> SyncStatusPayload {
    let lock = try ConfigSyncLock(paths: paths)
    defer { withExtendedLifetime(lock) {} }
    let state = try loadState()
    return try await backend(for: state).status(state: state)
  }

  public func setupGit(_ request: GitSyncSetupRequest) async throws -> SyncSetupPayload {
    let lock = try ConfigSyncLock(paths: paths)
    defer { withExtendedLifetime(lock) {} }
    try requireMigratedSettings()
    return try await git.setup(request, previous: try loadState(), trash: trash)
  }

  /// `pull`, `push` or `sync`. A real run records `last_run` and the state that it changed (also a
  /// conflict) in `sync.json`, also when it fails; a dry run writes nothing.
  public func transfer(
    _ action: SyncTransferAction, dryRun: Bool, allowFindings: Bool = false, approvedPushFindings: [SyncFinding] = []
  ) async throws -> SyncTransferPayload {
    try requireMigratedSettings()
    return try await recording(action.rawValue, dryRun: dryRun) { state in
      try await git.transfer(
        action, dryRun: dryRun, allowFindings: allowFindings, approvedPushFindings: approvedPushFindings,
        state: &state)
    }
  }

  public func abort(dryRun: Bool) async throws -> SyncAbortPayload {
    let lock = try ConfigSyncLock(paths: paths)
    defer { withExtendedLifetime(lock) {} }
    guard var state = try loadState(), state.backend == GitConfigSyncBackend.id, state.git != nil else {
      throw GitConfigSyncBackend.notConnected()
    }
    var aborted = false
    return try await recordingLocked(
      "abort", dryRun: dryRun, state: &state,
      adjust: { state, error in
        if error == nil, aborted { Self.pauseAfterUndo(&state) }
      },
      { state in
        let payload = try await git.abort(dryRun: dryRun, state: &state)
        aborted = payload.aborted
        return payload
      })
  }

  private func recording<T: Sendable>(
    _ action: String, dryRun: Bool, _ body: (inout ConfigSyncState) async throws -> T
  ) async throws -> T {
    let lock = try ConfigSyncLock(paths: paths)
    defer { withExtendedLifetime(lock) {} }
    guard var state = try loadState(), state.backend == GitConfigSyncBackend.id, state.git != nil else {
      throw GitConfigSyncBackend.notConnected()
    }
    return try await recordingLocked(action, dryRun: dryRun, state: &state, body)
  }

  /// The caller holds the lock. `adjust` changes the state before the one save of the run: with
  /// `nil` after a success, with the error after a failure.
  func recordingLocked<T: Sendable>(
    _ action: String, dryRun: Bool, state: inout ConfigSyncState,
    adjust: (inout ConfigSyncState, (any Error)?) -> Void = { _, _ in },
    _ body: (inout ConfigSyncState) async throws -> T
  ) async throws -> T {
    do {
      let value = try await body(&state)
      if !dryRun {
        state.lastRun = SyncLastRun(action: action, finishedAt: Date(), result: "ok", errorCode: nil)
        Self.applyAutomaticRules(action: action, succeeded: true, state: &state)
        adjust(&state, nil)
        try state.save(to: paths.state)
      }
      return value
    } catch {
      if !dryRun, !(error is CancellationError) {
        let code = (error as? ConfigSyncError)?.code ?? ConfigSyncErrorCode.failed
        state.lastRun = SyncLastRun(action: action, finishedAt: Date(), result: "failed", errorCode: code)
        adjust(&state, error)
        try? state.save(to: paths.state)
      }
      throw error
    }
  }

  public func disconnect(dryRun: Bool) throws -> SyncDisconnectPayload {
    let lock = try ConfigSyncLock(paths: paths)
    defer { withExtendedLifetime(lock) {} }
    let exists = FileManager.default.fileExists(atPath: paths.state.path(percentEncoded: false))
    if exists, !dryRun { try FileManager.default.removeItem(at: paths.state) }
    return SyncDisconnectPayload(dryRun: dryRun, configPath: paths.config.path(percentEncoded: false), removed: exists)
  }

  /// The app moves the settings of an earlier Prowl into `config/` at its first launch of this
  /// version (docs-ai 101). That split keeps the files that `config/` has already, so a clone or a
  /// pull before it would hide the settings of this Mac. A CLI after an update can run first.
  func requireMigratedSettings() throws {
    let fileManager = FileManager.default
    guard fileManager.fileExists(atPath: paths.legacyUserSettings.path(percentEncoded: false)),
      !fileManager.fileExists(atPath: paths.localSettings.path(percentEncoded: false))
    else { return }
    throw ConfigSyncError(
      ConfigSyncErrorCode.settingsNotMigrated,
      "Open Prowl once, so that it moves the settings of this Mac to config/. Then run the command again.")
  }

  func loadState() throws -> ConfigSyncState? {
    try ConfigSyncState.load(from: paths.state)
  }

  private func backend(for state: ConfigSyncState?) throws -> any ConfigSyncBackend {
    switch state?.backend {
    case nil, GitConfigSyncBackend.id: return git
    case let other?:
      throw ConfigSyncError(
        ConfigSyncErrorCode.stateUnreadable,
        "sync.json names the backend \(other), which this version of Prowl does not know.")
    }
  }
}
