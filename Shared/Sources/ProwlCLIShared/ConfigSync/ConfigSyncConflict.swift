import Foundation

/// A path that a merge could not combine, with the kind that Git's index stages give.
nonisolated public struct SyncConflictPath: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Equatable, Sendable {
    case bothModified = "both_modified"
    case bothAdded = "both_added"
    case deletedByUs = "deleted_by_us"
    case deletedByThem = "deleted_by_them"
    case addedByUs = "added_by_us"
    case addedByThem = "added_by_them"
    /// A path whose conflict markers stay in the staged file.
    case markersStaged = "markers_staged"
    case other

    /// Stage 1 is the common base, 2 is this Mac, 3 is the remote.
    init(stages: Set<Int>) {
      switch stages {
      case [1, 2, 3]: self = .bothModified
      case [2, 3]: self = .bothAdded
      case [1, 3]: self = .deletedByUs
      case [1, 2]: self = .deletedByThem
      case [2]: self = .addedByUs
      case [3]: self = .addedByThem
      default: self = .other
      }
    }

    var text: String {
      switch self {
      case .bothModified: "changed on both sides"
      case .bothAdded: "added on both sides"
      case .deletedByUs: "deleted on this Mac, changed on the remote"
      case .deletedByThem: "changed on this Mac, deleted on the remote"
      case .addedByUs: "added on this Mac"
      case .addedByThem: "added on the remote"
      case .markersStaged: "staged with conflict markers"
      case .other: "conflict"
      }
    }
  }

  public let path: String
  public let kind: Kind

  public init(path: String, kind: Kind) {
    self.path = path
    self.kind = kind
  }
}

/// `error.details` of `MERGE_CONFLICT` (docs-ai 102, "Conflict handoff").
nonisolated public struct SyncConflictDetails: Codable, Equatable, Sendable {
  public let paths: [SyncConflictPath]
  public let continueCommand: String
  public let abortCommand: String
  public let resolvePrompt: String

  public init(paths: [SyncConflictPath], continueCommand: String, abortCommand: String, resolvePrompt: String) {
    self.paths = paths
    self.continueCommand = continueCommand
    self.abortCommand = abortCommand
    self.resolvePrompt = resolvePrompt
  }

  enum CodingKeys: String, CodingKey {
    case paths
    case continueCommand = "continue_command"
    case abortCommand = "abort_command"
    case resolvePrompt = "resolve_prompt"
  }

  /// The details and the prompt for a coding agent. The continue command repeats the action that
  /// stopped, so a resolution after `pull` never pushes.
  public static func make(paths: [SyncConflictPath], action: String, syncPaths: ConfigSyncPaths) -> Self {
    let prefix = syncPaths.commandPrefix()
    let continueCommand = prefix + (action == "sync" ? "prowl sync" : "prowl sync pull")
    let abortCommand = prefix + "prowl sync abort"
    let folder = syncPaths.config.path(percentEncoded: false).trimmingSuffix("/")
    let list = paths.map { "- \($0.path) (\($0.kind.text))" }.joined(separator: "\n")
    let prompt = """
      Resolve the Git merge conflicts in the Prowl settings folder \(folder).

      Conflicted files:
      \(list)

      What the files are:
      - profiles/<uuid>/profile.json: one Agent Profile (JSON).
      - profiles/index.json: "order" is the order of the profiles in the menu (each ID one time); \
      "did_seed" is true when either side is true.
      - commands.json: the Global custom commands (JSON).
      - workflow-preferences.json: the settings of the workflows (JSON).
      - workflows/*.pwlworkflow: workflow bundles.

      Rules:
      - Keep both sides where you can. Keep valid JSON, and remove all conflict markers.
      - Change only files in \(folder). Do not commit.
      - Stage each resolved file with `git -C \(shellQuoted(folder)) add <file>`, or use \
      `git -C \(shellQuoted(folder)) rm <file>` to accept a deletion.
      - Then run `\(continueCommand)`.

      To undo the pull instead, run `\(abortCommand)`.
      """
    return Self(paths: paths, continueCommand: continueCommand, abortCommand: abortCommand, resolvePrompt: prompt)
  }
}

extension ConfigSyncPaths {
  /// `PROWL_DEBUG_DATA_DIRECTORY=<root> ` when the root is not `~/.prowl`, so that a copied command
  /// acts on the same folder.
  public func commandPrefix(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
    let defaultRoot = home.appending(path: ".prowl").standardizedFileURL.path(percentEncoded: false).trimmingSuffix("/")
    let current = root.path(percentEncoded: false).trimmingSuffix("/")
    guard current != defaultRoot else { return "" }
    return "\(Self.debugDataDirectoryVariable)=\(shellQuoted(current)) "
  }
}

nonisolated func shellQuoted(_ text: String) -> String {
  guard text.contains(where: { !($0.isLetter || $0.isNumber || "/._-~".contains($0)) }) else { return text }
  return "'" + text.replacing("'", with: "'\\''") + "'"
}
