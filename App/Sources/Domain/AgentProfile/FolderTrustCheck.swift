import Foundation

/// The folder trust question that can stop a launch, from the measured facts of docs-ai 103/007.
/// The check only reads the settings of the runtime. It is a hint for the person: a wrong answer
/// must not stop a launch.
nonisolated enum FolderTrustQuestion: Equatable, Sendable {
  /// The answer for this folder also covers each worktree of the repository.
  case oncePerRepository(root: String)
  /// The runtime does not connect a worktree with its repository.
  case perFolder
}

nonisolated struct FolderTrustCheck: Sendable {
  var userHome: URL = FileManager.default.homeDirectoryForCurrentUser
  var environment: [String: String] = ProcessInfo.processInfo.environment
  var read: @Sendable (URL) -> Data? = { try? Data(contentsOf: $0) }
  var exists: @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }

  /// Nil when the runtime does not ask in this folder. Settings that cannot be read count as a
  /// question.
  func question(
    for profile: AgentProfile,
    dedicatedHome: URL?,
    folder: URL,
    repositoryRoot: URL
  ) -> FolderTrustQuestion? {
    let root = Self.path(repositoryRoot)
    switch profile.runtime {
    case .claude:
      let settings = settingsFolder("CLAUDE_CONFIG_DIR", dedicatedHome: dedicatedHome) ?? userHome
      let isTrusted = trustedClaudeFolders(settings).contains { Self.covers($0, root) }
      return isTrusted ? nil : .oncePerRepository(root: root)
    case .codex:
      let settings =
        settingsFolder("CODEX_HOME", dedicatedHome: dedicatedHome) ?? userHome.appending(path: ".codex")
      // An entry that does not trust the folder also answers the question.
      return answeredCodexFolders(settings).contains(root) ? nil : .oncePerRepository(root: root)
    case .copilot:
      let settings =
        settingsFolder("COPILOT_HOME", dedicatedHome: dedicatedHome) ?? userHome.appending(path: ".copilot")
      let isTrusted = trustedCopilotFolders(settings).contains { Self.covers($0, root) }
      return isTrusted ? nil : .oncePerRepository(root: root)
    case .pi:
      return !profile.trustsProjectFolders && hasPiResources(folder) ? .perFolder : nil
    case .droid, .qoder:
      return .perFolder
    default:
      // Oh My Pi and OpenCode never ask. The others have no measured facts.
      return nil
    }
  }

  private func settingsFolder(_ variable: String, dedicatedHome: URL?) -> URL? {
    if let dedicatedHome { return dedicatedHome }
    guard let path = environment[variable], !path.isEmpty else { return nil }
    return URL(filePath: path, directoryHint: .isDirectory)
  }

  private func trustedClaudeFolders(_ settings: URL) -> [String] {
    let projects = json(settings.appending(path: ".claude.json"))?["projects"] as? [String: [String: Any]]
    return (projects ?? [:]).filter { $0.value["hasTrustDialogAccepted"] as? Bool == true }.map(\.key)
  }

  private func trustedCopilotFolders(_ settings: URL) -> [String] {
    json(settings.appending(path: "config.json"))?["trustedFolders"] as? [String] ?? []
  }

  /// Codex writes each entry as its own table: `[projects."<root>"]`, then `trust_level`.
  private func answeredCodexFolders(_ settings: URL) -> Set<String> {
    guard let data = read(settings.appending(path: "config.toml")), let text = String(bytes: data, encoding: .utf8)
    else { return [] }
    var folders: Set<String> = []
    var table: String?
    for line in text.split(whereSeparator: \.isNewline) {
      let line = line.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("[") {
        table = Self.codexProject(line)
      } else if let table, line.prefix(while: { $0 != "=" }).trimmingCharacters(in: .whitespaces) == "trust_level" {
        folders.insert(table)
      }
    }
    return folders
  }

  private static func codexProject(_ line: String) -> String? {
    if let match = line.wholeMatch(of: /\[projects\."((?:[^"\\]|\\.)*)"\]\s*(?:#.*)?/) {
      return String(match.1).replacing("\\\"", with: "\"").replacing("\\\\", with: "\\")
    }
    return line.wholeMatch(of: /\[projects\.'([^']*)'\]\s*(?:#.*)?/).map { String($0.1) }
  }

  private func json(_ file: URL) -> [String: Any]? {
    guard let data = read(file) else { return nil }
    // Copilot starts its file with comment lines.
    return try? JSONSerialization.jsonObject(with: data, options: .json5Allowed) as? [String: Any]
  }

  private func hasPiResources(_ folder: URL) -> Bool {
    if exists(folder.appending(path: ".pi")) { return true }
    var current = folder.standardizedFileURL
    while true {
      if exists(current.appending(path: ".agents/skills")) { return true }
      guard current.pathComponents.count > 1 else { return false }
      current = current.deletingLastPathComponent()
    }
  }

  private static func covers(_ parent: String, _ path: String) -> Bool {
    let parent = parent.count > 1 && parent.hasSuffix("/") ? String(parent.dropLast()) : parent
    return path == parent || path.hasPrefix(parent == "/" ? "/" : parent + "/")
  }

  private static func path(_ url: URL) -> String {
    let path = url.resolvingSymlinksInPath().path(percentEncoded: false)
    return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
  }
}
