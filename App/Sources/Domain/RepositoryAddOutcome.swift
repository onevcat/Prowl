import Foundation

/// What an add did with one requested folder (docs-ai 099 A2).
nonisolated struct RepositoryAddOutcome: Equatable, Sendable {
  enum Status: Equatable, Sendable {
    /// The saved list did not have the folder, and now has it.
    case added(PersistedRepositoryEntry)
    /// The saved list already had the folder. The list did not change.
    case alreadyAdded(PersistedRepositoryEntry)
    /// The request did not name a folder.
    case invalid
    /// The folder could not be checked. The message names the path and the cause.
    case failed(String)
  }

  /// The path as the caller gave it.
  let requestedPath: String
  let status: Status

  /// The saved entry, when the folder is in the saved list after the add.
  var entry: PersistedRepositoryEntry? {
    switch status {
    case .added(let entry), .alreadyAdded(let entry): entry
    case .invalid, .failed: nil
    }
  }

  /// The text that the Mac shows when an add from the Mac fails.
  var failureMessage: String? {
    switch status {
    case .added, .alreadyAdded: nil
    case .invalid: String(localized: "\(requestedPath) is not a Git repository.")
    case .failed(let message): message
    }
  }
}

/// Who asked for an add, which decides what the Mac shows when it ends.
nonisolated enum RepositoryAddOrigin: Equatable, Sendable {
  /// The person on the Mac (open panel, drag, Finder, `prowl open`). Failures show in an
  /// alert, and the first new project is selected.
  case interactive
  /// A caller that waits for the outcomes (docs-ai 099 B2). No alert, and the selection,
  /// the focus and the front window stay as they are.
  case background(UUID)
}
