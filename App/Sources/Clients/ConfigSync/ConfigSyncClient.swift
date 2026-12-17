import AppKit
import ComposableArchitecture
import Foundation
import ProwlCLIShared

/// A failure of a sync operation, for the Settings page. It keeps the data of a conflict and of a
/// findings stop, which the page shows.
nonisolated struct ConfigSyncFailure: Error, Equatable, Sendable {
  let code: String
  let message: String
  var conflict: SyncConflictDetails?
  var findings: SyncFindingsDetails?

  init(code: String, message: String, conflict: SyncConflictDetails? = nil, findings: SyncFindingsDetails? = nil) {
    self.code = code
    self.message = message
    self.conflict = conflict
    self.findings = findings
  }

  init(_ error: any Error) {
    if let failure = error as? ConfigSyncFailure {
      self = failure
    } else if let error = error as? ConfigSyncError {
      self.init(code: error.code, message: error.message, conflict: error.conflict, findings: error.findings)
    } else {
      self.init(code: ConfigSyncErrorCode.failed, message: error.localizedDescription)
    }
  }
}

/// Settings › Sync (docs-ai 102 S4): the same shared operations, `sync.json` and lock as `prowl
/// sync`. Every call runs Git off the main actor.
struct ConfigSyncClient: Sendable {
  var profileFiles: @Sendable () async -> [SyncProfileFile]
  var moveProfileFile: @Sendable (SyncProfileFile) async throws -> Void
  var status: @Sendable () async throws -> SyncStatusPayload
  /// `setup git`; with `dryRun` it is the probe that Connect runs first.
  var setup: @Sendable (GitSyncSetupRequest) async throws -> SyncSetupPayload
  /// `approved`: the push findings that the user saw in the sheet and chose to send.
  var transfer: @Sendable (_ action: SyncTransferAction, _ approved: [SyncFinding]) async throws -> SyncTransferPayload
  var abort: @Sendable () async throws -> SyncAbortPayload
  var disconnect: @Sendable () async throws -> SyncDisconnectPayload
  /// `gh` is installed and signed in, so **Create a private GitHub repository** can work.
  var gitHubSignedIn: @Sendable () async -> Bool
  /// Conflict details for paths that Git still has unmerged after the page opens again; the kinds
  /// are not known then.
  var conflictDetails: @Sendable (_ paths: [String], _ action: SyncTransferAction) -> SyncConflictDetails
  var reveal: @Sendable (_ relativePath: String?) -> Void
  var copy: @Sendable (String) -> Void

  // Automatic sync (docs-ai 102 S5).
  var automaticSync: @Sendable () async throws -> AutomaticSyncOutcome
  var setAutomaticSync: @Sendable (_ enabled: Bool) async throws -> Void
  var resumeAutomaticSync: @Sendable () async throws -> Void
  /// `true` when the pause is the first of its episode, so it notifies.
  var pauseAutomaticSync: @Sendable (_ code: String, _ message: String) async throws -> Bool
  var automaticSnapshot: @Sendable () async -> AutomaticSyncSnapshot
  var localCheck: @Sendable () async -> SyncLocalCheck
  var changes: @Sendable () -> AsyncStream<ConfigSyncChange>
}

extension ConfigSyncClient: DependencyKey {
  static let liveValue = ConfigSyncClient.live(root: ProwlPaths.baseDirectory)

  static let testValue = ConfigSyncClient(
    profileFiles: { [] },
    moveProfileFile: { _ in throw ConfigSyncFailure(code: "UNIMPLEMENTED", message: "moveProfileFile") },
    status: { unimplementedStatus() },
    setup: { _ in throw ConfigSyncFailure(code: "UNIMPLEMENTED", message: "setup") },
    transfer: { _, _ in throw ConfigSyncFailure(code: "UNIMPLEMENTED", message: "transfer") },
    abort: { throw ConfigSyncFailure(code: "UNIMPLEMENTED", message: "abort") },
    disconnect: { throw ConfigSyncFailure(code: "UNIMPLEMENTED", message: "disconnect") },
    gitHubSignedIn: { false },
    conflictDetails: { paths, action in
      SyncConflictDetails(
        paths: paths.map { SyncConflictPath(path: $0, kind: .other) }, continueCommand: "prowl sync \(action.rawValue)",
        abortCommand: "prowl sync abort", resolvePrompt: "Resolve \(paths.joined(separator: ", ")).")
    },
    reveal: { _ in },
    copy: { _ in },
    automaticSync: { .skipped(.notConnected) },
    setAutomaticSync: { _ in },
    resumeAutomaticSync: {},
    pauseAutomaticSync: { _, _ in false },
    automaticSnapshot: { .notConnected },
    localCheck: { .nothing },
    changes: { AsyncStream { $0.finish() } }
  )

  private nonisolated static func unimplementedStatus() -> SyncStatusPayload {
    SyncStatusPayload(
      state: .notSetUp, configPath: "/", backend: nil, branch: nil, origin: nil, gitOperation: nil, unmergedPaths: [],
      changedPaths: [], fileCount: 0, pending: nil, remote: nil, pendingConflict: nil, lastRun: nil, warnings: [])
  }

  /// The app's own process has the launchd `PATH`, which often misses Homebrew; the common tool
  /// folders are added so that `git` and `gh` resolve as they do in a terminal.
  nonisolated static func environment(_ base: [String: String] = ProcessInfo.processInfo.environment) -> [String:
    String]
  {
    var environment = base
    let extra = ["/opt/homebrew/bin", "/usr/local/bin"]
    let path = (base["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
    environment["PATH"] = (extra.filter { !path.contains($0) } + path).joined(separator: ":")
    return environment
  }

  /// `gitHubCLI` finds `gh` as the other GitHub features do (the login shell `PATH` too), so a
  /// Finder-launched app finds the same `gh` as a terminal.
  nonisolated static func live(
    root: URL, gitHubCLI: @escaping @Sendable () async -> String? = { await resolvedGitHubCLI() }
  ) -> ConfigSyncClient {
    let paths = ConfigSyncPaths(root: root)
    @Sendable func shell() async throws -> ConfigSyncShell {
      try ConfigSyncShell.current(environment: environment(), ghPath: await gitHubCLI())
    }
    @Sendable func sync() async throws -> ConfigSync {
      ConfigSync(paths: paths, shell: try await shell())
    }
    /// For local reads that never use `gh`: no lookup, which can take a login shell.
    @Sendable func localSync() throws -> ConfigSync {
      ConfigSync(paths: paths, shell: try ConfigSyncShell.current(environment: environment()))
    }
    /// Without `sync.json` this Mac is not connected. The check comes before `localSync()`, which
    /// can start `xcode-select` to find Git.
    @Sendable func isConnected() -> Bool {
      FileManager.default.fileExists(atPath: paths.state.path(percentEncoded: false))
    }
    @Sendable func mapped<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
      do {
        return try await body()
      } catch let error as CancellationError {
        throw error
      } catch {
        throw ConfigSyncFailure(error)
      }
    }
    return ConfigSyncClient(
      profileFiles: { paths.profileFiles() },
      moveProfileFile: { file in try await mapped { try await localSync().moveProfileFile(file) } },
      status: { try await mapped { try await sync().status() } },
      setup: { request in try await mapped { try await sync().setupGit(request) } },
      transfer: { action, approved in
        try await mapped { try await sync().transfer(action, dryRun: false, approvedPushFindings: approved) }
      },
      abort: { try await mapped { try await sync().abort(dryRun: false) } },
      disconnect: { try await mapped { try await sync().disconnect(dryRun: false) } },
      gitHubSignedIn: {
        guard let shell = try? await shell(), shell.ghPath != nil else { return false }
        return (try? await shell.gh(["auth", "status", "--hostname", "github.com"]).succeeded) ?? false
      },
      conflictDetails: { unmerged, action in
        SyncConflictDetails.make(
          paths: unmerged.map { SyncConflictPath(path: $0, kind: .other) }, action: action.rawValue, syncPaths: paths)
      },
      reveal: { relativePath in
        let url = relativePath.map { paths.config.appending(path: $0) } ?? paths.config
        Task { @MainActor in NSWorkspace.shared.activateFileViewerSelecting([url]) }
      },
      copy: { text in
        Task { @MainActor in
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(text, forType: .string)
        }
      },
      automaticSync: { try await mapped { try await sync().automaticSync() } },
      setAutomaticSync: { enabled in try await mapped { try await sync().setAutomaticSync(enabled) } },
      resumeAutomaticSync: { try await mapped { try await sync().resumeAutomaticSync() } },
      pauseAutomaticSync: { code, message in
        try await mapped { try await sync().pauseAutomaticSync(code: code, message: message) }
      },
      automaticSnapshot: {
        guard isConnected() else { return .notConnected }
        return (try? await localSync().automaticSnapshot()) ?? .notConnected
      },
      localCheck: {
        guard isConnected() else { return .nothing }
        return (try? await localSync().localCheck()) ?? .unknown
      },
      changes: { ConfigSyncWatch.changes(root: root) }
    )
  }
}

extension ConfigSyncClient {
  @MainActor private static let gitHubResolver = GithubCLIExecutableResolver(
    fallbackExecutableURLs: GithubCLIExecutableResolver.defaultFallbackExecutableURLs())

  /// The resolver rules of `GithubCLIClient`: process `PATH`, the login shell, then fixed folders.
  /// The probe runner bounds each lookup (a stalled login shell ends after 5 seconds), so a missing
  /// `gh` never holds a sync.
  nonisolated static func resolvedGitHubCLI() async -> String? {
    await gitHubCLIPath(shell: .probe(), resolver: await gitHubResolver)
  }

  nonisolated static func gitHubCLIPath(shell: ShellClient, resolver: GithubCLIExecutableResolver) async -> String? {
    try? await resolver.executableURL(shell: shell).path(percentEncoded: false)
  }
}

extension DependencyValues {
  var configSyncClient: ConfigSyncClient {
    get { self[ConfigSyncClient.self] }
    set { self[ConfigSyncClient.self] = newValue }
  }
}
