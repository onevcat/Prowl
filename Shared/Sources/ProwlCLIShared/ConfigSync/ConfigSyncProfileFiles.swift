import Darwin
import Foundation

/// A choice derived from a saved profile. Only UUIDs and fixed leaf names enter the paths.
nonisolated public struct SyncProfileFile: Equatable, Sendable, Identifiable {
  /// A snapshot of both filesystem entries. It says nothing about Git delivery or a running session.
  public enum LinkState: Equatable, Sendable {
    case missing
    case local
    case linked
    case unlinked
    case conflict
    case unavailable
  }

  public let profileID: UUID
  public let profileName: String
  public let filename: String
  public let isPortable: Bool
  public let isActive: Bool
  public fileprivate(set) var linkState: LinkState = .unavailable
  fileprivate let runtime: String
  fileprivate let directory: String

  public var id: String { "profiles/\(directory)/\(filename)" }
  fileprivate var isSkills: Bool { filename == "skills" }
  fileprivate var isCodex: Bool { runtime == "codex" }
}

/// A saved profile as `config/profiles/<UUID>/profile.json` describes it. Only the fields that
/// decide its Dedicated Home files are read.
nonisolated public struct SavedProfileSummary: Equatable, Sendable, Identifiable {
  public let id: UUID
  public let name: String
  public let runtime: String
  public let bindsDedicatedHome: Bool
  /// The folder name under `config/profiles/`, as it is on disk.
  public let directory: String

  /// A bound Codex or Claude Code profile with a name: the two verified home layouts (docs-ai
  /// 102.007). Sync of home files and bundled skill links use the same rule.
  public var hasDedicatedHomeFiles: Bool {
    bindsDedicatedHome && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && (runtime == "codex" || runtime == "claude")
  }
}

nonisolated extension ConfigSyncPaths {
  private struct Profile: Decodable {
    let id: UUID
    let name: String
    let runtime: String
    let bindsDedicatedHome: Bool?
  }

  /// Read the same UUID folders as the app store, in folder name order. A folder whose
  /// `profile.json` is missing, unreadable or has another ID is left out.
  public func savedProfiles() -> [SavedProfileSummary] {
    let profiles = config.appending(path: "profiles")
    guard kind(config) == .typeDirectory, kind(profiles) == .typeDirectory,
      let names = try? FileManager.default.contentsOfDirectory(atPath: profiles.path)
    else { return [] }
    var seen: Set<UUID> = []
    var result: [SavedProfileSummary] = []
    for name in names.sorted() {
      guard let id = UUID(uuidString: name), seen.insert(id).inserted else { continue }
      let folder = profiles.appending(path: name)
      let json = folder.appending(path: "profile.json")
      guard kind(folder) == .typeDirectory, kind(json) == .typeRegular,
        let data = try? Data(contentsOf: json),
        let profile = try? JSONDecoder().decode(Profile.self, from: data),
        profile.id == id
      else { continue }
      result.append(
        SavedProfileSummary(
          id: id, name: profile.name, runtime: profile.runtime,
          bindsDedicatedHome: profile.bindsDedicatedHome ?? false, directory: name))
    }
    return result
  }

  /// `<root>/agent-profiles/<UUID>`: the launch planner derives the same path from the ID.
  public func dedicatedHome(for id: UUID) -> URL {
    root.appending(path: "agent-profiles").appending(path: id.uuidString)
  }

  /// `config/profiles/<directory>/<filename>`: the portable item that a managed home link names.
  public func portableProfileItem(directory: String, filename: String) -> URL {
    config.appending(path: "profiles/\(directory)/\(filename)")
  }

  /// The CLI also applies links with the app closed.
  public func profileFiles() -> [SyncProfileFile] {
    var files: [SyncProfileFile] = []
    for profile in savedProfiles() where profile.hasDedicatedHomeFiles {
      let folder = config.appending(path: "profiles").appending(path: profile.directory)
      let instructions = profile.runtime == "codex" ? "AGENTS.md" : "CLAUDE.md"
      let other = profile.runtime == "codex" ? "CLAUDE.md" : "AGENTS.md"
      for filename in [instructions, "skills", other] {
        let portable = kind(folder.appending(path: filename)) != nil
        let active = filename != other
        guard active || portable else { continue }
        var file = SyncProfileFile(
          profileID: profile.id, profileName: profile.name, filename: filename,
          isPortable: portable, isActive: active, runtime: profile.runtime, directory: profile.directory)
        file.linkState = ProfileItem(paths: self, file: file).linkState
        files.append(file)
      }
    }
    return files
  }

  /// The exclude line of a bundled skill link in a synced skills folder (`prowl skills install`).
  public static func skillLinkExcludeLine(directory: String, skillID: String) -> String {
    "/profiles/\(directory)/skills/\(skillID)"
  }

  /// `true` for a link that `prowl skills install` put in a synced skills folder, so that a pull
  /// keeps it and a sync does not warn about it. All of these must hold:
  /// - it is a direct child `profiles/<UUID>/skills/<id>` and a link with an absolute destination;
  /// - the destination passes `ProwlSkills.isProwlAppSkill` (a real Prowl app outside the data root,
  ///   so content of the repository cannot pass), or it dangles and passes
  ///   `ProwlSkills.isDanglingAppSkill` (the app moved; such a link cannot load content);
  /// - `.git/info/exclude` has its exact line, and Git really ignores it (`ignored`, from one
  ///   `git check-ignore` call): a tracked link or a negation rule fails. `nil` (unknown) fails.
  public func isExcludedSkillLink(_ relativePath: String, ignored: Set<String>?) -> Bool {
    let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 4, parts[0] == "profiles", UUID(uuidString: parts[1]) != nil, parts[2] == "skills",
      !parts[3].isEmpty, !parts[3].hasPrefix("."), ignored?.contains(relativePath) == true
    else { return false }
    let link = config.appending(path: relativePath)
    guard kind(link) == .typeSymbolicLink,
      let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)
    else { return false }
    let app =
      ProwlSkills.isProwlAppSkill(destination, skillID: parts[3], outside: root)
      || ProwlSkills.isDanglingAppSkill(destination, skillID: parts[3], outside: root)
    return app
      && ConfigSyncLocalExclude.contains(
        Self.skillLinkExcludeLine(directory: parts[1], skillID: parts[3]), in: config)
  }

  /// Never move user content in response to a pull. A collision affects only that item.
  /// `ignoredSkillLinks`: the skill links that Git ignores (`GitConfigSyncBackend.ignoredSkillLinks`).
  func profileFileWarnings(apply: Bool, ignoredSkillLinks: Set<String>?) -> [SyncWarning] {
    profileFiles().compactMap { file in
      guard file.isActive else { return nil }
      var item = ProfileItem(paths: self, file: file)
      item.ignoredSkillLinks = ignoredSkillLinks
      do {
        try item.reconcile(apply: apply)
        return nil
      } catch {
        return SyncWarning(
          code: SyncWarning.profileFileConflict,
          message: "Cannot link \(file.filename) for \(file.profileName). Check \(item.local.path) and \(file.id). "
            + "Move any local copy aside, check for links in the sync folder and pull again.",
          path: file.id)
      }
    }
  }
}

nonisolated extension ConfigSync {
  public func moveProfileFile(_ file: SyncProfileFile) async throws {
    let lock = try ConfigSyncLock(paths: paths)
    defer { withExtendedLifetime(lock) {} }
    guard let state = try loadState(), state.backend == GitConfigSyncBackend.id, let connection = state.git else {
      throw GitConfigSyncBackend.notConnected()
    }
    let discovery = try await git.discover()
    guard case .repository = discovery.kind, try await git.currentBranch() == connection.branch else {
      throw ConfigSyncError(ConfigSyncErrorCode.unexpectedBranch, "Check the settings repository and branch first.")
    }
    try await git.gate(discovery)
    guard file.isActive, !file.isPortable, paths.profileFiles().contains(file) else {
      throw ConfigSyncError(ConfigSyncErrorCode.changedDuringRun, "The profile changed. Check it and try again.")
    }
    let item = ProfileItem(paths: paths, file: file)
    try await item.move(git: git)
  }
}

/// Use lstat semantics even for directory URLs. A trailing slash follows a link at the leaf.
private nonisolated func kind(_ url: URL) -> FileAttributeType? {
  do {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return attributes[.type] as? FileAttributeType ?? .typeUnknown
  } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
    return nil
  } catch {
    return .typeUnknown
  }
}

private nonisolated struct ProfileItem {
  let paths: ConfigSyncPaths
  let file: SyncProfileFile
  /// Only a pull and status read the portable folder with skill links; a move never accepts them.
  var ignoredSkillLinks: Set<String>?
  private let manager = FileManager.default

  private var base: URL { paths.root.appending(path: "agent-profiles") }
  private var home: URL { paths.dedicatedHome(for: file.profileID) }
  var local: URL { home.appending(path: file.filename) }
  private var target: URL { paths.portableProfileItem(directory: file.directory, filename: file.filename) }
  private var expected: FileAttributeType { file.isSkills ? .typeDirectory : .typeRegular }

  var linkState: SyncProfileFile.LinkState {
    do {
      try checkHome(create: false)
    } catch {
      return .unavailable
    }
    let type = kind(local)
    if file.isPortable {
      guard kind(target) == expected else { return .unavailable }
      if hasManagedLink { return .linked }
      return type == nil ? .unlinked : .conflict
    }
    if type == nil { return .missing }
    return type == expected ? .local : .unavailable
  }

  private var unsafePath: ConfigSyncError {
    ConfigSyncError(
      ConfigSyncErrorCode.failed,
      "Cannot move \(local.path). Check for links, nested Git repositories or unexpected file types.")
  }

  private func checkHome(create: Bool) throws {
    for folder in [base, home] {
      if let type = kind(folder) {
        guard type == .typeDirectory else { throw unsafePath }
      } else if create {
        try manager.createDirectory(
          at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      }
    }
  }

  /// A link in a local skills folder blocks the move. The usual one is a bundled skill link.
  private var skillLinkInFolder: ConfigSyncError {
    ConfigSyncError(
      ConfigSyncErrorCode.failed,
      "Cannot move \(local.path) of profile \"\(file.profileName)\": links are in the folder, for example a skill "
        + "link from `prowl skills install`. Run `prowl skills uninstall --profile \(file.profileID.uuidString)` "
        + "first, move the folder, then run `prowl skills install --profile \(file.profileID.uuidString)` again.")
  }

  /// `allowsSkillLinks`: a synced folder can hold the excluded links of `prowl skills install`.
  /// A move never allows them, because Git would then store a link.
  private func validate(_ url: URL, allowsSkillLinks: Bool = false) throws {
    guard kind(url) == expected else { throw unsafePath }
    guard file.isSkills else { return }
    try validateDirectory(url, allowsSkillLinks: allowsSkillLinks)
  }

  private func validateDirectory(_ folder: URL, allowsSkillLinks: Bool) throws {
    var pending = [folder]
    while let directory = pending.popLast() {
      for entry in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
        guard entry.lastPathComponent.lowercased() != ".git" else { throw unsafePath }
        switch kind(entry) {
        case .typeRegular: continue
        case .typeDirectory: pending.append(entry)
        case .typeSymbolicLink:
          if allowsSkillLinks, directory == folder,
            paths.isExcludedSkillLink("\(file.id)/\(entry.lastPathComponent)", ignored: ignoredSkillLinks)
          {
            continue
          }
          throw allowsSkillLinks ? unsafePath : skillLinkInFolder
        default: throw unsafePath
        }
      }
    }
  }

  private func rename(_ from: URL, to destination: URL) throws {
    guard renamex_np(from.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.failed, "Cannot move \(from.path) to \(destination.path). Check both paths.")
    }
  }

  private func link() throws {
    try manager.createSymbolicLink(atPath: local.path, withDestinationPath: target.path)
  }

  func move(git: GitConfigSyncBackend) async throws {
    try checkHome(create: true)
    let existing = kind(local) != nil
    if existing {
      try validate(local)
      try rename(local, to: target)
    } else if file.isSkills {
      try manager.createDirectory(at: target, withIntermediateDirectories: false)
    } else {
      try Data().write(to: target, options: .withoutOverwriting)
    }
    let ignore = target.appending(path: ".gitignore")
    var createdIgnore = false
    do {
      if file.isSkills, kind(ignore) == nil {
        // Both runtimes reuse this directory when the user switches the profile.
        let rule = "/.system/\n"
        try Data(rule.utf8).write(to: ignore, options: .withoutOverwriting)
        createdIgnore = true
      }
      try await checkIgnoreRules(git)
      try checkHome(create: false)
      try link()
    } catch {
      // Do not remove a folder recursively. A writer may already have added files.
      if createdIgnore { unlink(ignore.path) }
      if existing {
        try rename(target, to: local)
      } else if file.isSkills {
        rmdir(target.path)
      } else if (try? Data(contentsOf: target))?.isEmpty == true {
        unlink(target.path)
      }
      throw error
    }
  }

  private func checkIgnoreRules(_ git: GitConfigSyncBackend) async throws {
    if file.isSkills {
      let ignored = try await git.git(["check-ignore", "-q", "--", file.id + "/.system/cache"])
      guard ignored.succeeded else {
        throw ConfigSyncError(ConfigSyncErrorCode.failed, "Add /.system/ to skills/.gitignore and try again.")
      }
    }
    let ignored = try await git.git(["ls-files", "--others", "--ignored", "--exclude-standard", "-z", "--", file.id])
    guard ignored.succeeded,
      ignored.stdout.split(separator: "\0").allSatisfy({ path in
        path.hasSuffix("/.DS_Store") || (file.isSkills && file.isCodex && path.hasPrefix(file.id + "/.system/"))
      })
    else {
      throw ConfigSyncError(ConfigSyncErrorCode.failed, "Git ignores files in \(file.id). Check the ignore rules.")
    }
  }

  private var hasManagedLink: Bool {
    (try? manager.destinationOfSymbolicLink(atPath: local.path)) == target.path
  }

  func reconcile(apply: Bool) throws {
    if !file.isPortable {
      // A pull may delete an item. Remove only our exact dangling link, never a local replacement.
      guard apply, kind(base) == .typeDirectory, kind(home) == .typeDirectory, hasManagedLink else { return }
      var info = stat()
      if lstat(target.path, &info) != 0, errno == ENOENT, unlink(local.path) != 0 { throw unsafePath }
      return
    }
    try checkHome(create: false)
    do {
      try validate(target, allowsSkillLinks: true)
    } catch {
      // A checkout can replace an already linked item with a link to an arbitrary path.
      if apply, hasManagedLink { unlink(local.path) }
      throw error
    }
    if hasManagedLink { return }
    guard apply else { throw unsafePath }
    try checkHome(create: true)
    var backup: URL?
    if let type = kind(local) {
      guard file.isSkills, type == .typeDirectory else { throw unsafePath }
      let names = try manager.contentsOfDirectory(atPath: local.path)
      guard names.allSatisfy({ $0 == ".DS_Store" || (file.isCodex && $0 == ".system") }) else { throw unsafePath }
      let saved = home.appending(path: "skills.local-\(UUID().uuidString)")
      try rename(local, to: saved)
      backup = saved
    }
    do {
      try link()
    } catch {
      if let backup { try rename(backup, to: local) }
      throw error
    }
  }
}
