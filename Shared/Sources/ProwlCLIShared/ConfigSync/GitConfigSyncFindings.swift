import Foundation

/// The findings scan of config sync (docs-ai 102, "Findings"): the changes before each commit that
/// the command makes, and the outgoing commits before each push.
extension GitConfigSyncBackend {
  /// The added lines of the local changes, through a temporary index: the real index stays as it
  /// is, so a blocked commit leaves nothing staged.
  func scanLocalChanges(discovery: ConfigFolderDiscovery) async throws -> [SyncFinding] {
    guard case .repository = discovery.kind else { return scanFolderFiles() }
    let index = FileManager.default.temporaryDirectory.appending(path: "prowl-sync-scan-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: index) }
    let extra = ["GIT_INDEX_FILE": index.path(percentEncoded: false)]
    let head = try await git(["rev-parse", "--verify", "--quiet", "HEAD"])
    let base: String
    if head.succeeded {
      base = head.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      try require(try await shell.git(["read-tree", base], repository: config, extra: extra), "Cannot scan")
    } else {
      let empty = try require(try await git(["hash-object", "-t", "tree", "/dev/null"]), "Cannot scan")
      base = empty.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    try require(try await shell.git(["add", "-A"], repository: config, extra: extra), "Cannot scan")
    let diff = try require(
      try await shell.git(
        ["diff", "--cached", "-U0", "--no-color", "--no-ext-diff", "--no-renames", base], repository: config,
        extra: extra),
      "Cannot scan")
    return ConfigSyncScanner.scan(diff: diff.stdout, stage: .commit)
  }

  /// A folder that is not a repository yet: every line of every text file is new.
  private func scanFolderFiles() -> [SyncFinding] {
    let root = config.path(percentEncoded: false)
    guard let enumerator = FileManager.default.enumerator(atPath: root) else { return [] }
    var findings: [SyncFinding] = []
    while let path = enumerator.nextObject() as? String {
      if path == ".git" || path.hasSuffix("/.git") {
        enumerator.skipDescendants()
        continue
      }
      guard enumerator.fileAttributes?[.type] as? FileAttributeType == .typeRegular,
        (path as NSString).lastPathComponent != ".DS_Store",
        let data = FileManager.default.contents(atPath: (root as NSString).appendingPathComponent(path)),
        !data.contains(0), let text = String(bytes: data, encoding: .utf8)
      else { continue }
      for (offset, line) in text.split(whereSeparator: \.isNewline).enumerated() {
        findings += ConfigSyncScanner.scan(
          line: String(line), stage: .commit, commit: nil, path: path, line: offset + 1)
      }
    }
    return findings
  }

  /// The added lines of each commit that a push would send. `--remerge-diff` shows what a merge
  /// commit adds beyond its parents, for example a conflict resolution.
  func scanOutgoing(local: String, remote: String?) async throws -> [SyncFinding] {
    let range = remote.map { "\($0)..\(local)" } ?? local
    let log = try require(
      try await git(
        [
          "log", "-p", "-U0", "--no-color", "--no-ext-diff", "--no-renames", "--remerge-diff", "--format=commit %H",
          range,
        ]),
      "Cannot scan the outgoing commits")
    return ConfigSyncScanner.scan(diff: log.stdout, stage: .push)
  }

  /// `FINDINGS_BLOCK_COMMIT` or `FINDINGS_BLOCK_PUSH` when a finding blocks and the user did not allow it.
  func checkFindings(_ findings: [SyncFinding], allowed: Bool, remoteTip: String?) throws {
    let blocking = findings.filter(\.blocks)
    guard !blocking.isEmpty, !allowed else { return }
    let list = blocking.prefix(5).map { finding in
      "\(finding.path)\(finding.line.map { ":\($0)" } ?? "") (\(finding.kind.rawValue.replacing("_", with: " ")))"
    }.joined(separator: ", ")
    let more = blocking.count > 5 ? " and \(blocking.count - 5) more" : ""
    let folder = config.path(percentEncoded: false).trimmingSuffix("/")
    if blocking.first?.stage == .commit {
      let advice =
        "Remove the value from the file (put a secret in an environment variable row of the Agent Profile, not in a "
        + "command or an argument), then run the command again. When the value is not a secret, run the command "
        + "again with --allow-findings."
      throw ConfigSyncError(
        ConfigSyncErrorCode.findingsBlockCommit, "Prowl did not commit: it found \(list)\(more). \(advice)",
        findings: SyncFindingsDetails(findings: blocking, advice: advice))
    }
    let advice =
      if let remoteTip {
        "The value is in a commit that is not pushed yet. Run `git -C '\(folder)' reset --soft \(remoteTip)` to undo "
          + "the local commits and keep their files, remove the value, then run the command again. When the value is "
          + "not a secret, run the command again with --allow-findings."
      } else {
        "The value is in a local commit, and the remote has no commits yet. Rewrite the local commits without the "
          + "value (for example ask a coding agent to do it), then run the command again. When the value is not a "
          + "secret, run the command again with --allow-findings."
      }
    throw ConfigSyncError(
      ConfigSyncErrorCode.findingsBlockPush, "Prowl did not push: it found \(list)\(more). \(advice)",
      findings: SyncFindingsDetails(findings: blocking, advice: advice))
  }
}
