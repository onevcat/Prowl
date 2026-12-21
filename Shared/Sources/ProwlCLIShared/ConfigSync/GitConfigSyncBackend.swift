import Foundation

/// A way to sync `config/` (docs-ai 102). Git is the first backend; each backend has its own
/// `setup` subcommand, and the other commands call the stored backend through this interface.
nonisolated public protocol ConfigSyncBackend: Sendable {
  static var id: String { get }
  func status(state: ConfigSyncState?) async throws -> SyncStatusPayload
}

/// What `config/` is on this Mac, found before any Git ceiling is set.
nonisolated struct ConfigFolderDiscovery: Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    case missing
    /// A folder that is not a repository.
    case folder
    /// A dedicated repository; `unborn` when it has no commit.
    case repository(unborn: Bool)
  }

  let kind: Kind
  /// Entries other than `.git` and `.DS_Store`.
  let userEntryCount: Int
  /// Links in the tree, relative to `config/`. Git stores a link, not its content.
  let links: [String]
  /// Folders with their own repository (or gitlinks in the index). Git stores only a commit ID
  /// for them, not their files.
  var embedded: [String] = []

  var hasCommits: Bool { kind == .repository(unborn: false) }
  /// Nothing to keep: no commit and no files.
  var isEmpty: Bool { !hasCommits && userEntryCount == 0 }

  var warnings: [SyncWarning] {
    links.map { link in
      SyncWarning(
        code: SyncWarning.linkedContent,
        message:
          "\(link) is a link. Git stores the link, not the files that it points to, so they are not in the backup.",
        path: link)
    }
      + embedded.map { folder in
        SyncWarning(
          code: SyncWarning.embeddedRepository,
          message: "\(folder) is a Git repository of its own. Git stores only its commit, not its files, so they are "
            + "not in the backup. Sync that repository by itself.",
          path: folder)
      }
  }
}

nonisolated public struct GitConfigSyncBackend: ConfigSyncBackend {
  public static let id = "git"

  public let paths: ConfigSyncPaths
  public let shell: ConfigSyncShell

  public init(paths: ConfigSyncPaths, shell: ConfigSyncShell) {
    self.paths = paths
    self.shell = shell
  }

  var config: URL { paths.config }

  // MARK: - Discovery

  func discover() async throws -> ConfigFolderDiscovery {
    let fileManager = FileManager.default
    let configPath = config.path(percentEncoded: false).trimmingSuffix("/")
    let attributes = try? fileManager.attributesOfItem(atPath: configPath)
    if attributes?[.type] as? FileAttributeType == .typeSymbolicLink {
      throw ConfigSyncError(
        ConfigSyncErrorCode.configNotDedicated,
        "\(configPath) is a link. Sync it with the repository that it points to, or replace the link with a folder.")
    }
    let exists = attributes != nil
    if exists, attributes?[.type] as? FileAttributeType != .typeDirectory {
      throw ConfigSyncError(ConfigSyncErrorCode.configNotDedicated, "\(configPath) is not a folder.")
    }

    // A `.git` that is not a folder (for example the `gitdir:` file of a moved worktree) is
    // refused before Git runs: Git can fail on it, and a failure must not read as "no repository".
    let dotGit = config.appending(path: ".git").path(percentEncoded: false)
    let dotGitAttributes = exists ? try? fileManager.attributesOfItem(atPath: dotGit) : nil
    if let dotGitAttributes, dotGitAttributes[.type] as? FileAttributeType != .typeDirectory {
      throw ConfigSyncError(
        ConfigSyncErrorCode.configNotDedicated,
        "\(configPath)/.git is not a folder. Prowl syncs only a repository that has its own .git folder.")
    }

    // Without a ceiling, Git finds an enclosing repository: a `config/` inside one (for example a
    // dotfiles repository) stays with that repository.
    let probeDirectory = exists ? config : nearestExistingFolder(config)
    let toplevel = try await shell.gitDiscover(["rev-parse", "--show-toplevel"], directory: probeDirectory)
    var isRepository = false
    if toplevel.succeeded {
      let found = URL(filePath: toplevel.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
      guard exists, found.resolvingSymlinksInPath().path == config.resolvingSymlinksInPath().path else {
        throw ConfigSyncError(
          ConfigSyncErrorCode.configInOtherRepository,
          "\(configPath) is inside the repository \(found.path(percentEncoded: false)). Sync it with that "
            + "repository, or move it out.")
      }
      guard dotGitAttributes != nil else {
        throw ConfigSyncError(
          ConfigSyncErrorCode.configNotDedicated,
          "\(configPath)/.git is not a folder. Prowl syncs only a repository that has its own .git folder.")
      }
      isRepository = true
    } else if dotGitAttributes != nil {
      throw ConfigSyncError(
        ConfigSyncErrorCode.configNotDedicated,
        "Git cannot read the repository in \(configPath): \(toplevel.detail)")
    }

    guard exists else { return ConfigFolderDiscovery(kind: .missing, userEntryCount: 0, links: []) }
    // A folder that cannot be read is not empty: an empty one can be replaced without a question.
    let entries: [String]
    do {
      entries = try fileManager.contentsOfDirectory(atPath: configPath)
    } catch {
      throw ConfigSyncError(ConfigSyncErrorCode.failed, "Cannot read \(configPath): \(error.localizedDescription)")
    }
    let userEntries = entries.filter { $0 != ".git" && $0 != ".DS_Store" }
    let (found, embedded) = specialEntries()
    guard isRepository else {
      return ConfigFolderDiscovery(kind: .folder, userEntryCount: userEntries.count, links: found, embedded: embedded)
    }
    // An excluded bundled skill link (`prowl skills install`) that Git really ignores is not in the
    // backup, so it is not a warning.
    let ignored = found.contains { $0.hasPrefix("profiles/") } ? await ignoredSkillLinks() : []
    let links = found.filter { !paths.isExcludedSkillLink($0, ignored: ignored) }
    let head = try await git(["rev-parse", "--verify", "--quiet", "HEAD"])
    // A cloned gitlink has an empty folder, so the index is the record of it.
    let staged = try await git(["ls-files", "--stage", "-z"])
    let gitlinks = staged.stdout.split(separator: "\0").compactMap { entry -> String? in
      guard entry.hasPrefix("160000 "), let tab = entry.firstIndex(of: "\t") else { return nil }
      return String(entry[entry.index(after: tab)...])
    }
    return ConfigFolderDiscovery(
      kind: .repository(unborn: !head.succeeded), userEntryCount: userEntries.count, links: links,
      embedded: Array(Set(embedded + gitlinks)).sorted())
  }

  private func nearestExistingFolder(_ url: URL) -> URL {
    var candidate = url.deletingLastPathComponent()
    while !FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false)), candidate.path != "/" {
      candidate = candidate.deletingLastPathComponent()
    }
    return candidate
  }

  /// Links and folders with their own `.git` in the tree, relative to `config/`.
  private func specialEntries() -> (links: [String], embedded: [String]) {
    guard let enumerator = FileManager.default.enumerator(atPath: config.path(percentEncoded: false)) else {
      return ([], [])
    }
    var links: [String] = []
    var embedded: [String] = []
    while let path = enumerator.nextObject() as? String {
      if path == ".git" || path.hasSuffix("/.git") {
        if path != ".git" { embedded.append(String(path.dropLast("/.git".count))) }
        enumerator.skipDescendants()
        continue
      }
      if enumerator.fileAttributes?[.type] as? FileAttributeType == .typeSymbolicLink { links.append(path) }
    }
    return (links.sorted(), embedded.sorted())
  }

  // MARK: - Git state

  func git(_ arguments: [String], timeout: TimeInterval = ConfigSyncShell.localTimeout, input: Data = Data())
    async throws -> ConfigSyncProcessOutput
  {
    try await shell.git(arguments, repository: config, timeout: timeout, input: input)
  }

  /// `MERGE_HEAD` of the merge in progress.
  func mergeHead() -> String? {
    let url = config.appending(path: ".git/MERGE_HEAD")
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    return text.split(whereSeparator: \.isNewline).first.map(String.init)
  }

  /// The record of the merge that a sync run stopped in, only while that same merge is in progress.
  func validPendingConflict(_ record: ConfigSyncPendingConflict?) async throws -> ConfigSyncPendingConflict? {
    guard let record, let mergeHead = mergeHead(), record.mergeHead == mergeHead else { return nil }
    let head = try await git(["rev-parse", "--verify", "--quiet", "HEAD"])
    guard head.succeeded, record.head == head.stdout.trimmingCharacters(in: .whitespacesAndNewlines) else {
      return nil
    }
    return record
  }

  /// A Git operation in progress, from the markers in `.git`.
  func gitOperation() -> String? {
    let dotGit = config.appending(path: ".git")
    let markers: [(String, String)] = [
      ("MERGE_HEAD", "merge"), ("rebase-merge", "rebase"), ("rebase-apply", "rebase"),
      ("CHERRY_PICK_HEAD", "cherry_pick"), ("REVERT_HEAD", "revert"), ("BISECT_LOG", "bisect"),
    ]
    return markers.first {
      FileManager.default.fileExists(atPath: dotGit.appending(path: $0.0).path(percentEncoded: false))
    }?.1
  }

  /// Reads the index only: `git diff` refreshes the index as a side effect, and a read must not
  /// change it (docs-ai 102, dry run and status).
  func unmergedPaths() async throws -> [String] {
    let output = try await git(["--no-optional-locks", "ls-files", "--unmerged", "-z"])
    guard output.succeeded else { throw readFailure("the conflicts", output) }
    var paths: [String] = []
    for entry in output.stdout.split(separator: "\0") {
      // `<mode> <object> <stage>\t<path>`, one line for each stage of a path.
      guard let tab = entry.firstIndex(of: "\t") else { continue }
      let path = String(entry[entry.index(after: tab)...])
      if paths.last != path { paths.append(path) }
    }
    return paths
  }

  func changedPaths() async throws -> [String] {
    let output = try await git(["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=all"])
    guard output.succeeded else { throw readFailure("the changed files", output) }
    var paths: [String] = []
    var entries = output.stdout.split(separator: "\0", omittingEmptySubsequences: true).makeIterator()
    while let entry = entries.next() {
      guard entry.count > 3 else { continue }
      paths.append(String(entry.dropFirst(3)))
      // A rename has a second path (the old name).
      if entry.first == "R" || entry.first == "C" { _ = entries.next() }
    }
    return paths
  }

  private func readFailure(_ what: String, _ output: ConfigSyncProcessOutput) -> ConfigSyncError {
    ConfigSyncError(ConfigSyncErrorCode.gitFailed, "Git cannot read \(what) of config/: \(output.detail)")
  }

  func origin() async throws -> String? {
    let output = try await git(["remote", "get-url", "origin"])
    return output.succeeded ? output.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
  }

  /// The fetch URL and the push URLs of `origin` must be the same single URL, so the fetch, the
  /// checks and the push use one repository.
  func originHasOneEndpoint(_ fetchURL: String, repository: URL? = nil) async throws -> Bool {
    let push = try await shell.git(
      ["remote", "get-url", "--push", "--all", "origin"], repository: repository ?? config)
    let urls = push.stdout.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    return urls == [fetchURL]
  }

  func currentBranch() async throws -> String? {
    let output = try await git(["symbolic-ref", "--quiet", "HEAD"])
    guard output.succeeded else { return nil }
    let ref = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : nil
  }

  static func cacheRef(_ branch: String) -> String { "refs/prowl-sync/remote/\(branch)" }

  /// `ls-remote` for exactly `refs/heads/<branch>`: the tip, `nil` for a verified absent branch.
  func remoteTip(url: String, branch: String) async throws -> String?? {
    let output = try await shell.gitOutside(["ls-remote", "--heads", url, "refs/heads/\(branch)"])
    guard output.succeeded else { return .none }
    return .some(ConfigSyncGitRemote.tip(of: branch, lsRemoteOutput: output.stdout))
  }

  /// Fetches the remote branch into the cache ref only: no tags, no `FETCH_HEAD`, and no
  /// `refs/remotes/*` (the empty `--refmap=` turns off `remote.origin.fetch`).
  func fetchIntoCache(url: String, branch: String) async throws -> ConfigSyncProcessOutput {
    try await git(
      [
        "fetch", "--no-tags", "--no-write-fetch-head", "--no-auto-maintenance", "--refmap=", url,
        "+refs/heads/\(branch):\(Self.cacheRef(branch))",
      ], timeout: shell.networkTimeout)
  }

  func dropCache(branch: String) async throws {
    _ = try await git(["update-ref", "-d", Self.cacheRef(branch)])
  }

  func hasMergeBase(_ first: String, _ second: String) async throws -> Bool {
    try await git(["merge-base", first, second]).succeeded
  }

  /// `private`, `internal` or `public` for a github.com URL when `gh` can tell; else `unknown`.
  func visibility(of url: String) async throws -> SyncRemoteVisibility {
    guard let repository = ConfigSyncGitRemote.githubRepository(url), shell.ghPath != nil else { return .unknown }
    let output = try await shell.gh(["repo", "view", repository, "--json", "visibility", "--jq", ".visibility"])
    guard output.succeeded else { return .unknown }
    return SyncRemoteVisibility(rawValue: output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
      ?? .unknown
  }

  // MARK: - Status

  public func status(state: ConfigSyncState?) async throws -> SyncStatusPayload {
    let discovery = try await discover()
    let configPath = config.path(percentEncoded: false)
    guard case .repository(let unborn) = discovery.kind else {
      return SyncStatusPayload(
        state: .notSetUp, configPath: configPath, backend: nil, branch: nil, origin: nil, gitOperation: nil,
        unmergedPaths: [], changedPaths: [], fileCount: discovery.userEntryCount, pending: nil, remote: nil,
        pendingConflict: nil, lastRun: state?.lastRun, warnings: discovery.warnings)
    }

    // The local part needs no network, so it is there also offline.
    let operation = gitOperation()
    let unmerged = try await unmergedPaths()
    let changed = try await changedPaths()
    let branch = try await currentBranch()
    let origin = try await origin()
    var warnings = discovery.warnings
    let connected = state?.backend == Self.id ? state?.git : nil
    if let connected, branch != connected.branch {
      warnings.append(
        SyncWarning(
          code: SyncWarning.unexpectedBranch,
          message: "config/ is on \(branch ?? "a detached HEAD"), not on \(connected.branch). Sync commands stop "
            + "until you check out \(connected.branch)."))
    }
    let pendingConflict = operation == "merge" ? try await validPendingConflict(state?.pendingConflict) : nil

    guard let connected else {
      return SyncStatusPayload(
        state: .notConnected, configPath: configPath, backend: nil, branch: branch,
        origin: origin.map(ConfigSyncGitRemote.redacted), gitOperation: operation, unmergedPaths: unmerged,
        changedPaths: changed, fileCount: discovery.userEntryCount, pending: nil, remote: nil, pendingConflict: nil,
        lastRun: state?.lastRun, warnings: warnings)
    }

    if operation == nil, unmerged.isEmpty {
      warnings += paths.profileFileWarnings(apply: false, ignoredSkillLinks: await ignoredSkillLinks())
    }
    let remote: SyncRemoteStatus
    var pending: SyncPendingWork?
    if let origin {
      if try await !originHasOneEndpoint(origin) {
        warnings.append(
          SyncWarning(
            code: SyncWarning.pushURLUnsupported,
            message: "origin has a push URL that is not its fetch URL. Sync commands stop until they are the same."))
      }
      // A remote failure (also a time-out) must not hide the local part, which can hold conflicts.
      do {
        remote = try await remoteStatus(url: origin, connected: connected, unborn: unborn, pending: &pending)
      } catch let error as ConfigSyncError {
        remote = SyncRemoteStatus(state: .unreachable, errorCode: error.code)
      }
    } else {
      remote = SyncRemoteStatus(state: .noOrigin)
    }
    return SyncStatusPayload(
      state: .connected, configPath: configPath, backend: Self.id, branch: branch,
      origin: origin.map(ConfigSyncGitRemote.redacted), gitOperation: operation, unmergedPaths: unmerged,
      changedPaths: changed, fileCount: discovery.userEntryCount, pending: pending, remote: remote,
      pendingConflict: pendingConflict, lastRun: state?.lastRun, warnings: warnings)
  }

  private func remoteStatus(
    url: String, connected: ConfigSyncGitState, unborn: Bool, pending: inout SyncPendingWork?
  ) async throws -> SyncRemoteStatus {
    guard let tip = try await remoteTip(url: url, branch: connected.branch) else {
      return SyncRemoteStatus(state: .unreachable, errorCode: ConfigSyncErrorCode.remoteUnreachable)
    }
    let visibility: SyncRemoteVisibility
    do {
      visibility = try await self.visibility(of: url)
    } catch is ConfigSyncError {
      visibility = .unknown
    }
    guard tip != nil else {
      try await dropCache(branch: connected.branch)
      if !connected.remoteBranchSeen, !unborn { pending = .firstPush }
      return SyncRemoteStatus(
        state: .reachable, branchExists: false, ahead: unborn ? 0 : nil, behind: 0, visibility: visibility)
    }
    let fetch = try await fetchIntoCache(url: url, branch: connected.branch)
    guard fetch.succeeded else {
      return SyncRemoteStatus(state: .unreachable, errorCode: ConfigSyncErrorCode.remoteUnreachable)
    }
    let cache = Self.cacheRef(connected.branch)
    if unborn {
      let behind = try await git(["rev-list", "--count", cache])
      return SyncRemoteStatus(
        state: .reachable, branchExists: true, ahead: 0,
        behind: Int(behind.stdout.trimmingCharacters(in: .whitespacesAndNewlines)),
        visibility: visibility)
    }
    if connected.firstMerge, try await !hasMergeBase("HEAD", cache) { pending = .firstMerge }
    let counts = try await git(["rev-list", "--left-right", "--count", "HEAD...\(cache)"])
    let numbers = counts.stdout.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
    return SyncRemoteStatus(
      state: .reachable, branchExists: true, ahead: numbers.first, behind: numbers.dropFirst().first,
      visibility: visibility)
  }
}
