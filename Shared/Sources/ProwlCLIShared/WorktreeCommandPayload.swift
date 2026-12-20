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
  /// The fetch before the creation failed. The worktree starts at the base ref as it was.
  case fetchFailed = "fetch_failed"
  /// The first tab, which runs the setup script, did not open in time. A tab that the caller
  /// creates now can take its place, and then the setup script does not run.
  case initialTabNotReady = "initial_tab_not_ready"
}

nonisolated public struct WorktreeCommandWarning: Codable, Sendable, Equatable {
  public let code: WorktreeCommandWarningCode
  public let message: String

  public init(code: WorktreeCommandWarningCode, message: String) {
    self.code = code
    self.message = message
  }
}

/// The `details` of a `WORKTREE_CREATE_FAILED` error when git, or the copy of files, failed.
public struct WorktreeCreateFailedDetails: Codable, Sendable, Equatable {
  /// The last lines that the creation printed, oldest first.
  public let outputTail: [String]

  public init(outputTail: [String]) {
    self.outputTail = outputTail
  }

  private enum CodingKeys: String, CodingKey {
    case outputTail = "output_tail"
  }
}

/// The `details` of a `WORKTREE_CREATE_FAILED` error after git created the worktree: Prowl
/// did not show it in time. The worktree is on the disk at `path`.
public struct WorktreeCreatedDetails: Codable, Sendable, Equatable {
  public let path: String
  /// The branch of the worktree.
  public let name: String
  /// Always true; it tells these details from other details.
  public let created: Bool

  public init(path: String, name: String) {
    self.path = path
    self.name = name
    self.created = true
  }
}

/// The `details` of a `TARGET_NOT_UNIQUE` error of `worktree create`: the repositories that
/// the reference names. Each `id` is a reference that names one repository.
public struct WorktreeRepositoryCandidatesDetails: Codable, Sendable, Equatable {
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
