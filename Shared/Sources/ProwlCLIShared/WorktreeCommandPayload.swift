import Foundation

/// `worktree create` (docs-ai 013.003): the worktree that the command created.
public struct WorktreeCreateCommandPayload: Codable, Sendable, Equatable {
  /// The new worktree, as `list` describes a worktree. Give `worktree.id` to `create tab`.
  public let worktree: ListCommandWorktree
  /// The ref that the branch started at. Absent when the branch started at `HEAD`.
  public let baseRef: String?
  /// Absent when there is no warning.
  public let warnings: [WorktreeCommandWarning]?

  public init(worktree: ListCommandWorktree, baseRef: String? = nil, warnings: [WorktreeCommandWarning]? = nil) {
    self.worktree = worktree
    self.baseRef = baseRef?.isEmpty == true ? nil : baseRef
    self.warnings = warnings?.isEmpty == true ? nil : warnings
  }

  private enum CodingKeys: String, CodingKey {
    case worktree, warnings
    case baseRef = "base_ref"
  }
}

nonisolated public enum WorktreeCommandWarningCode: String, Codable, Sendable {
  /// `create`: the fetch before the creation failed. The worktree starts at the base ref
  /// as it was.
  case fetchFailed = "fetch_failed"
  /// `archive`: the worktree was archived before the command. Nothing changed, and no
  /// archive script ran.
  case alreadyArchived = "already_archived"
  /// `archive`: the repository has an archive script, and it did not run, because the
  /// worktree is on a remote host.
  case archiveScriptSkipped = "archive_script_skipped"
  /// `archive`: the archive closed panes with an agent that was done, with a result that
  /// nobody viewed in Prowl. The message names the panes.
  case unseenResult = "unseen_result"
}

nonisolated public struct WorktreeCommandWarning: Codable, Sendable, Equatable {
  public let code: WorktreeCommandWarningCode
  public let message: String

  public init(code: WorktreeCommandWarningCode, message: String) {
    self.code = code
    self.message = message
  }
}

/// The `details` of a `worktree create` failure (`WORKTREE_CREATE_FAILED`, or
/// `BRANCH_ALREADY_EXISTS` after `git branch` failed) and of an `ARCHIVE_SCRIPT_FAILED` error.
public struct WorktreeOutputTailDetails: Codable, Sendable, Equatable {
  /// The last lines that the creation or the archive script printed, oldest first; empty
  /// when it printed nothing.
  public let outputTail: [String]
  /// `worktree create` only: the branch of the request that can remain after the
  /// cleanup: Prowl made it and did not delete it, or Prowl does not know whether git made
  /// it. Absent when no such branch remains.
  public let keptBranch: String?
  /// `ARCHIVE_SCRIPT_FAILED` only: the exit code of the archive script. Absent when the
  /// script gave none.
  public let exitCode: Int32?

  public init(outputTail: [String], keptBranch: String? = nil, exitCode: Int32? = nil) {
    self.outputTail = outputTail
    self.keptBranch = keptBranch
    self.exitCode = exitCode
  }

  private enum CodingKeys: String, CodingKey {
    case outputTail = "output_tail"
    case keptBranch = "kept_branch"
    case exitCode = "exit_code"
  }
}

/// The `details` of a `WORKTREE_CREATE_FAILED` error after git created the worktree: Prowl
/// did not load it in time, or its first tab did not open in time. The worktree is on the
/// disk at `path`.
public struct WorktreeCreatedDetails: Codable, Sendable, Equatable {
  /// The folder of the worktree on its own host: this Mac, or `host` for a remote folder.
  public let path: String
  /// The branch of the worktree.
  public let name: String
  /// Always true; it tells these details from other details.
  public let created: Bool
  /// The id of the worktree in the app, for `create tab`. Absent when the app did not load
  /// the worktree; then `path`, with the label of `host` for a remote folder (`label:path`),
  /// names it after the app has loaded it.
  public let id: String?
  /// The host of a remote folder; absent for a worktree on this Mac.
  public let host: ListCommandHost?

  public init(path: String, name: String, id: String? = nil, host: ListCommandHost? = nil) {
    self.path = path
    self.name = name
    self.created = true
    self.id = id
    self.host = host
  }

  /// `label:path` for a remote folder, the path for a local one.
  public var displayPath: String { ListCommandHost.displayPath(path, host: host) }
}

/// The `details` of a `TARGET_NOT_UNIQUE` error: the repositories (`worktree create`,
/// `worktree list`) or the worktrees (`worktree archive`) that the reference names. Each `id` is a reference that
/// names one of them.
public struct WorktreeCandidatesDetails: Codable, Sendable, Equatable {
  public struct Candidate: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    /// `label:path` for a remote folder, the path for a local one.
    public let path: String

    public init(id: String, name: String, path: String) {
      self.id = id
      self.name = name
      self.path = path
    }
  }

  public let candidates: [Candidate]

  public init(candidates: [Candidate]) {
    self.candidates = candidates
  }
}

/// `worktree archive` (docs-ai 013.003): the worktree that the command archived.
public struct WorktreeArchiveCommandPayload: Codable, Sendable, Equatable {
  /// The worktree, as `list` described it before the archive.
  public let worktree: ListCommandWorktree
  /// Absent when there is no warning.
  public let warnings: [WorktreeCommandWarning]?

  public init(worktree: ListCommandWorktree, warnings: [WorktreeCommandWarning]? = nil) {
    self.worktree = worktree
    self.warnings = warnings?.isEmpty == true ? nil : warnings
  }
}

/// One pane of a `WORKTREE_PROTECTED` or `CLOSE_PROTECTED` error: a pane that the command
/// would close, and that Prowl does not close without a confirmation.
public struct WorktreeProtectedPane: Codable, Sendable, Equatable {
  public enum Reason: String, Codable, Sendable {
    /// Text was typed in the pane in the last seconds, or an input method composes text.
    case recentInput = "recent_input"
    /// An agent works or waits for an answer.
    case agentActive = "agent_active"
    /// A command has reported progress to the terminal for at least 10 seconds. A command
    /// that reports no progress never has this reason.
    case longRunningCommand = "long_running_command"
  }

  /// The pane UUID, as `list` gives it.
  public let id: String
  public let tabID: String
  public let reasons: [Reason]

  public init(id: String, tabID: String, reasons: [Reason]) {
    self.id = id
    self.tabID = tabID
    self.reasons = reasons
  }

  private enum CodingKeys: String, CodingKey {
    case id, reasons
    case tabID = "tab_id"
  }
}

/// The `details` of a `WORKTREE_PROTECTED` or `CLOSE_PROTECTED` error: the protected panes.
public struct WorktreeProtectedDetails: Codable, Sendable, Equatable {
  public let panes: [WorktreeProtectedPane]

  public init(panes: [WorktreeProtectedPane]) {
    self.panes = panes
  }
}

/// The `details` of a `WORKTREE_BUSY` error: the operation that holds the worktree.
public struct WorktreeBusyDetails: Codable, Sendable, Equatable {
  public enum Reason: String, Codable, Sendable {
    /// An archive of the worktree runs, for example its archive script.
    case archiving
    case deleting
    /// A `worktree create` that made the worktree has not answered yet.
    case creating
    /// The repository of the worktree leaves Prowl.
    case repositoryRemoving = "repository_removing"
    case mission
  }

  public let reason: Reason

  public let missionIDs: [String]?

  private enum CodingKeys: String, CodingKey {
    case reason
    case missionIDs = "mission_ids"
  }

  public init(reason: Reason, missionIDs: [String]? = nil) {
    self.reason = reason
    self.missionIDs = missionIDs
  }
}

/// The `details` of a `WORKTREE_ARCHIVE_FAILED` error after Prowl archived the worktree: the
/// archived list was not saved, or the terminals of the worktree did not close, in time.
public struct WorktreeArchivedDetails: Codable, Sendable, Equatable {
  public let id: String
  /// The folder of the worktree on its own host.
  public let path: String
  /// The branch of the worktree.
  public let name: String
  /// Always true; it tells these details from other details.
  public let archived: Bool
  /// The host of a remote folder; absent for a worktree on this Mac.
  public let host: ListCommandHost?

  public init(id: String, path: String, name: String, host: ListCommandHost? = nil) {
    self.id = id
    self.path = path
    self.name = name
    self.archived = true
    self.host = host
  }

  /// `label:path` for a remote folder, the path for a local one.
  public var displayPath: String { ListCommandHost.displayPath(path, host: host) }
}

/// `worktree list` (docs-ai 013.003): the worktrees of the loaded Git repositories, in the
/// order of the sidebar.
public struct WorktreeListCommandPayload: Codable, Sendable, Equatable {
  /// The number of items.
  public let count: Int
  public let items: [WorktreeListItem]

  public init(items: [WorktreeListItem]) {
    self.count = items.count
    self.items = items
  }
}

/// One worktree of `worktree list`.
public struct WorktreeListItem: Codable, Sendable, Equatable {
  /// The worktree, as `list` describes a worktree.
  public let worktree: ListCommandWorktree
  /// True for the main worktree of the repository: the folder of the repository itself.
  public let isMain: Bool
  public let archived: Bool
  /// When the worktree was archived, as ISO 8601. Present only when `archived` is true.
  public let archivedAt: String?

  /// A non-nil `archivedAt` makes an archived item.
  public init(worktree: ListCommandWorktree, isMain: Bool, archivedAt: String? = nil) {
    self.worktree = worktree
    self.isMain = isMain
    self.archived = archivedAt != nil
    self.archivedAt = archivedAt
  }

  private enum CodingKeys: String, CodingKey {
    case worktree, archived
    case isMain = "is_main"
    case archivedAt = "archived_at"
  }
}
