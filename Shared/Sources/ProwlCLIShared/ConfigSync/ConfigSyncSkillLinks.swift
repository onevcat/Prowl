import Foundation

/// What `git check-ignore` decides for each path. An exact line in `.git/info/exclude` does not
/// prove that Git ignores a path: a negation in a `.gitignore` wins, and a tracked path is never
/// ignored. So the answer is read from Git, one call for all paths.
nonisolated public enum ConfigSyncIgnoreCheck {
  public struct Result: Equatable, Sendable {
    public let ignored: Bool
    /// `<source>:<line>:<pattern>` of the rule that decided, or `nil` when no rule matched.
    public let rule: String?
  }

  /// `--stdin -z` reads NUL-separated paths. `-v -n` gives one record for each path, also for a
  /// path that no rule matches, so the exit code (0 when at least one path is ignored) is not used.
  public static let arguments = ["check-ignore", "--stdin", "-z", "--verbose", "--non-matching"]

  public static func input(_ paths: [String]) -> Data {
    Data(paths.map { $0 + "\0" }.joined().utf8)
  }

  /// One result for each path, or `nil` when the output is not one record for each path. A record is
  /// `<source> NUL <line> NUL <pattern> NUL <path> NUL`. A path is ignored only when a rule matched
  /// and that rule is not a negation (`!`).
  public static func parse(_ output: ConfigSyncProcessOutput, paths: [String]) -> [String: Result]? {
    // Exit code 1 means "no path is ignored"; any other failure writes to stderr.
    guard output.succeeded || output.stderr.isEmpty else { return nil }
    var fields = output.stdout.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
    if fields.last == "" { fields.removeLast() }
    guard fields.count == paths.count * 4 else { return nil }
    var results: [String: Result] = [:]
    for index in stride(from: 0, to: fields.count, by: 4) {
      let (source, line, pattern, path) = (fields[index], fields[index + 1], fields[index + 2], fields[index + 3])
      guard paths.contains(path) else { return nil }
      results[path] = Result(
        ignored: !pattern.isEmpty && !pattern.hasPrefix("!"),
        rule: pattern.isEmpty ? nil : "\(source):\(line):\(pattern)")
    }
    return results.count == Set(paths).count ? results : nil
  }
}

nonisolated extension ConfigSyncPaths {
  /// Links that are direct children of a synced skills folder, relative to `config/`:
  /// `profiles/<UUID>/skills/<name>`. A skills folder that is itself a link is not read.
  func skillLinkCandidates() -> [String] {
    let profiles = config.appending(path: "profiles")
    let manager = FileManager.default
    guard let folders = try? manager.contentsOfDirectory(atPath: profiles.path) else { return [] }
    var candidates: [String] = []
    for folder in folders.sorted() where UUID(uuidString: folder) != nil {
      let skills = profiles.appending(path: folder).appending(path: "skills")
      guard Self.lstatType(skills) == .typeDirectory,
        let names = try? manager.contentsOfDirectory(atPath: skills.path)
      else { continue }
      for name in names.sorted() where Self.lstatType(skills.appending(path: name)) == .typeSymbolicLink {
        candidates.append("profiles/\(folder)/skills/\(name)")
      }
    }
    return candidates
  }

  /// The candidates that carry the exact exclude line of `prowl skills install`.
  func excludedSkillLinkCandidates() -> [String] {
    skillLinkCandidates().filter { candidate in
      let parts = candidate.split(separator: "/").map(String.init)
      return ConfigSyncLocalExclude.contains(
        Self.skillLinkExcludeLine(directory: parts[1], skillID: parts[3]), in: config)
    }
  }

  static func lstatType(_ url: URL) -> FileAttributeType? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
  }
}

extension GitConfigSyncBackend {
  /// The skill link candidates that Git really ignores, or `nil` when Git cannot tell. One call.
  func ignoredSkillLinks() async -> Set<String>? {
    let candidates = paths.skillLinkCandidates()
    guard !candidates.isEmpty else { return [] }
    guard
      let output = try? await shell.git(
        ConfigSyncIgnoreCheck.arguments, repository: config, input: ConfigSyncIgnoreCheck.input(candidates)),
      let results = ConfigSyncIgnoreCheck.parse(output, paths: candidates)
    else { return nil }
    return Set(results.filter(\.value.ignored).keys)
  }

  /// A skill link with its exclude line that Git would still stage (a negation rule, or a tracked
  /// path) must never be committed: it is a path of this Mac. The commit stops before `add -A`.
  func refuseUnignoredSkillLinks() async throws {
    let candidates = paths.excludedSkillLinkCandidates()
    guard !candidates.isEmpty else { return }
    let output = try await git(ConfigSyncIgnoreCheck.arguments, input: ConfigSyncIgnoreCheck.input(candidates))
    guard let results = ConfigSyncIgnoreCheck.parse(output, paths: candidates) else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.gitFailed, "Cannot check the ignore rules of skill links: \(output.detail)")
    }
    let staged = candidates.filter { results[$0]?.ignored != true }
    guard !staged.isEmpty else { return }
    let described = staged.map { path in results[path]?.rule.map { "\(path) (\($0))" } ?? "\(path) (tracked)" }
    let profiles = paths.savedProfiles()
    let commands = Set(staged.map { $0.split(separator: "/").map(String.init)[1] }).sorted().map { directory in
      "`prowl skills uninstall --profile \(profiles.first { $0.directory == directory }?.id.uuidString ?? directory)`"
    }
    throw ConfigSyncError(
      ConfigSyncErrorCode.skillLinkNotIgnored,
      "Git would store the skill link \(described.joined(separator: ", ")), which is a path on this Mac. "
        + "Nothing is committed. Fix the ignore rule, or run \(commands.joined(separator: " and ")), "
        + "then sync again.")
  }
}
