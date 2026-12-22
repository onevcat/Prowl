// ProwlCLI/Skills/ProfileSkillHomes.swift
// Bundled skill links in the Dedicated Homes of Claude Code and Codex profiles (docs-ai 103.014).

import Foundation
import ProwlCLIShared

/// Reads and changes `<root>/agent-profiles/<UUID>/skills/<skill id>`. The rules are stricter than
/// in the user home: Prowl never creates a home, never follows an unexpected link, and replaces
/// only a link that points into a copy of the Prowl app.
struct ProfileSkillHomes {
  /// Runs `git` with arguments and standard input in a repository.
  typealias Git = @Sendable (URL, [String], Data) throws -> ConfigSyncProcessOutput

  let paths: ConfigSyncPaths
  let git: Git

  static let liveGit: Git = { repository, arguments, input in
    let shell = try ConfigSyncShell.current()
    return try CLIExecution.blockingAwait { try await shell.git(arguments, repository: repository, input: input) }
  }

  enum Operation {
    case list, install, uninstall
  }

  struct Problem: Equatable {
    let status: SkillsProfileChangeStatus
    let reason: SkillsProfileReason
    let message: String
  }

  /// A profile that can hold bundled skill links, with the target of its runtime.
  struct Profile: Equatable {
    let summary: SavedProfileSummary
    let target: SkillInstallTarget
  }

  /// One profile home, inspected before any change.
  struct Home {
    let profile: SavedProfileSummary
    let target: SkillInstallTarget
    let skillsDirectory: URL
    let synced: Bool
    /// Paths under `profiles/<UUID>/skills` that the sync repository tracks.
    let tracked: Set<String>
    let problem: Problem?
  }

  enum Slot: Equatable {
    case absent
    /// A link whose destination, as written, is exactly the absolute source path.
    case installed
    /// A link that resolves to this app's skill but is written another way (for example relative).
    /// A pull keeps only the absolute form, so `install` writes it again.
    case otherSpelling(destination: String)
    /// A link to the same skill in another copy of the app (for example Debug and Release).
    case otherApp(destination: String)
    case broken(destination: String)
    case foreignLink(destination: String)
    case realItem
    case tracked

    var replaceable: Bool { kept == nil }

    var commandStatus: SkillsCommandStatus {
      switch self {
      case .absent: .notInstalled
      case .installed: .installed
      case .otherSpelling, .otherApp: .installedDifferentSource
      case .broken: .broken
      // In a result only when `uninstall` keeps the item: `install` stops before any change.
      case .foreignLink, .realItem, .tracked: .installedDifferentSource
      }
    }

    /// Why Prowl leaves the item alone, and where it points when it is a link.
    var kept: (reason: SkillsProfileReason, destination: String?)? {
      switch self {
      case .absent, .installed, .otherSpelling, .otherApp, .broken: nil
      case .foreignLink(let destination): (.occupied, destination)
      case .realItem: (.occupied, nil)
      case .tracked: (.tracked, nil)
      }
    }
  }

  // MARK: - Profiles

  /// Bound Claude Code and Codex profiles with a name, in folder name order.
  func eligibleProfiles() -> [Profile] {
    paths.savedProfiles().compactMap(Self.eligible)
  }

  static func eligible(_ summary: SavedProfileSummary) -> Profile? {
    guard summary.hasDedicatedHomeFiles, let target = target(for: summary) else { return nil }
    return Profile(summary: summary, target: target)
  }

  /// `claude` → the `claude` target, `codex` → the `codex` target. Other runtimes have no target.
  static func target(for profile: SavedProfileSummary) -> SkillInstallTarget? {
    guard profile.runtime == "claude" || profile.runtime == "codex" else { return nil }
    return SkillInstallTarget.target(id: profile.runtime)
  }

  // MARK: - Inspection

  /// Reads the home and its skills folder. Only `install` needs an existing home and slots that it
  /// can use: `uninstall` has nothing to remove in a missing home, and keeps what is not a link of
  /// Prowl.
  func inspect(_ eligible: Profile, skills: [BundledSkill], for operation: Operation) -> Home {
    let profile = eligible.summary
    let target = eligible.target
    let home = paths.dedicatedHome(for: profile.id)
    let skillsDirectory = home.appending(path: "skills", directoryHint: .isDirectory)
    func result(synced: Bool = false, tracked: Set<String> = [], _ problem: Problem?) -> Home {
      Home(
        profile: profile, target: target, skillsDirectory: skillsDirectory, synced: synced, tracked: tracked,
        problem: problem)
    }

    for folder in [home.deletingLastPathComponent(), home] {
      switch Self.kind(folder) {
      case nil where operation == .uninstall:
        return result(nil)
      case nil:
        return result(
          Problem(
            status: .skipped, reason: .homeMissing,
            message: "\(display(home)) does not exist. Launch the profile once, then install again."))
      case .typeDirectory?:
        continue
      default:
        return result(
          Problem(
            status: .conflict, reason: .homeUnsafe,
            message: "\(display(folder)) is a link or not a folder. Prowl does not follow it; fix the folder by hand."))
      }
    }

    var synced = false
    switch Self.kind(skillsDirectory) {
    case nil, .typeDirectory?:
      break
    case .typeSymbolicLink? where isManagedSyncLink(skillsDirectory, profile: profile):
      synced = true
    default:
      return result(
        Problem(
          status: .conflict, reason: .skillsUnsafe,
          message: "\(display(skillsDirectory)) is a file or a link that Prowl does not manage. "
            + "Prowl does not follow it; replace it with a folder, or link it from Settings › Sync."))
    }

    var tracked: Set<String> = []
    if synced {
      guard let found = trackedPaths(profile) else {
        return result(synced: true, syncUnavailableProblem(skillsDirectory))
      }
      tracked = found
      if operation == .install, let skill = skills.first(where: { !hasAppSource($0) }) {
        return result(synced: true, tracked: tracked, Self.sourceNotAppProblem(skill))
      }
    }

    let partial = result(synced: synced, tracked: tracked, nil)
    guard operation == .install else { return partial }
    for skill in skills {
      let (path, slot) = self.slot(partial, skill: skill)
      if let problem = Self.problem(for: slot, path: path) {
        return result(synced: synced, tracked: tracked, problem)
      }
    }
    if synced, let problem = ignorePreflight(partial, skills: skills) {
      return result(synced: synced, tracked: tracked, problem)
    }
    return partial
  }

  /// An exact exclude line does not prove that Git ignores a path (a negation in a `.gitignore`
  /// wins). So Prowl writes the missing lines, asks Git about every slot of the home in one
  /// `check-ignore` call, and removes the lines that it wrote. Nothing stays changed, so a batch of
  /// homes stays all or nothing; `install` writes the lines again.
  private func ignorePreflight(_ home: Home, skills: [BundledSkill]) -> Problem? {
    guard !skills.isEmpty else { return nil }
    let added = skills.map { excludeLine(home, $0) }.filter { !ConfigSyncLocalExclude.contains($0, in: paths.config) }
    defer {
      for line in added { try? ConfigSyncLocalExclude.remove(line, in: paths.config) }
    }
    let relative = skills.map { relativeSlot(home, $0) }
    guard (try? added.forEach { try ConfigSyncLocalExclude.add($0, in: paths.config) }) != nil,
      let output = try? git(paths.config, ConfigSyncIgnoreCheck.arguments, ConfigSyncIgnoreCheck.input(relative)),
      let results = ConfigSyncIgnoreCheck.parse(output, paths: relative)
    else { return syncUnavailableProblem(home.skillsDirectory) }
    let staged = relative.filter { results[$0]?.ignored != true }
    guard !staged.isEmpty else { return nil }
    let described = staged.map { path in results[path]?.rule.map { "\(path) (rule \($0))" } ?? path }
    return Problem(
      status: .conflict, reason: .notIgnored,
      message: "Git would store \(described.joined(separator: ", ")) in the sync repository although "
        + ".git/info/exclude ignores it, for example because of a `!` rule in a .gitignore. "
        + "Fix the ignore rule, then try again.")
  }

  private func syncUnavailableProblem(_ skillsDirectory: URL) -> Problem {
    Problem(
      status: .conflict, reason: .syncUnavailable,
      message: "\(display(skillsDirectory)) is synced, but Prowl cannot read the Git state of "
        + "\(display(paths.config)). Check the sync with `prowl sync status`, then try again.")
  }

  /// The slot of one skill. In a synced folder, a path that Git tracks is `tracked` whatever it is.
  func slot(_ home: Home, skill: BundledSkill) -> (path: String, slot: Slot) {
    let linkPath = Self.display(home.skillsDirectory.appending(path: skill.id, directoryHint: .notDirectory))
    if home.synced {
      let relative = relativeSlot(home, skill)
      let folder = "profiles/\(home.profile.directory)/skills"
      if home.tracked.contains(where: { $0 == relative || $0.hasPrefix(relative + "/") || $0 == folder }) {
        return (linkPath, .tracked)
      }
    }
    let source = ProwlSkillInstaller.sourcePath(skill)
    let slot: Slot =
      switch SymlinkInstaller.status(linkPath: linkPath, source: source) {
      case .notInstalled: .absent
      case .installed:
        // The shared status compares real paths; a profile slot needs the exact absolute text.
        (try? FileManager.default.destinationOfSymbolicLink(atPath: linkPath)).map { raw in
          raw == source ? .installed : .otherSpelling(destination: raw)
        } ?? .installed
      case .broken(_, let destination): .broken(destination: destination)
      case .installedDifferentSource(_, nil): .realItem
      case .installedDifferentSource(_, let destination?):
        ProwlSkills.isProwlAppSkill(destination, skillID: skill.id, outside: paths.root)
          ? .otherApp(destination: destination) : .foreignLink(destination: destination)
      }
    return (linkPath, slot)
  }

  /// A pull keeps a link in a synced folder only when it points into a real Prowl app.
  func hasAppSource(_ skill: BundledSkill) -> Bool {
    ProwlSkills.isProwlAppSkill(ProwlSkillInstaller.sourcePath(skill), skillID: skill.id, outside: paths.root)
  }

  static func sourceNotAppProblem(_ skill: BundledSkill) -> Problem {
    Problem(
      status: .conflict, reason: .sourceNotApp,
      message: "The skills folder is synced, and sync rejects a link to \(ProwlSkillInstaller.sourcePath(skill)), "
        + "because this Prowl does not run from a Prowl app bundle (for example with PROWL_SKILLS_DIR). "
        + "Use the CLI of the Prowl app, then try again.")
  }

  static func problem(for slot: Slot, path: String) -> Problem? {
    switch slot {
    case .absent, .installed, .otherSpelling, .otherApp, .broken:
      return nil
    case .foreignLink(let destination):
      return Problem(
        status: .conflict, reason: .occupied,
        message: "\(path) is a link to \(destination), which is not a Prowl app. Remove it yourself, then try again.")
    case .realItem:
      return Problem(
        status: .conflict, reason: .occupied,
        message: "\(path) is a real file or folder. Prowl never replaces it; move it away, then try again.")
    case .tracked:
      return Problem(
        status: .conflict, reason: .tracked,
        message: "\(path) is a copy in the sync repository. Deleting it will sync the deletion to other Macs; "
          + "if you do not need it on any Mac, delete it and sync, then try again.")
    }
  }

  // MARK: - Changes

  /// Links every skill into a home without a problem. All slots were checked by `inspect`.
  func install(_ home: Home, skills: [BundledSkill]) throws -> [SkillsCommandResult] {
    if Self.kind(home.skillsDirectory) == nil {
      try FileManager.default.createDirectory(at: home.skillsDirectory, withIntermediateDirectories: false)
    }
    return try skills.map { skill in
      let (path, before) = slot(home, skill: skill)
      guard before.replaceable else { throw Self.changed(path) }
      if home.synced {
        // The line goes in first, so that a sync never sees the link without it.
        try ConfigSyncLocalExclude.add(excludeLine(home, skill), in: paths.config)
      }
      if before != .installed {
        try SymlinkInstaller.install(source: ProwlSkillInstaller.sourcePath(skill), linkPath: path)
      }
      return SkillsCommandResult(
        skill: skill.id, target: home.target.id, path: path, before: before.commandStatus,
        after: slot(home, skill: skill).slot.commandStatus)
    }
  }

  /// Removes the links of Prowl apps and broken links. Any other item stays, with its exclude line:
  /// without the line, the next sync could push a folder that this Mac kept to itself.
  func uninstall(_ home: Home, skills: [BundledSkill]) throws -> [SkillsCommandResult] {
    try skills.map { skill in
      let (path, before) = slot(home, skill: skill)
      if let kept = before.kept {
        return SkillsCommandResult(
          skill: skill.id, target: home.target.id, path: path, before: before.commandStatus,
          after: before.commandStatus, reason: kept.reason, destination: kept.destination)
      }
      if before != .absent {
        try SymlinkInstaller.uninstall(linkPath: path)
      }
      if home.synced {
        try ConfigSyncLocalExclude.remove(excludeLine(home, skill), in: paths.config)
      }
      return SkillsCommandResult(
        skill: skill.id, target: home.target.id, path: path, before: before.commandStatus,
        after: slot(home, skill: skill).slot.commandStatus)
    }
  }

  // MARK: - Helpers

  private func excludeLine(_ home: Home, _ skill: BundledSkill) -> String {
    ConfigSyncPaths.skillLinkExcludeLine(directory: home.profile.directory, skillID: skill.id)
  }

  private func relativeSlot(_ home: Home, _ skill: BundledSkill) -> String {
    "profiles/\(home.profile.directory)/skills/\(skill.id)"
  }

  /// The link that Settings › Sync makes (docs-ai 102.007): exactly the portable folder, and that
  /// folder is a real folder (lstat). A portable `skills` that is itself a link (Git can deliver
  /// one) could lead out of the repository, so it is not accepted.
  private func isManagedSyncLink(_ link: URL, profile: SavedProfileSummary) -> Bool {
    let portable = paths.portableProfileItem(directory: profile.directory, filename: "skills")
    guard (try? FileManager.default.destinationOfSymbolicLink(atPath: Self.display(link))) == portable.path else {
      return false
    }
    return Self.kind(portable) == .typeDirectory
  }

  /// `nil` when the sync repository is missing or Git fails.
  private func trackedPaths(_ profile: SavedProfileSummary) -> Set<String>? {
    guard Self.kind(paths.config.appending(path: ".git", directoryHint: .notDirectory)) == .typeDirectory,
      let output = try? git(paths.config, ["ls-files", "-z", "--", "profiles/\(profile.directory)/skills"], Data()),
      output.succeeded
    else { return nil }
    return Set(output.stdout.split(separator: "\0").map(String.init))
  }

  private static func changed(_ path: String) -> ExitError {
    ExitError(
      code: CLIErrorCode.skillsFailed,
      message: "\(path) changed while Prowl worked on it. Check it, then run the command again.")
  }

  private func display(_ url: URL) -> String { Self.display(url) }

  static func display(_ url: URL) -> String {
    url.path(percentEncoded: false).trimmingTrailingPathSeparator()
  }

  /// lstat: a link at the leaf is not followed.
  static func kind(_ url: URL) -> FileAttributeType? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: display(url)) else { return nil }
    return attributes[.type] as? FileAttributeType ?? .typeUnknown
  }
}
