import Foundation

nonisolated enum MissionCheckFailure: Error, Equatable {
  case occupied
  case openFailed(missionsEnabled: Bool)
  case readFailed
}

/// Why an archive did not archive a worktree. A caller maps the case to its error code; the
/// localized text of an alert is not a contract (docs-ai 013.003).
nonisolated enum WorktreeArchiveFailure: Equatable, Sendable {
  /// The repository or the worktree is not in the app.
  case worktreeNotFound
  /// The target is a plain folder or a workspace: it has no worktrees.
  case notGitRepository
  case mainWorktree
  /// An archive of the worktree runs, for example its archive script.
  case archiving
  case deleting
  case missionInUse([String])
  case missionCheckFailed(MissionCheckFailure)
  /// A creation for a caller that waits (`prowl worktree create`) has made the worktree,
  /// and has not answered yet: it waits for the load or for the first tab.
  case creating
  case repositoryBeingRemoved
  /// The archive script failed. `exitCode` is nil when the script did not start or its
  /// process gave no exit code.
  case scriptFailed(exitCode: Int32?)
  /// The worktree left its archive before the archive ended, for example another flow
  /// deleted it. The result of the archive script was dropped.
  case interrupted
}

/// Whether an archive of a worktree can start now.
nonisolated enum WorktreeArchiveReadiness: Equatable, Sendable {
  case ready
  /// The worktree is in the archived list. Nothing is to do.
  case alreadyArchived
  case refused(WorktreeArchiveFailure)
}

/// What a background archive did. `archived` says that the worktree is in the archived
/// list of the app. The save of that list and the close of the terminals are effects that
/// end later: the caller reads the saved list and the terminal state for them.
nonisolated enum WorktreeArchiveOutcome: Equatable, Sendable {
  struct Archived: Equatable, Sendable {
    /// The worktree was in the archived list before the request.
    var alreadyArchived = false
    /// The repository has an archive script, and it did not run, because the worktree is
    /// on a remote host.
    var skippedArchiveScript = false
  }

  case archived(Archived)
  /// `outputTail` holds the last lines that the archive script printed, oldest first.
  case failed(WorktreeArchiveFailure, outputTail: [String])

  /// The lines of output that a failure keeps.
  static let outputTailLimit = 20
}

/// The background request that owns the archive of a worktree while it runs.
nonisolated struct BackgroundWorktreeArchive: Equatable, Sendable {
  let requestID: UUID
  /// The repository has an archive script that did not run for this worktree.
  var skippedArchiveScript = false
}
