import Darwin
import Foundation

/// The folders and files of config sync under one data root (docs-ai 102).
nonisolated public struct ConfigSyncPaths: Equatable, Sendable {
  /// The data root, normally `~/.prowl`.
  public let root: URL

  public init(root: URL) {
    self.root = root.standardizedFileURL
  }

  /// The portable folder that the backend syncs.
  public var config: URL { root.appending(path: "config", directoryHint: .isDirectory) }
  /// The machine-local record of the sync choice.
  public var state: URL { root.appending(path: "sync.json", directoryHint: .notDirectory) }
  /// The settings file of Prowl before docs-ai 101. The app reads it once and splits it.
  public var legacyUserSettings: URL { root.appending(path: "global.user.json", directoryHint: .notDirectory) }
  /// The machine-local settings file. The app writes it as the last step of the split, so it
  /// records that this Mac is migrated.
  public var localSettings: URL { root.appending(path: "global.local.json", directoryHint: .notDirectory) }
  /// The lock that lets one sync operation run at a time, in the CLI and in the app.
  public var lock: URL { root.appending(path: "sync.lock", directoryHint: .notDirectory) }

  /// `~/.prowl`. A Debug build reads an absolute `PROWL_DEBUG_DATA_DIRECTORY` first, as the Debug
  /// app does (`ProwlPaths.debugDataDirectory`), so that the two use the same folder.
  public static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> Self {
    #if DEBUG
      if let path = environment[debugDataDirectoryVariable], path.hasPrefix("/") {
        return Self(root: URL(filePath: path, directoryHint: .isDirectory))
      }
    #endif
    let home: URL
    if let override = environment["HOME"], override.hasPrefix("/") {
      home = URL(filePath: override, directoryHint: .isDirectory)
    } else {
      home = FileManager.default.homeDirectoryForCurrentUser
    }
    return Self(root: home.appending(path: ".prowl", directoryHint: .isDirectory))
  }

  public static let debugDataDirectoryVariable = "PROWL_DEBUG_DATA_DIRECTORY"
}

/// `<root>/sync.json`. Setup writes it as its last step; without it, this Mac is not connected.
nonisolated public struct ConfigSyncState: Codable, Equatable, Sendable {
  public static let currentVersion = 1

  public var version: Int
  public var backend: String
  public var git: ConfigSyncGitState?
  public var pendingConflict: ConfigSyncPendingConflict?
  public var lastRun: SyncLastRun?
  /// Automatic sync of the app (S5). A CLI run keeps it and never shows it.
  public var autoSync: ConfigSyncAutoSync?

  public init(
    version: Int = Self.currentVersion, backend: String, git: ConfigSyncGitState?,
    pendingConflict: ConfigSyncPendingConflict? = nil,
    lastRun: SyncLastRun? = nil, autoSync: ConfigSyncAutoSync? = nil
  ) {
    self.version = version
    self.backend = backend
    self.git = git
    self.pendingConflict = pendingConflict
    self.lastRun = lastRun
    self.autoSync = autoSync
  }

  enum CodingKeys: String, CodingKey {
    case version
    case backend
    case git
    case pendingConflict = "pending_conflict"
    case lastRun = "last_run"
    case autoSync = "auto_sync"
  }

  /// `nil` when the file does not exist. A file that exists but cannot be read is an error: the
  /// command must not act as if this Mac were not connected.
  public static func load(from url: URL) throws -> Self? {
    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return nil
    } catch {
      throw unreadable(url)
    }
    do {
      return try JSONDecoder().decode(Self.self, from: data)
    } catch {
      throw unreadable(url)
    }
  }

  public func save(to url: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(self)
    try data.write(to: url, options: [.atomic])
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path(percentEncoded: false))
  }

  private static func unreadable(_ url: URL) -> ConfigSyncError {
    ConfigSyncError(
      ConfigSyncErrorCode.stateUnreadable,
      "Cannot read \(url.path(percentEncoded: false)). Fix or remove the file, then run the command again.")
  }
}

/// The Git part of `sync.json`.
nonisolated public struct ConfigSyncGitState: Codable, Equatable, Sendable {
  public var branch: String
  /// The remote branch was found at least one time. A later absence is a deleted branch, which a
  /// push must not create again.
  public var remoteBranchSeen: Bool
  /// The user chose to merge two independent sets of settings; one unrelated merge is allowed.
  public var firstMerge: Bool

  public init(branch: String, remoteBranchSeen: Bool, firstMerge: Bool) {
    self.branch = branch
    self.remoteBranchSeen = remoteBranchSeen
    self.firstMerge = firstMerge
  }

  enum CodingKeys: String, CodingKey {
    case branch
    case remoteBranchSeen = "remote_branch_seen"
    case firstMerge = "first_merge"
  }
}

nonisolated public struct ConfigSyncPendingConflict: Codable, Equatable, Sendable {
  public var action: String
  public var paths: [String]
  /// `HEAD` and `MERGE_HEAD` of the merge that stopped. The record is valid only for that merge:
  /// after an external abort and a different merge, the continue command falls back to a pull.
  public var head: String?
  public var mergeHead: String?

  public init(action: String, paths: [String], head: String? = nil, mergeHead: String? = nil) {
    self.action = action
    self.paths = paths
    self.head = head
    self.mergeHead = mergeHead
  }

  enum CodingKeys: String, CodingKey {
    case action
    case paths
    case head
    case mergeHead = "merge_head"
  }
}

/// The result of the last sync operation, from the CLI or from Settings.
nonisolated public struct SyncLastRun: Codable, Equatable, Sendable {
  public var action: String
  public var finishedAt: Date
  public var result: String
  public var errorCode: String?

  public init(action: String, finishedAt: Date, result: String, errorCode: String?) {
    self.action = action
    self.finishedAt = finishedAt
    self.result = result
    self.errorCode = errorCode
  }

  enum CodingKeys: String, CodingKey {
    case action
    case finishedAt = "finished_at"
    case result
    case errorCode = "error_code"
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    action = try container.decode(String.self, forKey: .action)
    let stamp = try container.decode(String.self, forKey: .finishedAt)
    guard let date = ISO8601DateFormatter().date(from: stamp) else {
      throw DecodingError.dataCorruptedError(forKey: .finishedAt, in: container, debugDescription: "Not ISO 8601.")
    }
    finishedAt = date
    result = try container.decode(String.self, forKey: .result)
    errorCode = try container.decodeIfPresent(String.self, forKey: .errorCode)
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(action, forKey: .action)
    try container.encode(ISO8601DateFormatter().string(from: finishedAt), forKey: .finishedAt)
    try container.encode(result, forKey: .result)
    try container.encode(errorCode, forKey: .errorCode)
  }
}

/// An exclusive lock on `<root>/sync.lock`, released when the value goes away. A lock that another
/// process holds is `SYNC_BUSY`: the command does not wait.
nonisolated public final class ConfigSyncLock: @unchecked Sendable {
  private let descriptor: Int32

  public init(paths: ConfigSyncPaths) throws {
    try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
    let descriptor = open(paths.lock.path(percentEncoded: false), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.busy, "Cannot open \(paths.lock.path(percentEncoded: false)) (errno \(errno)).")
    }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      close(descriptor)
      throw ConfigSyncError(ConfigSyncErrorCode.busy, "Another sync operation is running. Try again when it ends.")
    }
    self.descriptor = descriptor
  }

  deinit {
    flock(descriptor, LOCK_UN)
    close(descriptor)
  }
}

extension String {
  nonisolated func trimmingSuffix(_ suffix: String) -> String {
    var value = self
    while value.count > 1, value.hasSuffix(suffix) { value.removeLast(suffix.count) }
    return value
  }
}
