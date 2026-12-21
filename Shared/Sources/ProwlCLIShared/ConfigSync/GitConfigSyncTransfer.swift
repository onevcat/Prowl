import Foundation

nonisolated public enum SyncTransferAction: String, Equatable, Sendable {
  case pull
  case push
  case sync
}

/// The values of one `pull`, `push` or `sync` run that its steps read and change.
nonisolated struct SyncTransferRun {
  let action: SyncTransferAction
  let dryRun: Bool
  let allowFindings: Bool
  /// Push findings that the user saw and allowed; they never cover a commit finding.
  let approvedPushFindings: [SyncFinding]
  let origin: String
  var connection: ConfigSyncGitState
  var warnings: [SyncWarning]
  /// A conflict that this run stopped in; it goes to `sync.json`.
  var newConflict: ConfigSyncPendingConflict?
  var findings: [SyncFinding] = []
  /// The commit object that a dry run makes for the local changes. Its push findings repeat the
  /// commit findings of the same changes.
  var predictedCommit: String?

  mutating func add(_ found: [SyncFinding]) {
    // Each scan keeps all its occurrences; only the push scan of the predicted commit is a repeat.
    findings += found.filter { predictedCommit == nil || $0.commit != predictedCommit }
  }
}

/// `prowl sync pull|push` and bare `prowl sync` (docs-ai 102, "Branch pairs", "Gate and
/// continuation"). The command never stages during a merge, never resolves a conflict, and pushes
/// only on top of the remote tip that it checked.
extension GitConfigSyncBackend {
  func transfer(
    _ action: SyncTransferAction, dryRun: Bool, allowFindings: Bool = false,
    approvedPushFindings: [SyncFinding] = [], state: inout ConfigSyncState
  ) async throws -> SyncTransferPayload {
    guard let connection = state.git else { throw Self.notConnected() }
    let discovery = try await discover()
    guard case .repository = discovery.kind else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.notConnected, "config/ is not a Git repository. Run `prowl sync setup git` again.")
    }
    var run = SyncTransferRun(
      action: action, dryRun: dryRun, allowFindings: allowFindings, approvedPushFindings: approvedPushFindings,
      origin: try await preflight(branch: connection.branch),
      connection: connection, warnings: discovery.warnings)
    defer {
      state.git = run.connection
      if let conflict = run.newConflict { state.pendingConflict = conflict }
    }

    // The gate decides; it does not write.
    if let operation = gitOperation(), operation != "merge" {
      throw ConfigSyncError(
        ConfigSyncErrorCode.gitOperationInProgress,
        "config/ has a \(operation.replacing("_", with: "-")) in progress. Finish or abort it with Git first.")
    }
    let unmerged = try await unmergedPaths()
    let inMerge = gitOperation() == "merge" || !unmerged.isEmpty
    if !inMerge { state.pendingConflict = nil }

    var committed: [String] = []
    var completedMerge = false
    if inMerge {
      guard action != .push else {
        throw ConfigSyncError(
          ConfigSyncErrorCode.mergeInProgress,
          "config/ has a merge in progress. Finish it with `prowl sync pull`, or undo it with `prowl sync abort`.")
      }
      try await continueMerge(unmerged: unmerged, action: action, dryRun: dryRun, state: &state)
      if dryRun {
        // The rest depends on the merge commit, which a dry run does not make.
        return SyncTransferPayload(
          dryRun: true, configPath: config.path(percentEncoded: false), committedPaths: [],
          pull: SyncPullResult(result: .mergeCompleted, incomingCommits: 0, incomingPaths: []), push: nil,
          warnings: run.warnings)
      }
      run.connection.firstMerge = false
      completedMerge = true
    } else {
      committed = try await changedPaths()
      if !committed.isEmpty {
        let candidate = try await scanLocalCandidate(discovery: discovery)
        run.add(candidate.findings)
        if !dryRun {
          try checkFindings(run.findings, allowed: allowFindings, remoteTip: nil)
          try await requireIdentityInRepository()
          try await commitLocalChanges(expectedTree: candidate.tree)
        }
      }
    }

    let local = try await localTip(includingChanges: dryRun && !committed.isEmpty)
    if dryRun, !committed.isEmpty { run.predictedCommit = local }
    let remoteTip = try await fetchRemote(url: run.origin, connection: &run.connection, dryRun: dryRun)

    var pullResult: SyncPullResult?
    if action != .push {
      var result = try await pull(local: local, remote: remoteTip, run: &run)
      if completedMerge, result.result == .upToDate {
        result = SyncPullResult(result: .mergeCompleted, incomingCommits: 0, incomingPaths: [])
      }
      pullResult = result
      if !dryRun {
        run.warnings += paths.profileFileWarnings(apply: true, ignoredSkillLinks: await ignoredSkillLinks())
      }
    }
    var pushResult: SyncPushResult?
    if action != .pull {
      // After a real pull, `HEAD` holds the merge; a dry run predicts it.
      let tip = dryRun ? local : try await localTip(includingChanges: false)
      pushResult = try await push(
        local: tip, remote: remoteTip, afterPull: action == .sync ? pullResult : nil, run: &run)
    }
    return SyncTransferPayload(
      dryRun: dryRun, configPath: config.path(percentEncoded: false), committedPaths: committed, pull: pullResult,
      push: pushResult, warnings: run.warnings, findings: run.findings)
  }

  func abort(dryRun: Bool, state: inout ConfigSyncState) async throws -> SyncAbortPayload {
    let discovery = try await discover()
    guard case .repository = discovery.kind else {
      return SyncAbortPayload(
        dryRun: dryRun, configPath: config.path(percentEncoded: false), aborted: false, discardedPaths: [])
    }
    guard gitOperation() == "merge" else {
      if !dryRun { state.pendingConflict = nil }
      return SyncAbortPayload(
        dryRun: dryRun, configPath: config.path(percentEncoded: false), aborted: false, discardedPaths: [])
    }
    let unmerged = try await unmergedPaths()
    let staged = try await stagedPaths()
    let discarded = Array(Set(unmerged + staged)).sorted()
    if !dryRun {
      try require(try await git(["merge", "--abort"]), "Cannot undo the merge")
      state.pendingConflict = nil
    }
    return SyncAbortPayload(
      dryRun: dryRun, configPath: config.path(percentEncoded: false), aborted: true, discardedPaths: discarded)
  }

  // MARK: - Checks

  static func notConnected() -> ConfigSyncError {
    ConfigSyncError(
      ConfigSyncErrorCode.notConnected, "This Mac is not connected. Run `prowl sync setup git <remote-url>` first.")
  }

  /// The branch and the single endpoint of `origin`, before any write.
  private func preflight(branch: String) async throws -> String {
    let current = try await currentBranch()
    guard current == branch else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.unexpectedBranch,
        "config/ is on \(current ?? "a detached HEAD"), not on \(branch). Check out \(branch) first.")
    }
    guard let origin = try await origin() else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.notConnected, "config/ has no origin. Run `prowl sync setup git <remote-url>` again.")
    }
    guard try await originHasOneEndpoint(origin) else { throw Self.pushURLUnsupported() }
    return origin
  }

  private func requireIdentityInRepository() async throws {
    let name = try await git(["config", "--get", "user.name"])
    let email = try await git(["config", "--get", "user.email"])
    guard name.succeeded, email.succeeded,
      !name.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !email.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.identityMissing,
        "Git does not know who you are. Run `git config --global user.name \"Your Name\"` and "
          + "`git config --global user.email you@example.com`, then try again.")
    }
  }

  // MARK: - Local and remote tips

  /// The commit to sync: `HEAD`, or with uncommitted changes in a dry run, a commit object that a
  /// temporary index makes (no ref changes). `nil` for an unborn branch with nothing to commit.
  private func localTip(includingChanges: Bool) async throws -> String? {
    let head = try await git(["rev-parse", "--verify", "--quiet", "HEAD"])
    let headID = head.succeeded ? head.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    guard includingChanges else { return headID }
    let index = FileManager.default.temporaryDirectory.appending(path: "prowl-sync-index-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: index) }
    let extra = ["GIT_INDEX_FILE": index.path(percentEncoded: false)]
    if let headID {
      try require(try await shell.git(["read-tree", headID], repository: config, extra: extra), "Cannot predict")
    }
    try require(try await shell.git(["add", "-A"], repository: config, extra: extra), "Cannot predict")
    let tree = try require(try await shell.git(["write-tree"], repository: config, extra: extra), "Cannot predict")
    var arguments = ["commit-tree", tree.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "-m", "dry run"]
    if let headID { arguments += ["-p", headID] }
    // A dry run must not need an identity, so the object gets a fixed one.
    let identity = [
      "GIT_AUTHOR_NAME": "Prowl", "GIT_AUTHOR_EMAIL": "prowl@localhost", "GIT_COMMITTER_NAME": "Prowl",
      "GIT_COMMITTER_EMAIL": "prowl@localhost",
    ]
    let commit = try require(try await shell.git(arguments, repository: config, extra: identity), "Cannot predict")
    return commit.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// The remote tip of the branch, checked again in this run (the cache is never the record).
  private func fetchRemote(url: String, connection: inout ConfigSyncGitState, dryRun: Bool) async throws -> String? {
    guard let tip = try await remoteTip(url: url, branch: connection.branch) else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.remoteUnreachable, "Cannot reach \(ConfigSyncGitRemote.redacted(url)).")
    }
    guard tip != nil else {
      guard !connection.remoteBranchSeen else {
        throw ConfigSyncError(
          ConfigSyncErrorCode.remoteBranchMissing,
          "The branch \(connection.branch) is gone from the remote. Prowl does not create it again. Run "
            + "`prowl sync setup git` again to start a new backup there.")
      }
      try await dropCache(branch: connection.branch)
      return nil
    }
    let fetch = try await fetchIntoCache(url: url, branch: connection.branch)
    guard fetch.succeeded else { throw unreachable(url, fetch) }
    if !dryRun { connection.remoteBranchSeen = true }
    let cache = try await git(["rev-parse", "--verify", "--quiet", Self.cacheRef(connection.branch)])
    return cache.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func isAncestor(_ ancestor: String, of descendant: String) async throws -> Bool {
    try await git(["merge-base", "--is-ancestor", ancestor, descendant]).succeeded
  }

  private func count(_ range: String) async throws -> Int {
    let output = try await git(["rev-list", "--count", range])
    return Int(output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
  }

  private func paths(from base: String?, to target: String) async throws -> [String] {
    let output =
      if let base {
        try await git(["diff", "--no-ext-diff", "--name-only", "-z", base, target])
      } else {
        try await git(["ls-tree", "-r", "--name-only", "-z", target])
      }
    return output.stdout.split(separator: "\0").map(String.init)
  }

  // MARK: - Pull

  private func pull(local: String?, remote: String?, run: inout SyncTransferRun) async throws -> SyncPullResult {
    let dryRun = run.dryRun
    guard let remote else { return SyncPullResult(result: .remoteEmpty, incomingCommits: 0, incomingPaths: []) }
    let cache = Self.cacheRef(run.connection.branch)
    guard let local else {
      try await refuseIgnoredCollisions(remote: remote)
      // An unborn branch takes the remote branch as it is.
      let result = SyncPullResult(
        result: .fastForward, incomingCommits: try await count(remote),
        incomingPaths: try await paths(from: nil, to: remote))
      if !dryRun {
        try require(try await git(Self.mergePolicy + ["--ff-only", cache]), "Cannot take the remote branch")
      }
      return result
    }
    if try await isAncestor(remote, of: local) {
      return SyncPullResult(result: .upToDate, incomingCommits: 0, incomingPaths: [])
    }
    try await refuseIgnoredCollisions(remote: remote)
    let incomingCommits = try await count("\(local)..\(remote)")
    if try await isAncestor(local, of: remote) {
      let result = SyncPullResult(
        result: .fastForward, incomingCommits: incomingCommits, incomingPaths: try await paths(from: local, to: remote))
      if !dryRun { try require(try await git(Self.mergePolicy + ["--ff-only", cache]), "Cannot fast-forward") }
      return result
    }
    let related = try await hasMergeBase(local, remote)
    guard related || run.connection.firstMerge else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.choiceRequired,
        "This Mac and the remote have different settings with no common history. Run `prowl sync setup git` again "
          + "with --merge to merge them, or with --replace-local to use the remote settings.")
    }
    let unrelated = related ? [] : ["--allow-unrelated-histories"]
    // Incoming changes are those from the merge base to the remote; local edits are not incoming.
    // Unrelated histories have no base, so every remote file is incoming.
    let base =
      related
      ? try await git(["merge-base", local, remote]).stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    let incomingPaths = try await paths(from: base, to: remote)
    if dryRun {
      let predicted = try await git(
        ["merge-tree", "--write-tree", "--name-only", "--no-messages", "-z"] + unrelated + [local, remote])
      // Exit 1 means conflicts: the tree ID, then each conflicted path, NUL-terminated (no quoting).
      let conflicts =
        predicted.succeeded
        ? [] : Array(predicted.stdout.split(separator: "\0").dropFirst().map(String.init))
      return SyncPullResult(
        result: .merged, incomingCommits: incomingCommits, incomingPaths: incomingPaths, predictedConflicts: conflicts)
    }
    let merge = try await git(Self.mergePolicy + ["--no-edit"] + unrelated + [cache])
    guard merge.succeeded else {
      let conflicted = try await conflictPaths()
      guard !conflicted.isEmpty else {
        throw ConfigSyncError(ConfigSyncErrorCode.gitFailed, "Cannot merge: \(merge.detail)")
      }
      run.newConflict = ConfigSyncPendingConflict(
        action: run.action.rawValue, paths: conflicted.map(\.path), head: local, mergeHead: mergeHead())
      throw conflictError(conflicted, action: run.action.rawValue)
    }
    run.connection.firstMerge = false
    return SyncPullResult(result: .merged, incomingCommits: incomingCommits, incomingPaths: incomingPaths)
  }

  /// Git overwrites an ignored local file that the remote tracks: `--no-overwrite-ignore` holds for
  /// a plain fast-forward, but not for the checkout of a merge or of an unborn branch. So the pull
  /// stops before any checkout when an ignored file is in the way (also a file/folder collision).
  private func refuseIgnoredCollisions(remote: String) async throws {
    // Files, not `--directory` summaries: a folder that holds only an ignored `.DS_Store` is not
    // in the way of the remote files in it.
    let ignored = try await git([
      "--no-optional-locks", "ls-files", "--others", "--ignored", "--exclude-standard", "-z",
    ])
    let ignoredPaths = ignored.stdout.split(separator: "\0").map(String.init)
      .filter { ($0 as NSString).lastPathComponent != ".DS_Store" }
    guard !ignoredPaths.isEmpty else { return }
    let remotePaths = try await paths(from: nil, to: remote)
    // On a case-insensitive volume, `Local.json` and `local.json` are one file.
    let ignoresCase =
      try await git(["config", "--bool", "core.ignorecase"]).stdout
      .trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    let key = { (path: String) in ignoresCase ? path.lowercased() : path }
    let incoming = remotePaths.map(key)
    let collisions = ignoredPaths.filter { ignored in
      let local = key(ignored)
      // The same file, a remote file at the place of a local folder, or the reverse.
      return incoming.contains { $0 == local || local.hasPrefix($0 + "/") || $0.hasPrefix(local + "/") }
    }
    guard collisions.isEmpty else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.ignoredFileInTheWay,
        "The remote has files at the place of files that Git ignores on this Mac: "
          + "\(collisions.joined(separator: ", ")). Move them away, or stop ignoring them, then pull again."
          + skillLinkHint(collisions))
    }
  }

  /// A collision with a bundled skill link of `prowl skills install` (a link with its exact exclude
  /// line) names the command that removes it.
  private func skillLinkHint(_ collisions: [String]) -> String {
    let links = Set(paths.excludedSkillLinkCandidates())
    let profiles = paths.savedProfiles()
    let hints = collisions.filter(links.contains).map { path in
      // The command names the UUID: a name can repeat, and the shell would read quotes or `$` in it.
      let directory = path.split(separator: "/").map(String.init)[1]
      let profile = profiles.first { $0.directory == directory }
      let id = profile?.id.uuidString ?? directory
      let owner = profile.map { " of profile \"\($0.name)\"" } ?? ""
      return " \(path) is a bundled skill link\(owner) from `prowl skills install`; "
        + "`prowl skills uninstall --profile \(id)` removes it."
    }
    return hints.joined()
  }

  // MARK: - Continuation

  /// Finishes a merge that the user resolved. The command never stages during a merge: the user
  /// stages each resolution (docs-ai 102, "Gate and continuation").
  private func continueMerge(
    unmerged: [String], action: SyncTransferAction, dryRun: Bool, state: inout ConfigSyncState
  ) async throws {
    let recorded = try await validPendingConflict(state.pendingConflict)
    // A record from a different merge (for example after an external `git merge --abort`) does not
    // decide the continue command: the safe default is a pull.
    let stoppedAction = recorded?.action ?? SyncTransferAction.pull.rawValue
    guard unmerged.isEmpty else {
      throw conflictError(try await conflictPaths(), action: stoppedAction)
    }
    let unstaged = try await unstagedPaths()
    guard unstaged.isEmpty else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.resolutionNotStaged,
        "Stage the resolved files with `git add` (or `git rm`) first: \(unstaged.joined(separator: ", ")).")
    }
    var checked = Set(recorded?.paths ?? [])
    checked.formUnion(try await stagedPaths())
    var withMarkers: [SyncConflictPath] = []
    for path in checked.sorted() where try await stagedContentHasMarkers(path) {
      withMarkers.append(SyncConflictPath(path: path, kind: .markersStaged))
    }
    guard withMarkers.isEmpty else { throw conflictError(withMarkers, action: stoppedAction) }
    guard !dryRun else { return }
    try await requireIdentityInRepository()
    try require(
      try await git(["-c", "rerere.enabled=false", "commit", "--quiet", "--no-edit"]), "Cannot complete the merge")
    state.pendingConflict = nil
  }

  /// Staged paths that differ from `HEAD`, from the index (no refresh).
  private func stagedPaths() async throws -> [String] {
    let output = try await git(["diff-index", "--cached", "--name-only", "-z", "HEAD"])
    return output.stdout.split(separator: "\0").map(String.init)
  }

  /// Paths whose working file differs from the index, or that are not tracked.
  private func unstagedPaths() async throws -> [String] {
    let output = try await git(["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=all"])
    guard output.succeeded else { throw ConfigSyncError(ConfigSyncErrorCode.gitFailed, "Git cannot read config/.") }
    var paths: [String] = []
    var entries = output.stdout.split(separator: "\0", omittingEmptySubsequences: true).makeIterator()
    while let entry = entries.next() {
      guard entry.count > 3 else { continue }
      let characters = Array(entry.prefix(2))
      if characters[1] != " " { paths.append(String(entry.dropFirst(3))) }
      if characters[0] == "R" || characters[0] == "C" { _ = entries.next() }
    }
    return paths
  }

  /// A staged file with conflict markers at a line start. A path with no index entry was resolved
  /// as deleted, which is valid.
  private func stagedContentHasMarkers(_ path: String) async throws -> Bool {
    let entry = try await git(["ls-files", "--stage", "-z", "--", path])
    guard !entry.stdout.isEmpty else { return false }
    let blob = try await git(["cat-file", "blob", ":\(path)"])
    guard blob.succeeded else {
      throw ConfigSyncError(ConfigSyncErrorCode.gitFailed, "Git cannot read the staged \(path): \(blob.detail)")
    }
    // `isNewline` also splits at CRLF, so a file with Windows line ends is checked too.
    return blob.stdout.split(whereSeparator: \.isNewline).contains { line in
      line.hasPrefix("<<<<<<<") || line.hasPrefix(">>>>>>>") || line.hasPrefix("=======")
    }
  }

  /// Unmerged paths with the kind from their index stages.
  private func conflictPaths() async throws -> [SyncConflictPath] {
    let output = try await git(["--no-optional-locks", "ls-files", "--unmerged", "-z"])
    var stages: [(String, Set<Int>)] = []
    for entry in output.stdout.split(separator: "\0") {
      guard let tab = entry.firstIndex(of: "\t") else { continue }
      let fields = entry[..<tab].split(separator: " ")
      let path = String(entry[entry.index(after: tab)...])
      let stage = fields.count == 3 ? Int(fields[2]) ?? 0 : 0
      if stages.last?.0 == path { stages[stages.count - 1].1.insert(stage) } else { stages.append((path, [stage])) }
    }
    return stages.map { SyncConflictPath(path: $0.0, kind: SyncConflictPath.Kind(stages: $0.1)) }
  }

  /// `git merge` with the policy of this command, whatever the user's Git config says: no rerere
  /// (it could resolve or stage a conflict for the user), fast-forward when it can and a merge
  /// commit when it cannot (`merge.ff=only` would stop every merge), and no overwrite of an
  /// ignored local file that the remote tracks.
  static let mergePolicy = [
    "-c", "rerere.enabled=false", "-c", "rerere.autoUpdate=false", "-c", "merge.ff=true", "merge", "--quiet",
    "--no-overwrite-ignore",
  ]

  private func conflictError(_ paths: [SyncConflictPath], action: String) -> ConfigSyncError {
    let details = SyncConflictDetails.make(paths: paths, action: action, syncPaths: self.paths)
    return ConfigSyncError(
      ConfigSyncErrorCode.mergeConflict,
      "The merge stopped with conflicts in \(paths.map(\.path).joined(separator: ", ")). Resolve them and stage "
        + "them, then run `\(details.continueCommand)`; or undo the pull with `\(details.abortCommand)`.",
      conflict: details)
  }

  // MARK: - Push

  private func push(
    local: String?, remote: String?, afterPull: SyncPullResult?, run: inout SyncTransferRun
  ) async throws -> SyncPushResult {
    let dryRun = run.dryRun
    let origin = run.origin
    let destination = ConfigSyncGitRemote.redacted(origin)
    let branch = run.connection.branch
    guard let local else {
      return SyncPushResult(
        result: .nothingToPush, destination: destination, branch: branch, outgoingCommits: 0, firstPush: false)
    }
    var outgoing: Int
    if let remote {
      if local == remote {
        return SyncPushResult(
          result: .upToDate, destination: destination, branch: branch, outgoingCommits: 0, firstPush: false)
      }
      if try await isAncestor(remote, of: local) {
        outgoing = try await count("\(remote)..\(local)")
      } else if dryRun, let afterPull, afterPull.result != .upToDate {
        // A dry run of `sync`: the pull would put the remote tip into the history first.
        guard afterPull.result != .fastForward else {
          return SyncPushResult(
            result: .upToDate, destination: destination, branch: branch, outgoingCommits: 0, firstPush: false)
        }
        outgoing = try await count("\(remote)..\(local)") + 1
      } else {
        throw ConfigSyncError(
          ConfigSyncErrorCode.behindRemote,
          "The remote has changes that this Mac does not have. Run `prowl sync` to pull them first.")
      }
    } else {
      outgoing = try await count(local)
    }
    let firstPush = remote == nil
    let outgoingFindings = try await scanOutgoing(local: local, remote: remote)
    run.add(outgoingFindings)
    if !dryRun {
      try checkFindings(
        outgoingFindings, allowed: run.allowFindings, remoteTip: remote, approved: run.approvedPushFindings)
    }
    switch try await visibility(of: origin) {
    case .public:
      throw ConfigSyncError(
        ConfigSyncErrorCode.remotePublic, "\(destination) is a public repository. Prowl does not push settings there.")
    case .unknown:
      run.warnings.append(
        SyncWarning(
          code: SyncWarning.visibilityUnknown,
          message: "Prowl cannot check whether this remote is private. Make sure that it is."))
    case .private, .internal:
      break
    }
    let result = SyncPushResult(
      result: .pushed, destination: destination, branch: branch, outgoingCommits: outgoing, firstPush: firstPush)
    if dryRun { return result }

    // The lease makes the push conditional on the tip that this run checked: a branch that moved,
    // was deleted, rewound or created since then rejects it, and the remote does not change.
    let pushed = try await git(
      [
        "push", "--quiet", "--force-with-lease=refs/heads/\(branch):\(remote ?? "")", origin,
        "\(local):refs/heads/\(branch)",
      ], timeout: shell.networkTimeout)
    guard pushed.succeeded else {
      let text = pushed.stderr.lowercased()
      if text.contains("stale info") || text.contains("rejected") || text.contains("fetch first") {
        throw ConfigSyncError(
          ConfigSyncErrorCode.pushRejected,
          "The remote changed while Prowl was pushing. Run `prowl sync` again to pull the new changes.")
      }
      throw unreachable(origin, pushed)
    }
    run.connection.remoteBranchSeen = true
    _ = try await git(["update-ref", Self.cacheRef(branch), local])
    if firstPush {
      _ = try await git(["config", "branch.\(branch).remote", "origin"])
      _ = try await git(["config", "branch.\(branch).merge", "refs/heads/\(branch)"])
    }
    return result
  }
}
