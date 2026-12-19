import Foundation

/// `prowl sync setup git` (docs-ai 102, "Setup"). Setup never merges and never pushes. It makes
/// all its checks before its first write, and each step is safe to repeat.
nonisolated public struct GitSyncSetupRequest: Equatable, Sendable {
  public enum Remote: Equatable, Sendable {
    case url(String)
    /// A private GitHub repository through `gh`: used when it exists, else created.
    case create(String)
  }

  public enum Choice: Equatable, Sendable {
    case merge
    case replaceLocal
  }

  public var remote: Remote
  public var branch: String?
  public var choice: Choice?
  public var dryRun: Bool
  /// The user checked the findings, and the commit may contain them.
  public var allowFindings: Bool
  /// Settings connects with automatic sync on; `prowl sync setup` connects with it off (S5).
  public var enablesAutomaticSync: Bool

  public init(
    remote: Remote, branch: String? = nil, choice: Choice? = nil, dryRun: Bool = false, allowFindings: Bool = false,
    enablesAutomaticSync: Bool = false
  ) {
    self.remote = remote
    self.branch = branch
    self.choice = choice
    self.dryRun = dryRun
    self.allowFindings = allowFindings
    self.enablesAutomaticSync = enablesAutomaticSync
  }
}

extension GitConfigSyncBackend {
  private struct ResolvedRemote {
    var url: String
    var createsRepository: Bool
    var createName: String?
  }

  /// The result of the checks: what the execute step writes.
  private struct SetupPlan {
    var discovery: ConfigFolderDiscovery
    var remote: ResolvedRemote
    var existingOrigin: String?
    var branch: String
    var remoteBranches: [String]
    var visibility: SyncRemoteVisibility
    var row: SyncSetupPayload.Row
    var choice: SyncSetupPayload.Choice
    var commits: Bool
    /// Links in the final `config/`; a clone replaces them with the links of the remote tree.
    var warnings: [SyncWarning]
    var findings: [SyncFinding] = []
    /// `--create` names a repository that does not exist yet.
    var createsRepository: Bool { createName != nil }
    var createName: String?

    var remoteHasBranch: Bool { remoteBranches.contains(branch) }
  }

  func setup(
    _ request: GitSyncSetupRequest, previous: ConfigSyncState?, trash: @Sendable (URL) throws -> Void
  ) async throws -> SyncSetupPayload {
    var plan = try await planSetup(request)
    let report = payload(plan, dryRun: request.dryRun)
    if request.dryRun { return report }

    if let name = plan.createName {
      let created = try await shell.gh(["repo", "create", name, "--private"])
      guard created.succeeded else {
        throw ConfigSyncError(ConfigSyncErrorCode.ghFailed, "gh cannot create \(name): \(created.detail)")
      }
      plan.remote = try await resolveRemote(.create(name))
      guard !plan.remote.createsRepository else {
        throw ConfigSyncError(ConfigSyncErrorCode.ghFailed, "gh created \(name), but cannot find it.")
      }
      // The URL of a new repository is known only now; check it before the local writes.
      try await checkProspectiveEndpoint(plan.remote.url)
    }
    switch plan.row {
    case .clone:
      try await replace(url: plan.remote.url, branch: plan.branch, trash: trash)
      plan.warnings = try await discover().warnings
    case .initialize, .commit:
      try await initializeOrAdopt(discovery: plan.discovery, branch: plan.branch)
      // Before the commit, so that Finder files are not staged.
      try addLocalExclude(in: config)
      if plan.commits {
        // Again on the repository itself, right before the commit: the files can change while
        // setup waits for the network (for example `gh repo create`).
        let repository = ConfigFolderDiscovery(kind: .repository(unborn: false), userEntryCount: 0, links: [])
        let candidate = try await scanLocalCandidate(discovery: repository)
        plan.findings = candidate.findings
        try checkFindings(plan.findings, allowed: request.allowFindings, remoteTip: nil)
        try await commitLocalChanges(expectedTree: candidate.tree)
      }
      if plan.existingOrigin == nil {
        try await require(git(["remote", "add", "origin", plan.remote.url]), "Cannot add the remote")
        // The plan checked the URL in a throwaway repository; a rule in config/.git/config can still differ.
        guard let added = try await origin(), try await originHasOneEndpoint(added) else {
          _ = try await git(["remote", "remove", "origin"])
          throw Self.pushURLUnsupported()
        }
      }
    }

    let state = ConfigSyncState(
      backend: Self.id,
      git: ConfigSyncGitState(
        branch: plan.branch, remoteBranchSeen: plan.remoteHasBranch, firstMerge: plan.choice == .merge),
      lastRun: previous?.lastRun,
      autoSync: ConfigSyncAutoSync(
        enabled: request.enablesAutomaticSync,
        destination: request.enablesAutomaticSync ? try await origin().map(ConfigSyncGitRemote.redacted) : nil))
    try state.save(to: paths.state)
    plan.warnings += paths.profileFileWarnings(apply: true)
    return payload(plan, dryRun: false)
  }

  /// All checks of setup, before any write except the fetch cache.
  private func planSetup(_ request: GitSyncSetupRequest) async throws -> SetupPlan {
    if let branch = request.branch {
      let valid = try await shell.gitOutside(
        ["check-ref-format", "--branch", branch], timeout: ConfigSyncShell.localTimeout)
      guard valid.succeeded else {
        throw ConfigSyncError(CLIErrorCode.invalidArgument, "\(branch) is not a valid branch name.")
      }
    }
    let discovery = try await discover()
    try await gate(discovery)
    let remote = try await resolveRemote(request.remote)
    let existingOrigin = try await checkOrigin(discovery: discovery, remote: remote)
    let (remoteBranches, defaultBranch) = try await inventory(remote)
    let branch = try ConfigSyncGitRemote.selectBranch(
      requested: request.branch, remoteBranches: remoteBranches, defaultBranch: defaultBranch)
    if existingOrigin == nil, !remote.createsRepository { try await checkProspectiveEndpoint(remote.url) }
    let visibility: SyncRemoteVisibility = remote.createsRepository ? .private : try await visibility(of: remote.url)
    if visibility == .public {
      throw ConfigSyncError(
        ConfigSyncErrorCode.remotePublic,
        "\(ConfigSyncGitRemote.redacted(remote.url)) is a public repository. Use a private repository.")
    }
    try await checkBranch(discovery: discovery, branch: branch)
    let (row, choice) = try await rowAndChoice(
      discovery: discovery, request: request, url: remote.url, branch: branch,
      remoteHasBranch: remoteBranches.contains(branch))
    let commits = row == .commit ? try await hasSomethingToCommit(discovery) : false
    let findings = commits ? try await scanLocalChanges(discovery: discovery) : []
    // Before any write, also before `--create`. A dry run reports the findings instead.
    if !request.dryRun { try checkFindings(findings, allowed: request.allowFindings, remoteTip: nil) }
    if commits { try await requireIdentity(discovery) }
    return SetupPlan(
      discovery: discovery, remote: remote, existingOrigin: existingOrigin, branch: branch,
      remoteBranches: remoteBranches, visibility: visibility, row: row, choice: choice, commits: commits,
      warnings: discovery.warnings, findings: findings, createName: remote.createName)
  }

  private func payload(_ plan: SetupPlan, dryRun: Bool) -> SyncSetupPayload {
    var warnings = plan.warnings
    if plan.visibility == .unknown {
      warnings.append(
        SyncWarning(
          code: SyncWarning.visibilityUnknown,
          message: "Prowl cannot check whether this remote is private. Make sure that it is."))
    }
    return SyncSetupPayload(
      dryRun: dryRun, configPath: config.path(percentEncoded: false),
      remote: ConfigSyncGitRemote.redacted(plan.remote.url), branch: plan.branch,
      remoteEmpty: plan.remoteBranches.isEmpty, visibility: plan.visibility, row: plan.row, choice: plan.choice,
      createsRepository: plan.createsRepository,
      steps: plannedSteps(plan), warnings: warnings, findings: plan.findings)
  }

  // MARK: - Checks

  /// The current `origin` of a repository; it must be the setup URL and its only push URL.
  private func checkOrigin(discovery: ConfigFolderDiscovery, remote: ResolvedRemote) async throws -> String? {
    guard case .repository = discovery.kind, let origin = try await origin() else { return nil }
    // `remote get-url` applies `url.*.insteadOf`, so the setup URL is compared after the same rewrite.
    let requested = try await shell.gitOutside(
      ["ls-remote", "--get-url", remote.url], timeout: ConfigSyncShell.localTimeout)
    let expanded = requested.succeeded ? requested.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : remote.url
    guard !remote.createsRepository, origin == remote.url || origin == expanded else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.originMismatch,
        "config/ has the remote \(ConfigSyncGitRemote.redacted(origin)), not "
          + "\(ConfigSyncGitRemote.redacted(remote.url)). Run setup with that URL, or change origin with "
          + "`git remote set-url`.")
    }
    guard try await originHasOneEndpoint(origin) else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.pushURLUnsupported,
        Self.pushURLUnsupported().message)
    }
    return origin
  }

  /// The branches of the remote and its default branch. A repository that `--create` makes is empty.
  private func inventory(_ remote: ResolvedRemote) async throws -> ([String], String?) {
    guard !remote.createsRepository else { return ([], nil) }
    let heads = try await shell.gitOutside(["ls-remote", "--heads", remote.url])
    guard heads.succeeded else { throw unreachable(remote.url, heads) }
    let branches = ConfigSyncGitRemote.branches(lsRemoteOutput: heads.stdout)
    guard !branches.isEmpty else { return ([], nil) }
    let symref = try await shell.gitOutside(["ls-remote", "--symref", remote.url, "HEAD"])
    return (branches, ConfigSyncGitRemote.defaultBranch(symrefOutput: symref.stdout))
  }

  /// A repository with commits must be on the setup branch.
  private func checkBranch(discovery: ConfigFolderDiscovery, branch: String) async throws {
    guard discovery.hasCommits else { return }
    guard let current = try await currentBranch() else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.unexpectedBranch, "config/ has a detached HEAD. Check out \(branch) first.")
    }
    guard current == branch else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.unexpectedBranch, "config/ is on \(current), not on \(branch). Check out \(branch) first.")
    }
  }

  /// The gate decision for setup: never during a merge or another Git operation (docs-ai 102, "Gate").
  func gate(_ discovery: ConfigFolderDiscovery) async throws {
    guard case .repository = discovery.kind else { return }
    let operation = gitOperation()
    // A rebase, cherry-pick or revert also leaves unmerged paths; its own recovery applies to them.
    if let operation, operation != "merge" {
      throw ConfigSyncError(
        ConfigSyncErrorCode.gitOperationInProgress,
        "config/ has a \(operation.replacing("_", with: "-")) in progress. Finish or abort it with Git first.")
    }
    let unmerged = try await unmergedPaths()
    if operation == "merge" || !unmerged.isEmpty {
      throw ConfigSyncError(
        ConfigSyncErrorCode.mergeInProgress,
        "config/ has a merge in progress. Finish it with `prowl sync pull`, or undo it with `prowl sync abort`.")
    }
  }

  private func resolveRemote(_ remote: GitSyncSetupRequest.Remote) async throws -> ResolvedRemote {
    switch remote {
    case .url(let url):
      return ResolvedRemote(url: url, createsRepository: false)
    case .create(let name):
      let view = try await shell.gh(["repo", "view", name, "--json", "url,sshUrl,visibility"])
      guard view.succeeded else {
        // gh reports a missing repository this way; any other failure (for example no sign-in) stops.
        guard view.stderr.contains("Could not resolve to a Repository") else {
          throw ConfigSyncError(ConfigSyncErrorCode.ghFailed, "gh cannot read \(name): \(view.detail)")
        }
        return ResolvedRemote(url: name, createsRepository: true, createName: name)
      }
      struct View: Decodable {
        let url: String
        let sshUrl: String
        let visibility: String
      }
      guard let info = try? JSONDecoder().decode(View.self, from: Data(view.stdout.utf8)) else {
        throw ConfigSyncError(ConfigSyncErrorCode.ghFailed, "gh gave an answer for \(name) that Prowl cannot read.")
      }
      guard info.visibility.lowercased() != "public" else {
        throw ConfigSyncError(
          ConfigSyncErrorCode.remotePublic, "\(info.url) is a public repository. Use a private repository.")
      }
      let usesSSH =
        try await shell.gh(["config", "get", "git_protocol", "-h", "github.com"]).stdout
        .trimmingCharacters(in: .whitespacesAndNewlines) == "ssh"
      return ResolvedRemote(url: usesSSH ? info.sshUrl : info.url + ".git", createsRepository: false)
    }
  }

  private func rowAndChoice(
    discovery: ConfigFolderDiscovery, request: GitSyncSetupRequest, url: String, branch: String, remoteHasBranch: Bool
  ) async throws -> (SyncSetupPayload.Row, SyncSetupPayload.Choice) {
    if discovery.isEmpty { return (remoteHasBranch ? .clone : .initialize, .none) }
    guard remoteHasBranch else { return (.commit, .none) }
    // The choice comes from the pair of histories, so a retry gives the same answer. With a common
    // history there is nothing to choose: `--replace-local` does not throw away local commits.
    if discovery.hasCommits {
      let fetch = try await fetchIntoCache(url: url, branch: branch)
      guard fetch.succeeded else { throw unreachable(url, fetch) }
      if try await hasMergeBase("HEAD", Self.cacheRef(branch)) { return (.commit, .none) }
    }
    if request.choice == .replaceLocal { return (.clone, .replace) }
    guard request.choice == .merge else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.choiceRequired,
        "This Mac and the remote have different settings. Run setup again with --merge to merge them in the first "
          + "`prowl sync`, or with --replace-local to use the remote settings (this Mac's config/ goes to the Trash).")
    }
    return (.commit, .merge)
  }

  private func hasSomethingToCommit(_ discovery: ConfigFolderDiscovery) async throws -> Bool {
    switch discovery.kind {
    case .missing: false
    case .folder: discovery.userEntryCount > 0
    case .repository: try await !changedPaths().isEmpty
    }
  }

  private func requireIdentity(_ discovery: ConfigFolderDiscovery) async throws {
    func value(_ key: String) async throws -> String {
      let output =
        if case .repository = discovery.kind {
          try await git(["config", "--get", key])
        } else {
          try await shell.gitOutside(["config", "--get", key], timeout: ConfigSyncShell.localTimeout)
        }
      return output.succeeded ? output.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }
    guard try await !value("user.name").isEmpty, try await !value("user.email").isEmpty else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.identityMissing,
        "Git does not know who you are. Run `git config --global user.name \"Your Name\"` and "
          + "`git config --global user.email you@example.com`, then run setup again.")
    }
  }

  private func plannedSteps(_ plan: SetupPlan) -> [String] {
    var steps: [String] = []
    if let name = plan.createName { steps.append("Create the private GitHub repository \(name)") }
    switch plan.row {
    case .clone:
      steps.append("Clone \(plan.branch) into a temporary folder")
      if plan.discovery.kind != .missing { steps.append("Move this Mac's config/ to the Trash") }
      steps.append("Put the clone in place of config/")
    case .initialize, .commit:
      switch plan.discovery.kind {
      case .missing, .folder: steps.append("Start a Git repository in config/ on \(plan.branch)")
      case .repository(unborn: true): steps.append("Use the branch \(plan.branch)")
      case .repository(unborn: false): break
      }
      if plan.commits { steps.append("Commit the files of config/") }
      if plan.existingOrigin == nil {
        steps.append("Set origin to \(ConfigSyncGitRemote.redacted(plan.remote.url))")
      }
    }
    steps.append("Write sync.json")
    return steps
  }

  // MARK: - Writes

  private func initializeOrAdopt(discovery: ConfigFolderDiscovery, branch: String) async throws {
    switch discovery.kind {
    case .missing, .folder:
      try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
      try await require(
        shell.gitOutside(
          ["init", "--quiet", "-b", branch, config.path(percentEncoded: false)], directory: paths.root,
          timeout: ConfigSyncShell.localTimeout),
        "Cannot start a repository in config/")
    case .repository(unborn: true):
      try await require(git(["symbolic-ref", "HEAD", "refs/heads/\(branch)"]), "Cannot select the branch")
    case .repository(unborn: false):
      break
    }
  }

  /// Stages everything and commits. With `expectedTree`, the staged tree must be the tree that the
  /// scan checked: a file that changed in between would enter history unchecked, so the index goes
  /// back to how it was and the run stops.
  func commitLocalChanges(expectedTree: String? = nil) async throws {
    let before = try await git(["write-tree"])
    try await require(git(["add", "-A"]), "Cannot stage the files of config/")
    if let expectedTree {
      let staged = try require(try await git(["write-tree"]), "Cannot read the staged files")
      guard staged.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == expectedTree else {
        if before.succeeded {
          _ = try await git(["read-tree", before.stdout.trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        throw ConfigSyncError(
          ConfigSyncErrorCode.changedDuringRun,
          "Files in config/ changed while Prowl checked them. Nothing is committed; run the command again.")
      }
    }
    let staged = try await git(["diff", "--cached", "--quiet"])
    guard !staged.succeeded else { return }
    try await require(git(["commit", "--quiet", "--no-edit", "-m", Self.commitMessage()]), "Cannot commit config/")
  }

  static func commitMessage() -> String {
    let name = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    return "Sync from \(name)"
  }

  /// `.DS_Store` goes in `.git/info/exclude`, which stays on this Mac and needs no commit.
  private func addLocalExclude(in repository: URL) throws {
    let info = repository.appending(path: ".git/info", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: info, withIntermediateDirectories: true)
    let exclude = info.appending(path: "exclude")
    // Bytes, not text: the file can hold comments in any encoding, and its rules must stay.
    var current: Data
    do {
      current = try Data(contentsOf: exclude)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      current = Data()
    }
    let lines = current.split(separator: UInt8(ascii: "\n")).map { Data($0) }
    guard !lines.contains(Data(".DS_Store".utf8)) else { return }
    if let last = current.last, last != UInt8(ascii: "\n") { current.append(UInt8(ascii: "\n")) }
    current.append(Data(".DS_Store\n".utf8))
    try current.write(to: exclude, options: [.atomic])
  }

  /// Clones into a temporary folder, checks the clone, and only then swaps it with `config/`. A
  /// failure before the swap leaves `config/` as it was (docs-ai 102, "Replace").
  private func replace(url: String, branch: String, trash: @Sendable (URL) throws -> Void) async throws {
    let fileManager = FileManager.default
    let token = UUID().uuidString
    let clone = paths.root.appending(path: "config.sync-\(token)", directoryHint: .isDirectory)
    var cloneInPlace = false
    defer { if !cloneInPlace { try? fileManager.removeItem(at: clone) } }

    let cloned = try await shell.gitOutside(
      [
        "clone", "--quiet", "--origin", "origin", "--single-branch", "--branch", branch, "--no-tags", url,
        clone.path(percentEncoded: false),
      ],
      directory: paths.root)
    guard cloned.succeeded else { throw unreachable(url, cloned) }
    let head = try await shell.git(["symbolic-ref", "--quiet", "--short", "HEAD"], repository: clone)
    let files = try await shell.git(["ls-files"], repository: clone)
    guard head.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == branch, !files.stdout.isEmpty else {
      throw ConfigSyncError(ConfigSyncErrorCode.replaceFailed, "The clone of \(branch) is empty or incomplete.")
    }
    let cloneOrigin = try await shell.git(["remote", "get-url", "origin"], repository: clone)
    guard
      try await originHasOneEndpoint(
        cloneOrigin.stdout.trimmingCharacters(in: .whitespacesAndNewlines), repository: clone)
    else { throw Self.pushURLUnsupported() }
    try addLocalExclude(in: clone)

    let old = paths.root.appending(path: "config.sync-old-\(token)", directoryHint: .isDirectory)
    let hadConfig = fileManager.fileExists(atPath: config.path(percentEncoded: false))
    if hadConfig { try fileManager.moveItem(at: config, to: old) }
    do {
      try fileManager.moveItem(at: clone, to: config)
      cloneInPlace = true
    } catch {
      if hadConfig { try? fileManager.moveItem(at: old, to: config) }
      throw ConfigSyncError(ConfigSyncErrorCode.replaceFailed, "Cannot put the clone in place of config/.")
    }
    // The old folder stays next to config/ when the Trash is not available.
    if hadConfig { try? trash(old) }
  }

  /// Git applies `url.*.pushInsteadOf` only to a configured remote, so a new origin is tried in a
  /// throwaway repository before any write to `config/`.
  private func checkProspectiveEndpoint(_ url: String) async throws {
    let scratch = FileManager.default.temporaryDirectory
      .appending(path: "prowl-sync-endpoint-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: scratch) }
    try await require(
      shell.gitOutside(
        ["init", "--quiet", "--bare", scratch.path(percentEncoded: false)], timeout: ConfigSyncShell.localTimeout),
      "Cannot check the remote URL")
    let path = scratch.path(percentEncoded: false)
    let added = try await shell.gitOutside(
      ["--git-dir=\(path)", "remote", "add", "origin", url], timeout: ConfigSyncShell.localTimeout)
    try require(added, "Cannot check the remote URL")
    let fetch = try await shell.gitOutside(
      ["--git-dir=\(path)", "remote", "get-url", "origin"], timeout: ConfigSyncShell.localTimeout)
    let push = try await shell.gitOutside(
      ["--git-dir=\(path)", "remote", "get-url", "--push", "--all", "origin"], timeout: ConfigSyncShell.localTimeout)
    let fetchURL = fetch.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    let pushURLs = push.stdout.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    guard fetch.succeeded, push.succeeded, pushURLs == [fetchURL] else { throw Self.pushURLUnsupported() }
  }

  static func pushURLUnsupported() -> ConfigSyncError {
    ConfigSyncError(
      ConfigSyncErrorCode.pushURLUnsupported,
      "Git pushes to a different URL than it fetches from (a push URL of origin, or a url.*.pushInsteadOf rule in "
        + "your Git config). Prowl syncs only when the two are the same repository URL.")
  }

  @discardableResult
  func require(_ output: ConfigSyncProcessOutput, _ message: String) throws -> ConfigSyncProcessOutput {
    guard output.succeeded else { throw ConfigSyncError(ConfigSyncErrorCode.gitFailed, "\(message): \(output.detail)") }
    return output
  }

  func unreachable(_ url: String, _ output: ConfigSyncProcessOutput) -> ConfigSyncError {
    ConfigSyncError(
      ConfigSyncErrorCode.remoteUnreachable,
      "Cannot reach \(ConfigSyncGitRemote.redacted(url)): \(output.detail)")
  }
}
