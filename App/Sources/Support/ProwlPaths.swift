import CryptoKit
import Foundation
import ProwlCLIShared

nonisolated enum ProwlPaths {
  /// Isolates live Debug acceptance from personal settings and runtime data.
  static var debugDataDirectory: URL? {
    debugDataDirectory(in: ProcessInfo.processInfo.environment)
  }

  private static func debugDataDirectory(in environment: [String: String]) -> URL? {
    #if DEBUG
      if let path = environment["PROWL_DEBUG_DATA_DIRECTORY"], path.hasPrefix("/") {
        return URL(filePath: path, directoryHint: .isDirectory)
      }
    #endif
    return nil
  }

  static var baseDirectory: URL {
    if let directory = debugDataDirectory { return directory }
    let home = FileManager.default.homeDirectoryForCurrentUser
    let prowlDir = home.appending(path: ".prowl", directoryHint: .isDirectory)
    let legacyDir = home.appending(path: ".supacode", directoryHint: .isDirectory)
    // Migrate from legacy ~/.supacode to ~/.prowl on first access
    if !FileManager.default.fileExists(atPath: prowlDir.path(percentEncoded: false)),
      FileManager.default.fileExists(atPath: legacyDir.path(percentEncoded: false))
    {
      try? FileManager.default.copyItem(at: legacyDir, to: prowlDir)
    }
    return prowlDir
  }

  /// The folder of the coordinators (docs-ai 103.045). Many lists compare with it, so it is read once.
  static let coordinatorDirectory = coordinatorDirectory(in: ProcessInfo.processInfo.environment)

  static func coordinatorDirectory(in environment: [String: String]) -> URL {
    (debugDataDirectory(in: environment) ?? baseDirectory)
      .appending(path: "coordinator", directoryHint: .isDirectory)
      .standardizedFileURL
  }

  static var repositorySettingsDirectory: URL {
    baseDirectory.appending(path: "repo", directoryHint: .isDirectory)
  }

  static var appSupportDirectory: URL {
    if let directory = debugDataDirectory { return directory.appending(path: "app-support") }
    let appSupport =
      FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? baseDirectory
    return
      appSupport
      .appending(path: "com.onevcat.prowl", directoryHint: .isDirectory)
      .standardizedFileURL
  }

  static var cacheDirectory: URL {
    appSupportDirectory.appending(path: "cache", directoryHint: .isDirectory)
  }

  /// The agent-facing documentation set bundled inside the app
  /// (`Prowl.app/Contents/Resources/docs`). Shipped so users and their
  /// AI agents can read the manual straight from the installed app.
  static var bundledDocsURL: URL? {
    Bundle.main.resourceURL?.appending(path: "docs", directoryHint: .isDirectory)
  }

  /// Bundled workflow definitions (`Prowl.app/Contents/Resources/workflows`); absent until the
  /// first built-in ships, which discovery tolerates.
  static var bundledWorkflowsURL: URL? {
    Bundle.main.resourceURL.map(WorkflowSources.bundleDirectory(resourcesURL:))
  }

  static var bundledMirrorRelayURL: URL? {
    Bundle.main.resourceURL?.appending(
      path: "prowl-mirror-relay/prowl-mirror-relay", directoryHint: .notDirectory)
  }

  static var bundledCLIURL: URL? {
    Bundle.main.resourceURL?.appending(
      path: "prowl-cli/prowl",
      directoryHint: .notDirectory
    )
  }

  /// Copilot loads hooks only from a plugin directory on disk, so Prowl ships a static one
  /// inside the bundle (`Prowl.app/Contents/Resources/agent-hooks/copilot`). Its `hooks.json`
  /// resolves the CLI relative to `$COPILOT_PLUGIN_ROOT`, so the directory stays read-only and
  /// needs no per-launch materialization.
  static var bundledCopilotHookPluginURL: URL? {
    Bundle.main.resourceURL?.appending(
      path: "agent-hooks/copilot",
      directoryHint: .isDirectory
    )
  }

  /// Extension files relayed by the Pi-family and OpenCode managed hooks (docs-ai 064.010).
  static var bundledPiHookExtensionURL: URL? { bundledAgentHookFileURL("pi/prowl-hooks.ts") }
  static var bundledOMPHookExtensionURL: URL? { bundledAgentHookFileURL("omp/prowl-hooks.ts") }
  static var bundledOpenCodeHookPluginURL: URL? { bundledAgentHookFileURL("opencode/prowl-hooks.ts") }

  private static func bundledAgentHookFileURL(_ relativePath: String) -> URL? {
    Bundle.main.resourceURL?.appending(path: "agent-hooks/\(relativePath)", directoryHint: .notDirectory)
  }

  static var agentHookForwardingDirectory: URL {
    cacheDirectory.appending(path: "agent-hook-forwarding", directoryHint: .isDirectory)
  }

  /// Per-pane Codex TUI session logs (docs-ai 073). They hold prompt text; see `CodexTUISessionLog`.
  static var codexTUISessionLogDirectory: URL {
    cacheDirectory.appending(path: "codex-tui-sessions", directoryHint: .isDirectory)
  }

  /// On-disk path to the bundled docs index (`docs/README.md`), e.g.
  /// `/Applications/Prowl.app/Contents/Resources/docs/README.md`. `nil` only
  /// if the bundle has no resource directory (should not happen at runtime).
  static var bundledDocsReadmePath: String? {
    bundledDocsURL?
      .appending(path: "README.md", directoryHint: .notDirectory)
      .path(percentEncoded: false)
  }

  /// On-disk path to the bundled docs directory itself.
  static var bundledDocsDirectoryPath: String? {
    bundledDocsURL?.path(percentEncoded: false)
  }

  static var reposDirectory: URL {
    baseDirectory.appending(path: "repos", directoryHint: .isDirectory)
  }

  static var workspacesDirectory: URL {
    baseDirectory.appending(path: "workspaces", directoryHint: .isDirectory)
  }

  static func repositoryDirectory(for rootURL: URL) -> URL {
    let name = repositoryDirectoryName(for: rootURL)
    return reposDirectory.appending(path: name, directoryHint: .isDirectory)
  }

  static func normalizedWorktreeBaseDirectoryPath(
    _ rawPath: String?,
    repositoryRootURL: URL? = nil
  ) -> String? {
    guard let rawPath else {
      return nil
    }
    return PathPolicy.normalizePath(
      rawPath,
      relativeTo: repositoryRootURL,
      resolvingSymlinks: false
    )
  }

  /// Resolves an explicit worktree directory from the dialog's optional name /
  /// path overrides. Returns `nil` when neither is set so callers keep `wt`'s
  /// default `base/<branch>` placement. The path override sets the parent
  /// directory (default: the resolved base); the name override sets the leaf
  /// folder (default: the branch name).
  static func resolvedWorktreeDirectory(
    defaultBaseDirectory: URL,
    repositoryRootURL: URL,
    nameOverride: String?,
    pathOverride: String?,
    branchName: String
  ) -> URL? {
    let trimmedName = nameOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let trimmedPath = pathOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !trimmedName.isEmpty || !trimmedPath.isEmpty else {
      return nil
    }
    return worktreePlacement(
      defaultBaseDirectory: defaultBaseDirectory,
      repositoryRootURL: repositoryRootURL,
      trimmedName: trimmedName,
      trimmedPath: trimmedPath,
      branchName: branchName
    )
  }

  /// Always-concrete counterpart to `resolvedWorktreeDirectory` for the dialog's
  /// live destination preview. Falls back to the default base and branch name
  /// when the overrides are empty.
  static func previewWorktreeDirectory(
    defaultBaseDirectory: URL,
    repositoryRootURL: URL,
    nameOverride: String?,
    pathOverride: String?,
    branchName: String
  ) -> URL {
    worktreePlacement(
      defaultBaseDirectory: defaultBaseDirectory,
      repositoryRootURL: repositoryRootURL,
      trimmedName: nameOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
      trimmedPath: pathOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
      branchName: branchName
    )
  }

  /// Shared base + leaf join for both resolvers. `trimmedName` / `trimmedPath`
  /// are expected pre-trimmed by callers; only the branch-name fallback is
  /// re-trimmed defensively.
  private static func worktreePlacement(
    defaultBaseDirectory: URL,
    repositoryRootURL: URL,
    trimmedName: String,
    trimmedPath: String,
    branchName: String
  ) -> URL {
    let baseURL: URL
    if let normalizedPath = normalizedWorktreeBaseDirectoryPath(
      trimmedPath,
      repositoryRootURL: repositoryRootURL
    ) {
      baseURL = URL(filePath: normalizedPath, directoryHint: .isDirectory).standardizedFileURL
    } else {
      baseURL = defaultBaseDirectory.standardizedFileURL
    }
    let leaf =
      trimmedName.isEmpty
      ? branchName.trimmingCharacters(in: .whitespacesAndNewlines)
      : trimmedName
    guard !leaf.isEmpty else {
      return baseURL
    }
    return baseURL.appending(path: leaf, directoryHint: .isDirectory).standardizedFileURL
  }

  static func worktreeBaseDirectory(
    for repositoryRootURL: URL,
    globalDefaultPath: String?,
    repositoryOverridePath: String?
  ) -> URL {
    let rootURL = repositoryRootURL.standardizedFileURL
    if let repositoryOverridePath = normalizedWorktreeBaseDirectoryPath(
      repositoryOverridePath,
      repositoryRootURL: rootURL
    ) {
      return PathPolicy.normalizeURL(
        URL(filePath: repositoryOverridePath, directoryHint: .isDirectory),
        resolvingSymlinks: false
      )
    }
    if let globalDefaultPath = normalizedWorktreeBaseDirectoryPath(globalDefaultPath) {
      return PathPolicy.normalizeURL(
        URL(filePath: globalDefaultPath, directoryHint: .isDirectory),
        resolvingSymlinks: false
      )
      .appending(path: repositoryDirectoryName(for: rootURL), directoryHint: .isDirectory)
      .standardizedFileURL
    }
    return repositoryDirectory(for: rootURL)
  }

  static func exampleWorktreePath(
    for repositoryRootURL: URL,
    globalDefaultPath: String?,
    repositoryOverridePath: String?,
    branchName: String = "swift-otter"
  ) -> String {
    worktreeBaseDirectory(
      for: repositoryRootURL,
      globalDefaultPath: globalDefaultPath,
      repositoryOverridePath: repositoryOverridePath
    )
    .appending(path: branchName, directoryHint: .isDirectory)
    .standardizedFileURL
    .path(percentEncoded: false)
  }

  static var settingsURL: URL {
    baseDirectory.appending(path: "settings.json", directoryHint: .notDirectory)
  }

  static var userGlobalSettingsURL: URL {
    baseDirectory.appending(path: "global.user.json", directoryHint: .notDirectory)
  }

  /// The portable user data folder (docs-ai 101): `~/.prowl/config/`. A user can back up,
  /// commit or sync this folder; all other files in `~/.prowl/` are valid on this Mac only.
  static var configDirectory: URL {
    baseDirectory.appending(path: "config", directoryHint: .isDirectory)
  }

  /// The portable folder of one Agent Profile. Its icon image is here, next to
  /// `profile.json`, so that it syncs with the profile.
  static func agentProfileConfigDirectory(for id: UUID) -> URL {
    configDirectory.appending(path: "profiles/\(id.uuidString)", directoryHint: .isDirectory)
  }

  /// The user's workflows, in the portable config folder (docs-ai 101). The folder of
  /// earlier builds, `~/.prowl/workflows`, is the answer until `migrateUserWorkflows` moves it.
  static var userWorkflowsDirectory: URL {
    WorkflowSources.userDirectory(prowlDirectory: baseDirectory)
  }

  /// Moves `~/.prowl/workflows` into the config folder. A failure is not fatal: the old
  /// folder stays in use.
  static func migrateUserWorkflows() {
    // The unit tests run inside the app: they must not move the user's real folder.
    let environment = ProcessInfo.processInfo.environment
    guard
      !["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"].contains(where: {
        environment[$0] != nil
      })
    else { return }
    do {
      try WorkflowSources.migrateUserDirectory(prowlDirectory: baseDirectory)
    } catch {
      ProwlLogger("Settings").warning("Unable to move the workflows folder into the config folder.", error: error)
    }
  }

  /// Base for account-bound agent profile homes: `~/.prowl/agent-profiles/`.
  /// Chosen over Application Support to keep the path free of spaces handed
  /// to third-party CLIs (docs-ai 053).
  static var agentProfileHomesDirectory: URL {
    baseDirectory.appending(path: "agent-profiles", directoryHint: .isDirectory)
  }

  static var repositorySnapshotURL: URL {
    cacheDirectory.appending(path: "repository-snapshot.json", directoryHint: .notDirectory)
  }

  static var terminalLayoutSnapshotURL: URL {
    cacheDirectory.appending(path: "terminal-layout-snapshot.json", directoryHint: .notDirectory)
  }

  static var hostProfilesURL: URL {
    baseDirectory.appending(path: "hosts.json", directoryHint: .notDirectory)
  }

  static var repositoryEntriesURL: URL {
    baseDirectory.appending(path: "repository-entries.json", directoryHint: .notDirectory)
  }

  static var repositoryAppearancesURL: URL {
    baseDirectory.appending(path: "repository-appearances.json", directoryHint: .notDirectory)
  }

  static var sidebarLayoutURL: URL {
    baseDirectory.appending(path: "sidebar-layout.json", directoryHint: .notDirectory)
  }

  /// Images that the user imported as sidebar group icons (docs-ai 086).
  static var groupIconsDirectory: URL {
    baseDirectory.appending(path: "group-icons", directoryHint: .isDirectory)
  }

  /// Directory where user-imported repository icon images live, scoped
  /// per-repo so cleanup is automatic when the per-repo settings
  /// directory is removed.
  static func repositoryIconsDirectory(for rootURL: URL) -> URL {
    repositorySettingsDirectory(for: .local(rootURL))
      .appending(path: "icons", directoryHint: .isDirectory)
  }

  /// Icons imported before the settings directory was keyed by location. They
  /// are read in place, never moved: two repositories with one basename may
  /// share them.
  static func legacyRepositoryIconsDirectory(for rootURL: URL) -> URL {
    basenameRepositorySettingsDirectory(for: rootURL)
      .appending(path: "icons", directoryHint: .isDirectory)
  }

  /// Resolved file URL for a stored icon filename. The filename is the
  /// only thing persisted in `RepositoryAppearance` so that moving a
  /// repository (or renaming its directory) leaves the artifact alone.
  static func repositoryIconFileURL(filename: String, repositoryRootURL rootURL: URL) -> URL {
    iconFileURL(
      filename: filename,
      in: repositoryIconsDirectory(for: rootURL),
      fallback: legacyRepositoryIconsDirectory(for: rootURL)
    )
  }

  /// The file in `directory`, or in `fallback` when only `fallback` holds it.
  static func iconFileURL(filename: String, in directory: URL, fallback: URL?) -> URL {
    let primary = directory.appending(path: filename, directoryHint: .notDirectory)
    guard let fallback,
      !FileManager.default.fileExists(atPath: primary.path(percentEncoded: false))
    else {
      return primary
    }
    let secondary = fallback.appending(path: filename, directoryHint: .notDirectory)
    return FileManager.default.fileExists(atPath: secondary.path(percentEncoded: false)) ? secondary : primary
  }

  static func migrateLegacyCacheFilesIfNeeded(
    fileManager: FileManager = .default,
    legacyDirectory: URL? = nil,
    cacheDirectory: URL? = nil
  ) throws {
    let sourceDirectory = (legacyDirectory ?? baseDirectory).standardizedFileURL
    let destinationDirectory = (cacheDirectory ?? self.cacheDirectory).standardizedFileURL
    try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

    let fileNames = [
      "repository-snapshot.json",
      "terminal-layout-snapshot.json",
    ]

    for name in fileNames {
      let legacyURL = sourceDirectory.appending(path: name, directoryHint: .notDirectory)
      let destinationURL = destinationDirectory.appending(path: name, directoryHint: .notDirectory)
      guard !fileManager.fileExists(atPath: destinationURL.path(percentEncoded: false)) else {
        continue
      }
      guard fileManager.fileExists(atPath: legacyURL.path(percentEncoded: false)) else {
        continue
      }
      do {
        try fileManager.moveItem(at: legacyURL, to: destinationURL)
      } catch {
        try fileManager.copyItem(at: legacyURL, to: destinationURL)
        try? fileManager.removeItem(at: legacyURL)
      }
    }
  }

  static func repositorySettingsURL(for rootURL: URL) -> URL {
    repositorySettingsURL(for: .local(rootURL))
  }

  static func repositorySettingsURL(for location: RepositoryLocation) -> URL {
    repositorySettingsDirectory(for: location)
      .appending(path: "prowl.json", directoryHint: .notDirectory)
  }

  static func userRepositorySettingsURL(for rootURL: URL) -> URL {
    userRepositorySettingsURL(for: .local(rootURL))
  }

  static func userRepositorySettingsURL(for location: RepositoryLocation) -> URL {
    repositorySettingsDirectory(for: location)
      .appending(path: "prowl.user.json", directoryHint: .notDirectory)
  }

  /// Settings files of earlier builds for `location`. Remote repositories
  /// have none: they did not exist before the settings directory was keyed
  /// by location.
  static func legacyRepositorySettingsURLs(for location: RepositoryLocation) -> [URL] {
    location.localURL.map(legacyRepositorySettingsURLs(for:)) ?? []
  }

  static func legacyUserRepositorySettingsURLs(for location: RepositoryLocation) -> [URL] {
    location.localURL.map(legacyUserRepositorySettingsURLs(for:)) ?? []
  }

  /// Repository settings files of earlier builds, in load order. They live in
  /// the directory named after the basename only, which two repositories with
  /// one name share, so loading copies them and never moves them.
  static func legacyRepositorySettingsURLs(for rootURL: URL) -> [URL] {
    [
      basenameRepositorySettingsDirectory(for: rootURL)
        .appending(path: "prowl.json", directoryHint: .notDirectory),
      legacyRepositorySettingsURL(for: rootURL),
    ]
  }

  static func legacyUserGlobalSettingsURLs(for url: URL) -> [URL] {
    // An explicitly injected, unrelated filename must not read personal settings.
    guard url.lastPathComponent == "global.user.json" else { return [] }
    return [url.deletingLastPathComponent().appending(path: "global.onevcat.json", directoryHint: .notDirectory)]
  }

  /// User repository settings files of earlier builds, in load order (see
  /// `legacyRepositorySettingsURLs(for:)`).
  static func legacyUserRepositorySettingsURLs(for rootURL: URL) -> [URL] {
    let directory = basenameRepositorySettingsDirectory(for: rootURL)
    return [
      directory.appending(path: "prowl.user.json", directoryHint: .notDirectory),
      directory.appending(path: "prowl.onevcat.json", directoryHint: .notDirectory),
      legacyUserRepositorySettingsURL(for: rootURL),
    ]
  }

  /// Legacy location: ~/.prowl/repo/<name>/supacode.json (pre-rename)
  static func legacyRepositorySettingsURL(for rootURL: URL) -> URL {
    basenameRepositorySettingsDirectory(for: rootURL)
      .appending(path: "supacode.json", directoryHint: .notDirectory)
  }

  /// Legacy location: ~/.prowl/repo/<name>/supacode.onevcat.json (pre-rename)
  static func legacyUserRepositorySettingsURL(for rootURL: URL) -> URL {
    basenameRepositorySettingsDirectory(for: rootURL)
      .appending(path: "supacode.onevcat.json", directoryHint: .notDirectory)
  }

  /// Legacy location: <repo-root>/supacode.json (original upstream location)
  static func originalLegacyRepositorySettingsURL(for rootURL: URL) -> URL {
    rootURL.standardizedFileURL.appending(path: "supacode.json", directoryHint: .notDirectory)
  }

  /// Legacy location: <repo-root>/supacode.onevcat.json (original upstream location)
  static func originalLegacyUserRepositorySettingsURL(for rootURL: URL) -> URL {
    rootURL.standardizedFileURL.appending(path: "supacode.onevcat.json", directoryHint: .notDirectory)
  }

  /// `~/.prowl/repo/<basename>-<hash>`. The basename keeps the folder
  /// readable; the hash of the location keeps two repositories with one
  /// basename apart (docs-ai 084 D8).
  static func repositorySettingsDirectory(for location: RepositoryLocation) -> URL {
    let key: String
    let basename: String
    switch location {
    case .local(let url):
      let standardized = url.standardizedFileURL
      key = PathPolicy.trimmingTrailingSlashes(standardized.path(percentEncoded: false))
      basename = standardized.lastPathComponent
    case .remote(_, let path):
      key = location.id
      basename = path.split(separator: "/").last.map(String.init) ?? ""
    }
    let digest = SHA256.hash(data: Data(key.utf8))
    let hash = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    let name = basename.isEmpty || basename == "/" ? "_" : truncatedToUTF8Count(basename, maxCount: 200)
    return repositorySettingsDirectory.appending(path: "\(name)-\(hash)", directoryHint: .isDirectory)
  }

  /// Keeps `<name>-<hash>` under the 255-byte file name limit.
  private static func truncatedToUTF8Count(_ name: String, maxCount: Int) -> String {
    var name = name
    while name.utf8.count > maxCount {
      name.removeLast()
    }
    return name
  }

  /// The directory of earlier builds, named after the basename only.
  private static func basenameRepositorySettingsDirectory(for rootURL: URL) -> URL {
    let name = repositorySettingsDirectoryName(for: rootURL)
    return repositorySettingsDirectory.appending(path: name, directoryHint: .isDirectory)
  }

  static func repositoryDirectoryName(for rootURL: URL) -> String {
    let repoName = rootURL.lastPathComponent
    if repoName.isEmpty || repoName == ".bare" || repoName == ".git" {
      let path = rootURL.standardizedFileURL.path(percentEncoded: false)
      let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      if trimmed.isEmpty {
        return "_"
      }
      return trimmed.replacing("/", with: "_")
    }
    return repoName
  }

  private static func repositorySettingsDirectoryName(for rootURL: URL) -> String {
    let repoName = rootURL.standardizedFileURL.lastPathComponent
    if repoName.isEmpty || repoName == "/" {
      return "_"
    }
    return repoName
  }
}
