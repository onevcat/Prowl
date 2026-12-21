import Foundation

/// Who asked for a worktree creation, which decides what the Mac shows while it runs and
/// when it ends (docs-ai 013.003).
nonisolated enum WorktreeCreationOrigin: Equatable, Sendable {
  /// The person on the Mac (menu, sidebar, creation panel). The pending row is selected,
  /// the first tab takes the focus, and a failure shows in an alert.
  case interactive
  /// A caller that waits for the outcome (`prowl worktree create`). No alert, and the
  /// selection, the focus and the front window stay as they are.
  case background(UUID)
}

/// Why a worktree creation did not make a worktree. A caller maps the case to its error
/// code; the localized text of the alert is not a contract.
nonisolated enum WorktreeCreationFailure: Equatable, Sendable {
  case repositoryNotFound
  /// The repository is a plain folder or a workspace: it has no worktrees.
  case notGitRepository
  case repositoryBeingRemoved
  /// Each default name is in use.
  case noAvailableName
  /// The branch name is empty, has a space, or is not a valid Git branch name.
  case branchNameInvalid
  /// The repository has a branch or a worktree with the name.
  case branchAlreadyExists
  /// The base ref names no commit. Nothing was created.
  case baseRefNotFound(String)
  /// Git, the placement, or the copy of files failed, with the description of the error.
  case creationFailed(String)
}

/// What a background worktree creation did.
nonisolated enum WorktreeCreationOutcome: Equatable, Sendable {
  struct Created: Equatable, Sendable {
    /// The worktree as the creation returned it. Once `isLoaded` is true, the worktree as
    /// the live load lists it: its ID is the ID that the app keeps.
    var worktree: Worktree
    let repositoryID: Repository.ID
    /// The ref that the branch started at; empty for `HEAD`.
    let baseRef: String
    /// The message of the fetch that failed before the creation; nil when no fetch failed.
    let fetchFailure: String?
    /// True when a live load after the creation listed the worktree.
    var isLoaded = false
  }

  case created(Created)
  /// `outputTail` holds the last lines that the creation printed, oldest first.
  /// `keptBranch` is a branch that can remain after the cleanup: one that this attempt
  /// made and the cleanup did not delete, or one that git can have made when the attempt
  /// does not know the result of `git branch`. Nil when no branch of the attempt remains.
  case failed(WorktreeCreationFailure, outputTail: [String], keptBranch: String? = nil)

  /// The lines of output that a failure keeps.
  static let outputTailLimit = 20
}

/// What a creation attempt knows about the branch that it asked git to make.
nonisolated enum WorktreeCreationBranch: Equatable, Sendable {
  /// `git branch` made it in this attempt, at `commit`. The cleanup deletes it.
  case created(name: String, commit: String)
  /// The attempt does not know whether git made it (the connection dropped). The cleanup
  /// keeps it, and the failure names it.
  case unconfirmed(String)

  var name: String {
    switch self {
    case .created(let name, _), .unconfirmed(let name): name
    }
  }
}

/// The branch name that one worktree creation holds in its repository.
nonisolated struct WorktreeCreationReservation: Equatable, Sendable {
  let repositoryID: Repository.ID
  /// Lowercased, as branch names compare. Nil until Prowl has made the name of a creation
  /// without one.
  var name: String?
  /// True only after validation, when Git can list the checkout before the copy or cleanup ends.
  var hidesCheckout = false
}
