// ProwlCLI/Skills/SkillsCommandExecutor.swift
// Pure local execution of `prowl skills`: bundle lookup, target selection, link changes.

import Foundation
import ProwlCLIShared

struct SkillsCommandExecutor {
  let skills: [BundledSkill]
  let userRoot: URL
  let currentDirectory: URL
  /// The data root of Dedicated Homes (`~/.prowl`); `nil` leaves profile homes out.
  var dataPaths: ConfigSyncPaths?
  /// `git` for the tracked check of a synced skills folder.
  var configGit: ProfileSkillHomes.Git = ProfileSkillHomes.liveGit

  static let projectScopeNote =
    "Project-scope skill links are absolute paths specific to this Mac. Prowl never edits Git state; "
    + "exclude them yourself (for example in .git/info/exclude) if they should stay out of version control."

  /// Resolves the bundle next to the running executable (or `PROWL_SKILLS_DIR`) and the user root.
  static func current(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Self {
    let skills: [BundledSkill]
    do {
      skills = try ProwlSkills.bundledForCLI(executableURL: currentExecutableURL(), environment: environment)
    } catch let error as ProwlSkillsError {
      throw ExitError(code: error.code.rawValue, message: error.localizedDescription)
    }
    let home: URL
    if let override = environment["HOME"], !override.isEmpty {
      home = URL(filePath: override, directoryHint: .isDirectory)
    } else {
      home = FileManager.default.homeDirectoryForCurrentUser
    }
    return Self(
      skills: skills,
      userRoot: home.standardizedFileURL,
      currentDirectory: URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory),
      dataPaths: ConfigSyncPaths.current(environment: environment)
    )
  }

  /// The executable as invoked (possibly a symlink such as `/usr/local/bin/prowl`); the registry
  /// resolves it to the app bundle. `argv[0]` alone may be a bare name and is not used.
  private static func currentExecutableURL() -> URL {
    Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])
  }

  // MARK: - Commands

  func list() throws -> SkillsCommandPayload {
    let homes = profileHomes.map { homes in homes.eligibleProfiles().map { homes.inspect($0, skills: [], installing: false) } } ?? []
    let listed = skills.map { skill in
      SkillsCommandSkill(
        id: skill.id,
        name: skill.name,
        description: skill.description,
        audience: skill.audience,
        path: ProwlSkillInstaller.sourcePath(skill),
        targets: SkillInstallTarget.all.map { target in
          let status = ProwlSkillInstaller.status(skill: skill, target: target, scope: .user, root: userRoot)
          return SkillsCommandTargetStatus(
            id: target.id,
            detected: status.detected,
            path: status.linkPath,
            status: SkillsCommandStatus(status.status),
            destination: status.status.destination
          )
        },
        profiles: homes.map { profileStatus($0, skill: skill) }
      )
    }
    return .list(SkillsListPayload(skills: listed))
  }

  func install(_ request: SkillsChangeRequest) throws -> SkillsCommandPayload {
    if !request.profiles.isEmpty {
      return .install(try changeNamedProfiles(request, removing: false))
    }
    let root = try resolveRoot(request)
    let selectedSkills = try resolveSkills(request.skillIDs, installing: true)
    let profiles = request.scope == .user ? profilesInScope(request.targetIDs) : []
    let targets = try resolveTargets(
      request.targetIDs, scope: request.scope, root: root, requireDetected: profiles.isEmpty)
    let pairs = try prepare(skills: selectedSkills, targets: targets, scope: request.scope, root: root)
    let homes = inspect(profiles, skills: selectedSkills, installing: true)

    let results = try pairs.map { pair in
      // Re-read the slot right before acting: targets whose skills directories alias the same
      // folder (synced ~/.claude/skills and ~/.codex/skills) share one link, so an earlier pair
      // may already have installed it.
      let before = ProwlSkillInstaller.status(skill: pair.skill, target: pair.target, scope: request.scope, root: root)
      var after = before
      if case .installed = before.status {
        // Already linked to this bundle; relinking would only churn the shared slot.
      } else {
        do {
          after = try ProwlSkillInstaller.install(
            skill: pair.skill, target: pair.target, scope: request.scope, root: root)
        } catch {
          throw ExitError(
            code: CLIErrorCode.skillsFailed,
            message: "Failed to link \(pair.skill.id) into \(before.linkPath): \(error.localizedDescription)"
          )
        }
      }
      return SkillsCommandResult(
        skill: pair.skill.id,
        target: pair.target.id,
        path: before.linkPath,
        before: SkillsCommandStatus(before.status),
        after: SkillsCommandStatus(after.status)
      )
    }
    let changes = try apply(homes, skills: selectedSkills, removing: false)
    return .install(changePayload(scope: request.scope, root: root, results: results, profiles: changes))
  }

  func uninstall(_ request: SkillsChangeRequest) throws -> SkillsCommandPayload {
    if !request.profiles.isEmpty {
      return .uninstall(try changeNamedProfiles(request, removing: true))
    }
    let root = try resolveRoot(request)
    let selectedSkills = try resolveSkills(request.skillIDs, installing: false)
    let profiles = request.scope == .user ? profilesInScope(request.targetIDs) : []
    let targets = try resolveTargets(request.targetIDs, scope: request.scope, root: root, requireDetected: false)
    let pairs = try prepare(skills: selectedSkills, targets: targets, scope: request.scope, root: root)
    let homes = inspect(profiles, skills: selectedSkills, installing: false)

    let results = try pairs.map { pair in
      // Re-read the slot right before acting; an aliased target may already be empty.
      let before = ProwlSkillInstaller.status(skill: pair.skill, target: pair.target, scope: request.scope, root: root)
      var after = before
      if before.status != .notInstalled {
        do {
          after = try ProwlSkillInstaller.uninstall(
            skill: pair.skill, target: pair.target, scope: request.scope, root: root)
        } catch {
          throw ExitError(
            code: CLIErrorCode.skillsFailed,
            message: "Failed to remove \(before.linkPath): \(error.localizedDescription)"
          )
        }
      }
      return SkillsCommandResult(
        skill: pair.skill.id,
        target: pair.target.id,
        path: before.linkPath,
        before: SkillsCommandStatus(before.status),
        after: SkillsCommandStatus(after.status)
      )
    }
    let changes = try apply(homes, skills: selectedSkills, removing: true)
    return .uninstall(changePayload(scope: request.scope, root: root, results: results, profiles: changes))
  }

  func path(skillID: String) throws -> SkillsCommandPayload {
    let skill = try bundledSkill(id: skillID)
    return .path(
      SkillsPathPayload(
        skill: SkillsCommandSkillReference(
          id: skill.id,
          name: skill.name,
          audience: skill.audience,
          path: ProwlSkillInstaller.sourcePath(skill)
        )
      )
    )
  }

  // MARK: - Selection

  private struct Pair {
    let skill: BundledSkill
    let target: SkillInstallTarget
    let before: SkillTargetStatus
  }

  /// Computes every skill × target slot and refuses the whole operation when any slot is a real
  /// file or directory, so a conflict never leaves a partial result.
  private func prepare(
    skills: [BundledSkill],
    targets: [SkillInstallTarget],
    scope: ProwlSkillScope,
    root: URL
  ) throws -> [Pair] {
    let pairs = skills.flatMap { skill in
      targets.map { target in
        Pair(
          skill: skill,
          target: target,
          before: ProwlSkillInstaller.status(skill: skill, target: target, scope: scope, root: root)
        )
      }
    }
    if scope == .project {
      let escaping = targets.compactMap { ProwlSkillInstaller.projectBoundaryViolation(target: $0, root: root) }
      guard escaping.isEmpty else {
        throw ExitError(
          code: CLIErrorCode.installConflict,
          message: "Refusing to follow a symlinked target directory outside the project: "
            + escaping.joined(separator: ", ")
            + ". Project-scope links stay inside the repository; nothing was changed."
        )
      }
    }
    let conflicts = pairs.filter { SymlinkInstaller.hasConflict(linkPath: $0.before.linkPath) }
    guard conflicts.isEmpty else {
      throw ExitError(
        code: CLIErrorCode.installConflict,
        message: "Refusing to touch a real file or directory (only symlinks are managed): "
          + conflicts.map(\.before.linkPath).joined(separator: ", ")
          + ". Remove it manually or choose other targets; nothing was changed."
      )
    }
    return pairs
  }

  private func resolveSkills(_ ids: [String], installing: Bool) throws -> [BundledSkill] {
    guard !ids.isEmpty else {
      return skills.filter { $0.audience == .user }
    }
    let requested = try ids.map { id in try bundledSkill(id: id) }
    if installing, let workflowSkill = requested.first(where: { $0.audience == .workflow }) {
      throw ExitError(
        code: CLIErrorCode.skillNotInstallable,
        message: "'\(workflowSkill.id)' is a workflow skill: Prowl materializes it for workflow runs and does not "
          + "install it into agent skill folders. Use 'prowl skills path \(workflowSkill.id)' to locate it."
      )
    }
    let requestedIDs = Set(requested.map(\.id))
    return skills.filter { requestedIDs.contains($0.id) }
  }

  private func bundledSkill(id: String) throws -> BundledSkill {
    guard let skill = skills.first(where: { $0.id == id }) else {
      throw ExitError(
        code: CLIErrorCode.skillNotFound,
        message: "No bundled skill named '\(id)'. Run 'prowl skills list' to see the bundled skills."
      )
    }
    return skill
  }

  private func resolveTargets(
    _ ids: [String],
    scope: ProwlSkillScope,
    root: URL,
    requireDetected: Bool
  ) throws -> [SkillInstallTarget] {
    guard !ids.isEmpty else {
      let detected = SkillInstallTarget.all.filter { $0.isDetected(scope: scope, root: root) }
      if requireDetected, detected.isEmpty {
        throw ExitError(
          code: CLIErrorCode.targetNotFound,
          message: "No agent skill directories detected under \(displayPath(root)). "
            + "Pass --target <claude|codex|agents> to create one."
        )
      }
      return detected
    }
    let requested = Set(ids)
    if let unknown = ids.first(where: { SkillInstallTarget.target(id: $0) == nil }) {
      throw ExitError(
        code: CLIErrorCode.targetNotFound,
        message: "Unknown target '\(unknown)'. Supported targets: "
          + SkillInstallTarget.all.map(\.id).joined(separator: ", ") + "."
      )
    }
    return SkillInstallTarget.all.filter { requested.contains($0.id) }
  }

  private func resolveRoot(_ request: SkillsChangeRequest) throws -> URL {
    switch request.scope {
    case .user:
      return userRoot
    case .project:
      let start: URL
      if let projectPath = request.projectPath {
        let url = URL(filePath: projectPath, directoryHint: .isDirectory, relativeTo: currentDirectory)
          .standardizedFileURL
        var isDirectory: ObjCBool = false
        // A trailing slash makes fileExists(atPath:) reject a regular file, hiding PATH_NOT_DIRECTORY.
        guard FileManager.default.fileExists(atPath: displayPath(url), isDirectory: &isDirectory) else {
          throw ExitError(code: CLIErrorCode.pathNotFound, message: "Project path not found: \(displayPath(url))")
        }
        guard isDirectory.boolValue else {
          throw ExitError(
            code: CLIErrorCode.pathNotDirectory, message: "Project path is not a directory: \(displayPath(url))")
        }
        start = url
      } else {
        start = currentDirectory
      }
      // Both spellings name a repository: an explicit path inside a repository resolves to its
      // root, exactly like the current directory does, so links land where runtimes look.
      guard let root = GitRootLocator.root(containing: start) else {
        throw ExitError(
          code: CLIErrorCode.pathNotFound,
          message: "No Git repository contains \(displayPath(start)); project scope needs a repository "
            + "(pass --path <repo> or run inside one)."
        )
      }
      return root
    }
  }

  private func changePayload(
    scope: ProwlSkillScope,
    root: URL,
    results: [SkillsCommandResult],
    profiles: [SkillsCommandProfileChange]
  ) -> SkillsChangePayload {
    SkillsChangePayload(
      scope: scope,
      root: displayPath(root),
      results: results,
      profiles: scope == .user ? profiles : nil,
      note: scope == .project ? Self.projectScopeNote : nil
    )
  }

  private func displayPath(_ url: URL) -> String {
    url.path(percentEncoded: false).trimmingTrailingPathSeparator()
  }
}

// MARK: - Dedicated Homes

extension SkillsCommandExecutor {
  private var profileHomes: ProfileSkillHomes? {
    dataPaths.map { ProfileSkillHomes(paths: $0, git: configGit) }
  }

  /// Without `--target`, every eligible profile; with it, the profiles whose runtime target is
  /// selected. Profile homes do not depend on the detection of user targets.
  private func profilesInScope(_ targetIDs: [String]) -> [ProfileSkillHomes.Profile] {
    let profiles = profileHomes?.eligibleProfiles() ?? []
    guard !targetIDs.isEmpty else { return profiles }
    return profiles.filter { targetIDs.contains($0.target.id) }
  }

  private func inspect(
    _ profiles: [ProfileSkillHomes.Profile],
    skills: [BundledSkill],
    installing: Bool
  ) -> [ProfileSkillHomes.Home] {
    guard let homes = profileHomes else { return [] }
    return profiles.map { homes.inspect($0, skills: skills, installing: installing) }
  }

  /// Each home stands alone: a home with a problem is reported and left as it is.
  private func apply(
    _ homes: [ProfileSkillHomes.Home],
    skills: [BundledSkill],
    removing: Bool
  ) throws -> [SkillsCommandProfileChange] {
    guard let profileHomes else { return [] }
    return try homes.map { home in
      guard home.problem == nil else { return profileChange(home) }
      do {
        let results =
          removing ? try profileHomes.uninstall(home, skills: skills) : try profileHomes.install(home, skills: skills)
        return profileChange(home, results: results)
      } catch let error as ExitError {
        throw error
      } catch {
        throw ExitError(
          code: CLIErrorCode.skillsFailed,
          message: "Failed to change the skills of profile '\(home.profile.name)' in "
            + "\(ProfileSkillHomes.display(home.skillsDirectory)): \(error.localizedDescription)"
        )
      }
    }
  }

  /// `--profile`: only the named homes, all or nothing; the user home is not touched.
  private func changeNamedProfiles(_ request: SkillsChangeRequest, removing: Bool) throws -> SkillsChangePayload {
    guard request.scope == .user, request.projectPath == nil else {
      throw ExitError(code: CLIErrorCode.invalidArgument, message: "--profile works only with user scope.")
    }
    let skills = try resolveSkills(request.skillIDs, installing: !removing)
    if let unknown = request.targetIDs.first(where: { SkillInstallTarget.target(id: $0) == nil }) {
      throw ExitError(
        code: CLIErrorCode.targetNotFound,
        message: "Unknown target '\(unknown)'. Supported targets: "
          + SkillInstallTarget.all.map(\.id).joined(separator: ", ") + "."
      )
    }
    let profiles = try resolveProfiles(request.profiles)
    if !request.targetIDs.isEmpty,
      let excluded = profiles.first(where: { !request.targetIDs.contains($0.target.id) })
    {
      throw ExitError(
        code: CLIErrorCode.invalidArgument,
        message: "Profile '\(excluded.summary.name)' runs \(excluded.target.id), but --target does not select "
          + "\(excluded.target.id). Add --target \(excluded.target.id) or leave out --target."
      )
    }
    let homes = inspect(profiles, skills: skills, installing: !removing)
    let problems = homes.compactMap { home in home.problem.map { (home, $0) } }
      .filter { !(removing && $0.1.reason == .homeMissing) }
    if !problems.isEmpty {
      let onlyMissing = problems.allSatisfy { $0.1.reason == .homeMissing }
      throw ExitError(
        code: onlyMissing ? CLIErrorCode.pathNotFound : CLIErrorCode.installConflict,
        message: problems.map { "Profile '\($0.0.profile.name)': \($0.1.message)" }.joined(separator: " ")
          + " Nothing was changed."
      )
    }
    let changes = try apply(homes, skills: skills, removing: removing)
    return changePayload(scope: .user, root: userRoot, results: [], profiles: changes)
  }

  /// An exact UUID (any case), else an exact name. The profile must have a Dedicated Home with
  /// bundled skill links.
  private func resolveProfiles(_ references: [String]) throws -> [ProfileSkillHomes.Profile] {
    let saved = dataPaths?.savedProfiles() ?? []
    var selected: Set<UUID> = []
    for reference in references {
      let matches: [SavedProfileSummary]
      if let id = UUID(uuidString: reference), let profile = saved.first(where: { $0.id == id }) {
        matches = [profile]
      } else {
        matches = saved.filter { $0.name == reference }
      }
      guard let profile = matches.first else {
        throw ExitError(
          code: CLIErrorCode.targetNotFound,
          message: "No profile matches '\(reference)'. Run 'prowl profiles list' to see the profiles."
        )
      }
      guard matches.count == 1 else {
        throw ExitError(
          code: CLIErrorCode.targetNotUnique,
          message: "'\(reference)' matches \(matches.count) profiles. Use one of these ids: "
            + matches.map(\.id.uuidString).joined(separator: ", "),
          details: try? RawJSON(
            encoding: SkillsProfileCandidatesDetails(
              candidates: matches.map { .init(id: $0.id.uuidString, name: $0.name, runtime: $0.runtime) }))
        )
      }
      guard ProfileSkillHomes.eligible(profile) != nil else {
        throw ExitError(code: CLIErrorCode.invalidArgument, message: Self.ineligibleMessage(profile))
      }
      selected.insert(profile.id)
    }
    return saved.filter { selected.contains($0.id) }.compactMap(ProfileSkillHomes.eligible)
  }

  private static func ineligibleMessage(_ profile: SavedProfileSummary) -> String {
    if !profile.bindsDedicatedHome {
      return "Profile '\(profile.name)' has no Dedicated Home, so its agent reads the skills of your home folder. "
        + "Install there with --target instead of --profile."
    }
    if ProfileSkillHomes.target(for: profile) == nil {
      return "Profile '\(profile.name)' runs \(profile.runtime). Prowl links bundled skills into the Dedicated Homes "
        + "of Claude Code and Codex profiles only."
    }
    return "Profile \(profile.id.uuidString) has no name. Give it a name in Settings, then try again."
  }

  private func profileStatus(_ home: ProfileSkillHomes.Home, skill: BundledSkill) -> SkillsCommandProfileStatus {
    func entry(
      path: String, _ status: SkillsProfileStatus, reason: SkillsProfileReason? = nil, destination: String? = nil
    ) -> SkillsCommandProfileStatus {
      SkillsCommandProfileStatus(
        id: home.profile.id.uuidString, name: home.profile.name, runtime: home.target.id, path: path,
        status: status, synced: home.synced, reason: reason, destination: destination)
    }
    let slotPath = ProfileSkillHomes.display(home.skillsDirectory.appending(path: skill.id))
    if let problem = home.problem {
      return entry(path: slotPath, problem.status == .skipped ? .skipped : .conflict, reason: problem.reason)
    }
    guard let profileHomes else { return entry(path: slotPath, .notInstalled) }
    if home.synced, !profileHomes.hasAppSource(skill) {
      return entry(path: slotPath, .conflict, reason: .sourceNotApp)
    }
    let (path, slot) = profileHomes.slot(home, skill: skill)
    switch slot {
    case .absent: return entry(path: path, .notInstalled)
    case .installed: return entry(path: path, .installed)
    case .otherApp(let destination), .otherSpelling(let destination):
      return entry(path: path, .installedDifferentSource, destination: destination)
    case .broken(let destination): return entry(path: path, .broken, destination: destination)
    case .foreignLink(let destination): return entry(path: path, .conflict, reason: .occupied, destination: destination)
    case .realItem: return entry(path: path, .conflict, reason: .occupied)
    case .tracked: return entry(path: path, .conflict, reason: .tracked)
    }
  }

  private func profileChange(
    _ home: ProfileSkillHomes.Home,
    results: [SkillsCommandResult] = []
  ) -> SkillsCommandProfileChange {
    SkillsCommandProfileChange(
      id: home.profile.id.uuidString,
      name: home.profile.name,
      runtime: home.target.id,
      path: ProfileSkillHomes.display(home.skillsDirectory),
      synced: home.synced,
      status: home.problem?.status ?? .done,
      reason: home.problem?.reason,
      message: home.problem?.message,
      results: results
    )
  }
}

/// Finds the nearest ancestor (including the start) that contains a `.git` entry. A worktree's
/// `.git` is a file, so both kinds count; no Git process is involved.
enum GitRootLocator {
  static func root(containing directory: URL) -> URL? {
    var current = directory.standardizedFileURL
    while true {
      let marker = current.appending(path: ".git", directoryHint: .notDirectory).path(percentEncoded: false)
      if FileManager.default.fileExists(atPath: marker) {
        return current
      }
      // Stop at the filesystem root: deletingLastPathComponent() of "/" yields "/.." rather than "/".
      let path = current.path(percentEncoded: false).trimmingTrailingPathSeparator()
      guard path != "/", !path.isEmpty else {
        return nil
      }
      current = current.deletingLastPathComponent().standardizedFileURL
    }
  }
}
