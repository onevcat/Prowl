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
    return try await git.setup(request, previous: try loadState(), trash: trash)
  }

  /// `pull`, `push` or `sync`. A real run records `last_run` and the state that it changed (also a
  /// conflict) in `sync.json`, also when it fails; a dry run writes nothing.
  public func transfer(
    _ action: SyncTransferAction, dryRun: Bool, allowFindings: Bool = false, approvedPushFindings: [SyncFinding] = []
  ) async throws -> SyncTransferPayload {
    try await recording(action.rawValue, dryRun: dryRun) { state in
      try await git.transfer(
        action, dryRun: dryRun, allowFindings: allowFindings, approvedPushFindings: approvedPushFindings,
        state: &state)
    }
  }

  public func abort(dryRun: Bool) async throws -> SyncAbortPayload {
    try await recording("abort", dryRun: dryRun) { state in
      try await git.abort(dryRun: dryRun, state: &state)
    }
  }

  private func recording<T: Sendable>(
    _ action: String, dryRun: Bool, _ body: (inout ConfigSyncState) async throws -> T
  ) async throws -> T {
    let lock = try ConfigSyncLock(paths: paths)
    defer { withExtendedLifetime(lock) {} }
    guard var state = try loadState(), state.backend == GitConfigSyncBackend.id, state.git != nil else {
      throw GitConfigSyncBackend.notConnected()
    }
    do {
      let value = try await body(&state)
      if !dryRun {
        state.lastRun = SyncLastRun(action: action, finishedAt: Date(), result: "ok", errorCode: nil)
        try state.save(to: paths.state)
      }
      return value
    } catch {
      if !dryRun, !(error is CancellationError) {
        let code = (error as? ConfigSyncError)?.code ?? ConfigSyncErrorCode.failed
        state.lastRun = SyncLastRun(action: action, finishedAt: Date(), result: "failed", errorCode: code)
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

  private func loadState() throws -> ConfigSyncState? {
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
