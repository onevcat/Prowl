import Foundation

/// `projects suggest` (docs-ai 099): Git repositories next to the projects that the Mac
/// has, not yet added, newest first.
public struct ProjectsSuggestCommandPayload: Codable, Sendable, Equatable {
  public let count: Int
  public let suggestions: [ProjectsSuggestion]

  public init(count: Int, suggestions: [ProjectsSuggestion]) {
    self.count = count
    self.suggestions = suggestions
  }
}

public struct ProjectsSuggestion: Codable, Sendable, Equatable {
  /// The folder of the repository, with links resolved.
  public let path: String
  public let name: String
  /// The folder that holds the repository: the parent of a project that the Mac has.
  public let parentPath: String
  /// The last change of the repository's `.git`, as ISO 8601.
  public let modifiedAt: String?

  public init(path: String, name: String, parentPath: String, modifiedAt: String?) {
    self.path = path
    self.name = name
    self.parentPath = parentPath
    self.modifiedAt = modifiedAt
  }

  private enum CodingKeys: String, CodingKey {
    case path, name
    case parentPath = "parent_path"
    case modifiedAt = "modified_at"
  }
}

/// `folders list` (docs-ai 099): the subfolders of one folder on the Mac. Files are left out.
public struct FoldersListCommandPayload: Codable, Sendable, Equatable {
  /// The folder, with links resolved.
  public let path: String
  /// The home folder of the Mac.
  public let home: String
  /// The folder above `path`; nil at `/`.
  public let parentPath: String?
  /// Sorted as Finder sorts names.
  public let entries: [FoldersListEntry]
  /// The subfolders that are not in `entries` because the folder has more than the limit.
  public let omittedCount: Int

  public init(path: String, home: String, parentPath: String?, entries: [FoldersListEntry], omittedCount: Int) {
    self.path = path
    self.home = home
    self.parentPath = parentPath
    self.entries = entries
    self.omittedCount = omittedCount
  }

  private enum CodingKeys: String, CodingKey {
    case path, home, entries
    case parentPath = "parent_path"
    case omittedCount = "omitted_count"
  }
}

public struct FoldersListEntry: Codable, Sendable, Equatable {
  public let name: String
  /// The subfolder, as `path` plus `name`. A link is not resolved here.
  public let path: String
  /// A Git repository (it has `.git`), or a bare repository.
  public let isRepository: Bool
  /// False when the folder cannot be opened and listed.
  public let isAccessible: Bool
  /// The name starts with a dot.
  public let isHidden: Bool
  /// The Mac already has a project at this folder.
  public let alreadyAdded: Bool
  /// The folder is in a location that macOS protects (Desktop, Documents, Downloads, Library,
  /// a volume), and this listing did not look inside it. A command that names the folder
  /// tries it.
  public let needsMac: Bool

  public init(
    name: String,
    path: String,
    isRepository: Bool,
    isAccessible: Bool,
    isHidden: Bool,
    alreadyAdded: Bool,
    needsMac: Bool
  ) {
    self.name = name
    self.path = path
    self.isRepository = isRepository
    self.isAccessible = isAccessible
    self.isHidden = isHidden
    self.alreadyAdded = alreadyAdded
    self.needsMac = needsMac
  }

  private enum CodingKeys: String, CodingKey {
    case name, path
    case isRepository = "is_repository"
    case isAccessible = "is_accessible"
    case isHidden = "is_hidden"
    case alreadyAdded = "already_added"
    case needsMac = "needs_mac"
  }
}

/// `projects resolve` and `projects add` (docs-ai 099): the project that a folder makes.
public struct ProjectsCommandProject: Codable, Sendable, Equatable {
  /// The path as the caller gave it.
  public let requestedPath: String
  /// The folder that the project has: the repository root for a folder inside a Git
  /// repository, else the folder itself, with links resolved.
  public let root: String
  public let name: String
  /// `git` or `plain`.
  public let kind: String
  /// The Mac had the project before this command.
  public let alreadyAdded: Bool
  /// `projects add` only: the worktree to give `create` for a new session in the project.
  public let worktreeID: String?

  public init(
    requestedPath: String,
    root: String,
    name: String,
    kind: String,
    alreadyAdded: Bool,
    worktreeID: String? = nil
  ) {
    self.requestedPath = requestedPath
    self.root = root
    self.name = name
    self.kind = kind
    self.alreadyAdded = alreadyAdded
    self.worktreeID = worktreeID
  }

  private enum CodingKeys: String, CodingKey {
    case root, name, kind
    case requestedPath = "requested_path"
    case alreadyAdded = "already_added"
    case worktreeID = "worktree_id"
  }
}

/// The `details` of a `FOLDER_NEEDS_MAC` error.
public struct ProjectsFolderNeedsMacDetails: Codable, Sendable, Equatable {
  public enum Reason: String, Codable, Sendable {
    /// macOS refused the read: the person, or a policy, denied Prowl the folder.
    case denied
    /// The read did not return in time: macOS is probably asking on the Mac.
    case noAnswer = "no_answer"
    /// The command did not try the folder, as the caller did not name it (the repository
    /// root, or the Git folder of a linked worktree).
    case notTried = "not_tried"
  }

  /// The protected path that the command could not read.
  public let path: String
  public let reason: Reason

  public init(path: String, reason: Reason) {
    self.path = path
    self.reason = reason
  }
}

/// The `details` of a `PROJECT_TARGET_CHANGED` error.
public struct ProjectsTargetChangedDetails: Codable, Sendable, Equatable {
  public let expectedRoot: String
  /// The root that the folder makes now.
  public let root: String

  public init(expectedRoot: String, root: String) {
    self.expectedRoot = expectedRoot
    self.root = root
  }

  private enum CodingKeys: String, CodingKey {
    case root
    case expectedRoot = "expected_root"
  }
}

/// The `details` of a `PROJECTS_FAILED` error of `projects add` after the Mac stored the
/// project: its load failed, or did not end in time. The project is in the list.
public struct ProjectsAddedDetails: Codable, Sendable, Equatable {
  public let root: String
  public let name: String
  /// Always true; it tells these details from other details.
  public let added: Bool

  public init(root: String, name: String) {
    self.root = root
    self.name = name
    self.added = true
  }
}
