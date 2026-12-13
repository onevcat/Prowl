import Foundation

/// The findings scan of config sync (docs-ai 102, "Findings"): the changes before each commit that
/// the command makes, and the outgoing commits before each push.
extension GitConfigSyncBackend {
  /// Diff output with a fixed format, whatever the user's Git config says: `a/` and `b/` prefixes
  /// and paths without octal quoting, so the scanner always finds the file of each added line.
  static let diffOptions = [
    "-c", "diff.noprefix=false", "-c", "diff.mnemonicPrefix=false", "-c", "core.quotePath=false",
  ]
  /// `--text`: a `-diff` attribute would show only "Binary files differ". `--inter-hunk-context=0`
  /// keeps `diff.interHunkContext` from joining hunks, `--no-textconv` shows the stored bytes, not a
  /// configured conversion.
  static let diffFormat = [
    "-U0", "--text", "--inter-hunk-context=0", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames",
    "--src-prefix=a/", "--dst-prefix=b/",
  ]

  /// The added lines of the changes that `git add -A` would commit: a copy of the real index gets
  /// the same `add -A`, so ignored files and files that the user staged by force count as they
  /// will in the commit. The real index does not change, so a stop leaves nothing staged.
  func scanLocalChanges(discovery: ConfigFolderDiscovery) async throws -> [SyncFinding] {
    try await scanLocalCandidate(discovery: discovery).findings
  }

  /// The findings and the tree that the scan checked. The commit must be that tree
  /// (`commitLocalChanges(expectedTree:)`).
  func scanLocalCandidate(discovery: ConfigFolderDiscovery) async throws -> (findings: [SyncFinding], tree: String?) {
    guard case .repository = discovery.kind else { return (try await scanFolderFiles(), nil) }
    let index = FileManager.default.temporaryDirectory.appending(path: "prowl-sync-scan-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: index) }
    let realIndex = config.appending(path: ".git/index")
    if FileManager.default.fileExists(atPath: realIndex.path(percentEncoded: false)) {
      try FileManager.default.copyItem(at: realIndex, to: index)
    }
    let extra = ["GIT_INDEX_FILE": index.path(percentEncoded: false)]
    let head = try await git(["rev-parse", "--verify", "--quiet", "HEAD"])
    let base: String
    if head.succeeded {
      base = head.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    } else {
      let empty = try require(try await git(["hash-object", "-t", "tree", "/dev/null"]), "Cannot scan")
      base = empty.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    try require(try await shell.git(["add", "-A"], repository: config, extra: extra), "Cannot scan")
    let diff = try require(
      try await shell.git(
        Self.diffOptions + ["diff", "--cached"] + Self.diffFormat + [base], repository: config, extra: extra),
      "Cannot scan")
    let tree = try require(try await shell.git(["write-tree"], repository: config, extra: extra), "Cannot scan")
    return (
      ConfigSyncScanner.scan(diff: diff.stdout, stage: .commit),
      tree.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    )
  }

  /// A folder that is not a repository yet: the files that the first `git add -A` would take (a
  /// throwaway Git folder applies `.gitignore` and the global excludes), with every line new.
  private func scanFolderFiles() async throws -> [SyncFinding] {
    let scratch = FileManager.default.temporaryDirectory.appending(path: "prowl-sync-files-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: scratch) }
    try require(
      try await shell.gitOutside(
        ["init", "--quiet", "--bare", scratch.path(percentEncoded: false)], timeout: ConfigSyncShell.localTimeout),
      "Cannot scan")
    let root = config.path(percentEncoded: false)
    let listed = try require(
      try await shell.gitOutside(
        [
          "--git-dir=\(scratch.path(percentEncoded: false))", "--work-tree=\(root)", "ls-files", "--others",
          "--exclude-standard", "-z",
        ], directory: config, timeout: ConfigSyncShell.localTimeout),
      "Cannot scan")
    var findings: [SyncFinding] = []
    for path in listed.stdout.split(separator: "\0").map(String.init)
    where (path as NSString).lastPathComponent != ".DS_Store" {
      let full = (root as NSString).appendingPathComponent(path)
      // Git stores a link as its destination text, not as the file that it points to.
      if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: full) {
        findings += ConfigSyncScanner.scan(line: destination, stage: .commit, commit: nil, path: path, line: 1)
        continue
      }
      guard let data = FileManager.default.contents(atPath: full),
        !data.contains(0), let text = String(bytes: data, encoding: .utf8)
      else { continue }
      for (offset, line) in ConfigSyncScanner.lines(text).enumerated() {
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
      // `--root`: `log.showRoot=false` would hide the patch of a first commit on a first push.
      try await git(
        Self.diffOptions + ["log", "-p", "--root"] + Self.diffFormat + ["--remerge-diff", "--format=commit %H", range]),
      "Cannot scan the outgoing commits")
    return ConfigSyncScanner.scan(diff: log.stdout, stage: .push)
  }

  /// `FINDINGS_BLOCK_COMMIT` or `FINDINGS_BLOCK_PUSH` when a finding blocks and the user did not allow it.
  /// `approved` lets the run pass only when it covers every blocking finding (Settings › Send
  /// Anyway). Otherwise the error lists the complete set again, so the next approval is complete.
  func checkFindings(
    _ findings: [SyncFinding], allowed: Bool, remoteTip: String?, approved: [SyncFinding] = []
  ) throws {
    let blocking = findings.filter(\.blocks)
    guard !blocking.isEmpty, !allowed, !blocking.allSatisfy(approved.contains) else { return }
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
