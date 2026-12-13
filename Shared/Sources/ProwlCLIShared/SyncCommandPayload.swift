import Foundation

/// `prowl sync` response data, discriminated by `action` (docs-ai 102).
public enum SyncCommandPayload: Codable, Equatable, Sendable {
  public static let schemaVersion = "prowl.cli.sync.v1"

  case status(SyncStatusPayload)
  case setup(SyncSetupPayload)
  case disconnect(SyncDisconnectPayload)

  public var action: SyncCommandAction {
    switch self {
    case .status: .status
    case .setup: .setup
    case .disconnect: .disconnect
    }
  }

  private enum CodingKeys: String, CodingKey {
    case action
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(SyncCommandAction.self, forKey: .action) {
    case .status: self = .status(try SyncStatusPayload(from: decoder))
    case .setup: self = .setup(try SyncSetupPayload(from: decoder))
    case .disconnect: self = .disconnect(try SyncDisconnectPayload(from: decoder))
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(action, forKey: .action)
    switch self {
    case .status(let payload): try payload.encode(to: encoder)
    case .setup(let payload): try payload.encode(to: encoder)
    case .disconnect(let payload): try payload.encode(to: encoder)
    }
  }
}

public enum SyncCommandAction: String, Codable, Equatable, Sendable {
  case status
  case setup
  case disconnect
}

/// A condition that does not stop the operation but that the user must know.
public struct SyncWarning: Codable, Equatable, Sendable {
  public let code: String
  public let message: String
  public let path: String?

  public init(code: String, message: String, path: String? = nil) {
    self.code = code
    self.message = message
    self.path = path
  }

  public static let linkedContent = "LINKED_CONTENT"
  public static let embeddedRepository = "EMBEDDED_REPOSITORY"
  public static let unexpectedBranch = "UNEXPECTED_BRANCH"
  public static let pushURLUnsupported = "PUSH_URL_UNSUPPORTED"
  public static let visibilityUnknown = "VISIBILITY_UNKNOWN"
}

public enum SyncConnectionState: String, Codable, Equatable, Sendable {
  /// No `config/` repository: setup has not run on this Mac.
  case notSetUp = "not_set_up"
  /// `config/` is a dedicated repository, but `sync.json` does not exist.
  case notConnected = "not_connected"
  case connected
}

public enum SyncRemoteVisibility: String, Codable, Equatable, Sendable {
  case `private`
  case `internal`
  case `public`
  case unknown
}

public struct SyncRemoteStatus: Codable, Equatable, Sendable {
  public enum State: String, Codable, Equatable, Sendable {
    case reachable
    case unreachable
    case noOrigin = "no_origin"
  }

  public let state: State
  public let errorCode: String?
  public let branchExists: Bool?
  public let ahead: Int?
  public let behind: Int?
  public let visibility: SyncRemoteVisibility?

  public init(
    state: State, errorCode: String? = nil, branchExists: Bool? = nil, ahead: Int? = nil, behind: Int? = nil,
    visibility: SyncRemoteVisibility? = nil
  ) {
    self.state = state
    self.errorCode = errorCode
    self.branchExists = branchExists
    self.ahead = ahead
    self.behind = behind
    self.visibility = visibility
  }

  enum CodingKeys: String, CodingKey {
    case state
    case errorCode = "error_code"
    case branchExists = "branch_exists"
    case ahead
    case behind
    case visibility
  }
}

/// Work that the next `prowl sync` does.
public enum SyncPendingWork: String, Codable, Equatable, Sendable {
  case firstPush = "first_push"
  case firstMerge = "first_merge"
}

public struct SyncStatusPayload: Codable, Equatable, Sendable {
  public let state: SyncConnectionState
  public let configPath: String
  public let backend: String?
  public let branch: String?
  public let origin: String?
  /// A Git operation that is in progress in `config/` (`merge`, `rebase`, `cherry_pick`, `revert`, `bisect`).
  public let gitOperation: String?
  public let unmergedPaths: [String]
  public let changedPaths: [String]
  public let fileCount: Int
  public let pending: SyncPendingWork?
  public let remote: SyncRemoteStatus?
  public let pendingConflict: ConfigSyncPendingConflict?
  public let lastRun: SyncLastRun?
  public let warnings: [SyncWarning]

  public init(
    state: SyncConnectionState, configPath: String, backend: String?, branch: String?, origin: String?,
    gitOperation: String?, unmergedPaths: [String], changedPaths: [String], fileCount: Int, pending: SyncPendingWork?,
    remote: SyncRemoteStatus?, pendingConflict: ConfigSyncPendingConflict?, lastRun: SyncLastRun?,
    warnings: [SyncWarning]
  ) {
    self.state = state
    self.configPath = configPath
    self.backend = backend
    self.branch = branch
    self.origin = origin
    self.gitOperation = gitOperation
    self.unmergedPaths = unmergedPaths
    self.changedPaths = changedPaths
    self.fileCount = fileCount
    self.pending = pending
    self.remote = remote
    self.pendingConflict = pendingConflict
    self.lastRun = lastRun
    self.warnings = warnings
  }

  enum CodingKeys: String, CodingKey {
    case state
    case configPath = "config_path"
    case backend
    case branch
    case origin
    case gitOperation = "git_operation"
    case unmergedPaths = "unmerged_paths"
    case changedPaths = "changed_paths"
    case fileCount = "file_count"
    case pending
    case remote
    case pendingConflict = "pending_conflict"
    case lastRun = "last_run"
    case warnings
  }
}

/// What setup did, or, with `dry_run`, would do.
public struct SyncSetupPayload: Codable, Equatable, Sendable {
  public enum Row: String, Codable, Equatable, Sendable {
    /// Clone the remote into `config/` (an empty `config/`, or `--replace-local`).
    case clone
    /// Start a repository in an empty `config/` for an empty remote.
    case initialize
    /// Commit the files of `config/` and connect.
    case commit
  }

  public enum Choice: String, Codable, Equatable, Sendable {
    /// The histories are related, or one side is empty: there is nothing to choose.
    case none
    case merge
    case replace
  }

  public let dryRun: Bool
  public let configPath: String
  public let remote: String
  public let branch: String
  public let remoteEmpty: Bool
  public let visibility: SyncRemoteVisibility
  public let row: Row
  public let choice: Choice
  public let createsRepository: Bool
  public let steps: [String]
  public let warnings: [SyncWarning]

  public init(
    dryRun: Bool, configPath: String, remote: String, branch: String, remoteEmpty: Bool,
    visibility: SyncRemoteVisibility, row: Row, choice: Choice, createsRepository: Bool, steps: [String],
    warnings: [SyncWarning]
  ) {
    self.dryRun = dryRun
    self.configPath = configPath
    self.remote = remote
    self.branch = branch
    self.remoteEmpty = remoteEmpty
    self.visibility = visibility
    self.row = row
    self.choice = choice
    self.createsRepository = createsRepository
    self.steps = steps
    self.warnings = warnings
  }

  enum CodingKeys: String, CodingKey {
    case dryRun = "dry_run"
    case configPath = "config_path"
    case remote
    case branch
    case remoteEmpty = "remote_empty"
    case visibility
    case row
    case choice
    case createsRepository = "creates_repository"
    case steps
    case warnings
  }
}

public struct SyncDisconnectPayload: Codable, Equatable, Sendable {
  public let dryRun: Bool
  public let configPath: String
  /// `sync.json` existed and was (or, with `dry_run`, would be) removed.
  public let removed: Bool

  public init(dryRun: Bool, configPath: String, removed: Bool) {
    self.dryRun = dryRun
    self.configPath = configPath
    self.removed = removed
  }

  enum CodingKeys: String, CodingKey {
    case dryRun = "dry_run"
    case configPath = "config_path"
    case removed
  }
}
