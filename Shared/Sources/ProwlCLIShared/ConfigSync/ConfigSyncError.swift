import Foundation

/// A failure of a config sync operation (docs-ai 102). `code` is the stable error code of the
/// `prowl.cli.sync.v1` contract; `message` tells the user what to do.
nonisolated public struct ConfigSyncError: Error, Equatable, Sendable, CustomStringConvertible {
  public let code: String
  public let message: String
  /// The data of a `MERGE_CONFLICT`: `error.details` in the `prowl.cli.sync.v1` envelope.
  public let conflict: SyncConflictDetails?
  /// The data of `FINDINGS_BLOCK_COMMIT` and `FINDINGS_BLOCK_PUSH`.
  public let findings: SyncFindingsDetails?

  public init(
    _ code: String, _ message: String, conflict: SyncConflictDetails? = nil, findings: SyncFindingsDetails? = nil
  ) {
    self.code = code
    self.message = message
    self.conflict = conflict
    self.findings = findings
  }

  public var description: String { message }
}

nonisolated public enum ConfigSyncErrorCode {
  /// A file or folder operation failed (for example a root that cannot be written).
  public static let failed = "SYNC_FAILED"
  public static let busy = "SYNC_BUSY"
  /// This Mac has the settings file of an earlier Prowl, and this version of the app did not
  /// split it into `config/` yet.
  public static let settingsNotMigrated = "SETTINGS_NOT_MIGRATED"
  public static let notConnected = "SYNC_NOT_CONNECTED"
  public static let stateUnreadable = "SYNC_STATE_UNREADABLE"
  public static let gitNotFound = "GIT_NOT_FOUND"
  public static let gitFailed = "GIT_FAILED"
  public static let ghNotFound = "GH_NOT_FOUND"
  public static let ghFailed = "GH_FAILED"
  public static let timedOut = "SYNC_TIMED_OUT"
  public static let configNotDedicated = "CONFIG_NOT_DEDICATED"
  public static let configInOtherRepository = "CONFIG_IN_OTHER_REPOSITORY"
  public static let gitOperationInProgress = "GIT_OPERATION_IN_PROGRESS"
  public static let mergeInProgress = "MERGE_IN_PROGRESS"
  public static let remoteUnreachable = "REMOTE_UNREACHABLE"
  public static let remotePublic = "REMOTE_PUBLIC"
  public static let branchRequired = "BRANCH_REQUIRED"
  public static let branchNotFound = "BRANCH_NOT_FOUND"
  public static let unexpectedBranch = "UNEXPECTED_BRANCH"
  public static let originMismatch = "ORIGIN_MISMATCH"
  public static let pushURLUnsupported = "PUSH_URL_UNSUPPORTED"
  public static let choiceRequired = "CHOICE_REQUIRED"
  public static let identityMissing = "GIT_IDENTITY_MISSING"
  public static let replaceFailed = "REPLACE_FAILED"
  public static let mergeConflict = "MERGE_CONFLICT"
  public static let resolutionNotStaged = "RESOLUTION_NOT_STAGED"
  public static let remoteBranchMissing = "REMOTE_BRANCH_MISSING"
  public static let behindRemote = "BEHIND_REMOTE"
  public static let pushRejected = "PUSH_REJECTED"
  public static let ignoredFileInTheWay = "IGNORED_FILE_IN_THE_WAY"
  /// A bundled skill link in a synced skills folder has its exclude line, but Git would still store
  /// it (a negation rule or a tracked path). Nothing is committed.
  public static let skillLinkNotIgnored = "SKILL_LINK_NOT_IGNORED"
  public static let findingsBlockCommit = "FINDINGS_BLOCK_COMMIT"
  public static let findingsBlockPush = "FINDINGS_BLOCK_PUSH"
  public static let changedDuringRun = "CONFIG_CHANGED_DURING_RUN"
  /// Automatic sync (app only, never in the CLI contract): the origin is not the one that automatic
  /// sync was turned on for.
  public static let originChanged = "ORIGIN_CHANGED"
  /// Automatic sync: echo pushes repeat, so two writers keep changing the settings.
  public static let autoSyncLoop = "AUTO_SYNC_LOOP"
  /// Automatic sync: the user undid a pull, so it waits for them.
  public static let pullUndone = "PULL_UNDONE"
}
