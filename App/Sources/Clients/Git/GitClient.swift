import Foundation
import ProwlCLIShared

struct GitClient {
  private struct WorktreeSortEntry {
    let worktree: Worktree
    let createdAt: Date
    let index: Int
  }

  private let executor: GitCommandExecutor
  private var localRefsOnly = false

  /// The client for repositories on this Mac. Code outside the dependency layer
  /// uses this instance instead of building its own.
  nonisolated static let local = GitClient(executor: .local)

  nonisolated init(executor: GitCommandExecutor) {
    self.executor = executor
  }

  /// A local executor with an injected shell (and `git`), for tests.
  nonisolated init(
    shell: ShellClient,
    resolveGit: @escaping @Sendable (Bool) async throws -> GitExecutable = GitCommandExecutor.local.resolveGit
  ) {
    self.init(
      executor: GitCommandExecutor(
        shell: shell, resolveGit: resolveGit, wtScriptURL: GitCommandExecutor.local.wtScriptURL))
  }

  nonisolated private var shell: ShellClient { executor.shell }

  nonisolated private func resolveGit(_ revalidate: Bool) async throws -> GitExecutable {
    try await executor.resolveGit(revalidate)
  }

  nonisolated func repoRoot(for path: URL) async throws -> URL {
    let normalizedPath = Self.directoryURL(for: path)
    let git = try await resolveGit(true)
    do {
      _ = try await git.run(["rev-parse", "--git-dir"], in: normalizedPath, shell: shell)
    } catch {
      if isConfirmedNonRepository(error, at: normalizedPath) { throw GitClientError.notRepository }
      throw wrapShellError(
        error, operation: .repoRoot,
        command: "\(git.url.path(percentEncoded: false)) rev-parse --git-dir",
        directory: normalizedPath.path(percentEncoded: false))
    }
    let wtURL = try wtScriptURL()
    let output = try await runBundledWtProcess(
      operation: .repoRoot,
      executableURL: wtURL,
      arguments: ["root"],
      currentDirectoryURL: normalizedPath
    )
    let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      let command = "\(wtURL.lastPathComponent) root"
      throw GitClientError.commandFailed(command: command, message: "Empty output")
    }
    return URL(fileURLWithPath: trimmed).standardizedFileURL
  }

  nonisolated func worktrees(for repoRoot: URL) async throws -> [Worktree] {
    let repositoryRootURL = repoRoot.standardizedFileURL
    let output = try await runWtList(repoRoot: repoRoot)
    let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      return []
    }
    let data = Data(trimmed.utf8)
    let entries = try JSONDecoder().decode([GitWtWorktreeEntry].self, from: data)
      .filter { !$0.isBare }
    var seenWorktreeIDs = Set<Worktree.ID>()
    let worktreeEntries: [WorktreeSortEntry] = entries.enumerated().compactMap { index, entry -> WorktreeSortEntry? in
      let worktreeURL = URL(fileURLWithPath: entry.path).standardizedFileURL
      let name = entry.branch.isEmpty ? worktreeURL.lastPathComponent : entry.branch
      let detail = Self.relativePath(from: repositoryRootURL, to: worktreeURL)
      let location = RepositoryLocation.local(worktreeURL)
      guard seenWorktreeIDs.insert(location.id).inserted else {
        return nil
      }
      let resourceValues = try? worktreeURL.resourceValues(forKeys: [
        .creationDateKey, .contentModificationDateKey,
      ])
      let createdAt = resourceValues?.creationDate ?? resourceValues?.contentModificationDate
      let sortDate = createdAt ?? .distantPast
      return WorktreeSortEntry(
        worktree: Worktree(
          name: name,
          detail: detail,
          location: location,
          repositoryLocation: .local(repositoryRootURL),
          createdAt: createdAt
        ),
        createdAt: sortDate,
        index: index
      )
    }
    return
      worktreeEntries
      .sorted { lhs, rhs in
        if lhs.createdAt != rhs.createdAt {
          return lhs.createdAt > rhs.createdAt
        }
        return lhs.index < rhs.index
      }
      .map(\.worktree)
  }

  nonisolated func pruneWorktrees(for repoRoot: URL) async throws {
    let path = repoRoot.path(percentEncoded: false)
    _ = try await runGit(
      operation: .worktreePrune,
      arguments: ["-C", path, "worktree", "prune"]
    )
  }

  nonisolated func localBranchNames(for repoRoot: URL) async throws -> Set<String> {
    Set(try await localBranchRefs(for: repoRoot, operation: .branchNames).map { $0.lowercased() })
  }

  // A short ref can include "heads/" when a tag has the same name. Strip exactly the local namespace.
  nonisolated private func localBranchRefs(for repoRoot: URL, operation: GitOperation) async throws -> [String] {
    let output = try await runGit(
      operation: operation,
      arguments: ["-C", repoRoot.path(percentEncoded: false), "for-each-ref", "--format=%(refname)", "refs/heads"]
    )
    return parseRefLines(output, prefix: "refs/heads/")
  }

  nonisolated func isValidBranchName(_ branchName: String, for repoRoot: URL) async -> Bool {
    let path = repoRoot.path(percentEncoded: false)
    do {
      _ = try await runGit(
        operation: .branchNameValidation,
        arguments: ["-C", path, "check-ref-format", "--branch", branchName]
      )
      return true
    } catch {
      return false
    }
  }

  /// The commit that `ref` names, or nil when it names none. A ref that starts with `-`
  /// names none and runs no git: no branch or tag name starts with `-`, and git would read
  /// it as an option. `rev-parse` before Git 2.30 (a remote host can have one) does not know
  /// `--end-of-options`, so the check of the ref is here.
  nonisolated func commitID(of ref: String, for repoRoot: URL) async throws -> String? {
    guard !ref.hasPrefix("-") else { return nil }
    let arguments = [
      "-C", repoRoot.path(percentEncoded: false),
      "rev-parse", "--verify", "--quiet", "\(ref)^{commit}",
    ]
    let git = try await resolveGit(false)
    do {
      let commit = try await git.run(arguments, shell: shell).stdout
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return commit.isEmpty ? nil : commit
    } catch let error as RemoteRepositoryHostError {
      // A remote host that cannot be reached is not a git failure (docs-ai 084 B3b).
      throw error
    } catch let error as ShellClientError where error.exitCode == 1 {
      // With `--quiet`, exit code 1 is the answer that the ref names no commit.
      return nil
    } catch {
      let command = ([git.url.path(percentEncoded: false)] + arguments).joined(separator: " ")
      throw wrapShellError(
        error, operation: .commitLookup, command: command, directory: gitWorkingDirectory(arguments))
    }
  }

  nonisolated struct TaskStatus: Sendable {
    let head: String?
    let changedFiles: Int
    let branch: String?
  }

  /// Combining an earlier rev-parse with a later clean status could credit a different commit.
  /// Porcelain v2 quotes newlines and reports each rename on one line.
  nonisolated func taskStatus(at url: URL) async throws -> TaskStatus {
    let status = try await runGit(
      operation: .diffNameStatus,
      arguments: [
        "-C", url.path(percentEncoded: false), "--no-optional-locks", "status",
        "--porcelain=v2", "--branch", "--no-ahead-behind", "--renames", "--untracked-files=all",
        "--ignore-submodules=none",
      ])
    let lines = status.split(separator: "\n")
    let changes = lines.count { !$0.hasPrefix("# ") }
    let prefix = "# branch.oid "
    let heads = lines.filter { $0.hasPrefix(prefix) }
    guard heads.count == 1, let head = heads.first?.dropFirst(prefix.count),
      head.count == 40 || head.count == 64, head.allSatisfy(\.isHexDigit)
    else { return .init(head: nil, changedFiles: changes, branch: nil) }
    let branchPrefix = "# branch.head "
    let branches = lines.filter { $0.hasPrefix(branchPrefix) }
    guard branches.count == 1, let branch = branches.first?.dropFirst(branchPrefix.count),
      !branch.isEmpty, branch != "(detached)"
    else { return .init(head: String(head), changedFiles: changes, branch: nil) }
    return .init(head: String(head), changedFiles: changes, branch: String(branch))
  }

  /// The commits that `end` has and `start` does not have, and the difference between the two.
  nonisolated func commitRange(from start: String, to end: String, at url: URL) async throws -> TaskCommitRange {
    let folder = ["-C", url.path(percentEncoded: false), "--no-optional-locks"]
    // It has a line when `start` is not in the history of `end`. Git fails when a commit does not exist.
    async let outside = runGit(
      operation: .commitRange, arguments: folder + ["rev-list", "--max-count=1", start, "^\(end)", "--"])
    async let log = runGit(
      operation: .commitRange,
      arguments: folder + [
        "log", "--reverse", "--no-color", "--no-show-signature", "--format=%H%x1f%P%x1f%s", "\(start)..\(end)", "--",
      ])
    async let stat = runGit(
      operation: .commitRange,
      arguments: [
        "-C", url.path(percentEncoded: false), "--no-optional-locks", "-c", "core.quotePath=false", "diff", "--numstat",
        "--no-color", "--no-ext-diff", "--no-textconv", "--find-renames", "--ignore-submodules=none", start, end, "--",
      ])
    guard try await outside.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return .init(start: start, end: end, problem: .notAncestor)
    }
    return .init(start: start, end: end, content: try await Self.rangeContent(log: log, stat: stat))
  }

  /// Git quotes a path with a control character. A subject can have one, and it goes to the pane of an agent.
  nonisolated static func rangeContent(log: String, stat: String) -> TaskCommitContent {
    // Swift reads a CR and the LF after it as one character.
    let isLineEnd: (Character) -> Bool = { $0 == "\n" || $0 == "\r\n" }
    var merges = 0
    let commits = log.split(whereSeparator: isLineEnd).compactMap { line -> TaskCommitRange.Commit? in
      let parts = line.split(separator: "\u{1f}", maxSplits: 2, omittingEmptySubsequences: false)
      guard parts.count == 3 else { return nil }
      if parts[1].contains(" ") { merges += 1 }
      let subject = String(parts[2].unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
      return .init(id: String(parts[0]), subject: String(subject.prefix(200)))
    }
    let files = stat.split(whereSeparator: isLineEnd).compactMap { line -> TaskCommitRange.File? in
      let parts = line.split(separator: "\t", maxSplits: 2)
      guard parts.count == 3 else { return nil }
      return .init(path: String(parts[2]), added: Int(parts[0]), removed: Int(parts[1]))
    }
    return .init(commits: commits, mergeCount: merges, files: files)
  }

  /// A best-effort list of remotes is insufficient to establish uniqueness.
  nonisolated func reportRemotes(at url: URL) async throws -> [GithubRemoteInfo] {
    let output = try await runGit(
      operation: .remoteInfo, arguments: ["-C", url.path(percentEncoded: false), "remote", "-v"])
    var candidates: [(name: String, info: GithubRemoteInfo)] = []
    for line in output.split(whereSeparator: \.isNewline) {
      let parts = line.split(whereSeparator: \.isWhitespace)
      guard parts.count == 3, let info = Self.parseGithubRemoteInfo(String(parts[1])) else { return [] }
      candidates.append((String(parts[0]), info))
    }
    return Self.prioritizedGithubRemoteInfos(candidates)
  }

  nonisolated func isBareRepository(for repoRoot: URL) async throws -> Bool {
    let path = repoRoot.path(percentEncoded: false)
    let output = try await runGit(
      operation: .repoIsBare,
      arguments: ["-C", path, "rev-parse", "--is-bare-repository"]
    )
    return output.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
  }

  nonisolated func branchRefs(for repoRoot: URL) async throws -> [String] {
    try await branchRefOptions(for: repoRoot).map(\.ref)
  }

  nonisolated func branchRefOptions(for repoRoot: URL) async throws -> [GitBranchRefOption] {
    let path = repoRoot.path(percentEncoded: false)
    let localRefs = try await localBranchRefs(for: repoRoot, operation: .branchRefs)
      .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    let remoteOutput = try await runGit(
      operation: .branchRefs,
      arguments: [
        "-C",
        path,
        "for-each-ref",
        "--format=%(refname)",
        "refs/remotes",
      ]
    )
    let remoteRefs = parseRefLines(remoteOutput, prefix: "refs/remotes/")
      // Drop `<remote>/HEAD` symbolic pointers: they resolve to a branch that is
      // already listed, and selecting one would derive an invalid `HEAD` branch
      // name in the remote-tracking checkout path.
      .filter { !$0.hasSuffix("/HEAD") }
      .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    return deduplicatedOptions(
      localRefs.map { GitBranchRefOption(ref: $0, kind: .local) }
        + remoteRefs.map { GitBranchRefOption(ref: $0, kind: .remoteTracking) }
    )
  }

  nonisolated func remoteBranchRefs(for remoteURL: String) async throws -> GitRemoteBranchRefs {
    let output = try await runGit(
      operation: .remoteBranchRefs,
      arguments: ["ls-remote", "--symref", "--end-of-options", remoteURL, "HEAD", "refs/heads/*"]
    )
    let parsed = parseRemoteBranchRefs(output)
    let options = parsed.refs
      .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
      .map { GitBranchRefOption(ref: "origin/\($0)", kind: .fetchedRemote) }
    let defaultBaseRef =
      parsed.defaultBranch.map { "origin/\($0)" }
      ?? options.first?.ref
    return GitRemoteBranchRefs(options: deduplicatedOptions(options), defaultBaseRef: defaultBaseRef)
  }

  nonisolated func defaultRemoteBranchRef(for repoRoot: URL) async throws -> String? {
    let path = repoRoot.path(percentEncoded: false)
    if let output = try? await runGit(
      operation: .defaultRemoteBranchRef,
      arguments: ["-C", path, "symbolic-ref", "-q", "refs/remotes/origin/HEAD"]
    ), let resolved = normalizeRemoteRef(output), await refExists(resolved, repoRoot: repoRoot) {
      return resolved
    }
    let fallback = "origin/main"
    if await refExists(fallback, repoRoot: repoRoot) {
      return fallback
    }
    return nil
  }

  nonisolated func automaticWorktreeBaseRef(for repoRoot: URL) async -> String? {
    let resolved = try? await defaultRemoteBranchRef(for: repoRoot)
    if let resolved {
      return Self.preferredBaseRef(remote: resolved, localHead: nil)
    }
    let localHead = try? await localHeadBranchRef(for: repoRoot)
    let resolvedLocalHead = await resolveLocalHead(localHead, repoRoot: repoRoot)
    return Self.preferredBaseRef(remote: nil, localHead: resolvedLocalHead)
  }

  nonisolated func ignoredFileCount(for repoRoot: URL) async throws -> Int {
    let path = repoRoot.path(percentEncoded: false)
    let output = try await runGit(
      operation: .ignoredFileCount,
      arguments: ["-C", path, "ls-files", "--others", "-i", "--exclude-standard"]
    )
    return parseFileListCount(output)
  }

  nonisolated func untrackedFileCount(for repoRoot: URL) async throws -> Int {
    let path = repoRoot.path(percentEncoded: false)
    let output = try await runGit(
      operation: .untrackedFileCount,
      arguments: ["-C", path, "ls-files", "--others", "--exclude-standard"]
    )
    return parseFileListCount(output)
  }

  nonisolated func createWorktree(
    named name: String,
    in repoRoot: URL,
    baseDirectory: URL,
    copyFiles: (ignored: Bool, untracked: Bool),
    baseRef: String
  ) async throws -> Worktree {
    var createdWorktree: Worktree?
    for try await event in createWorktreeStream(
      GitWorktreeCreateRequest(
        name: name,
        repoRoot: repoRoot,
        baseDirectory: baseDirectory,
        copyFiles: GitWorktreeCreateRequest.CopyFiles(ignored: copyFiles.ignored, untracked: copyFiles.untracked),
        baseRef: baseRef
      )
    ) {
      if case .finished(let worktree) = event {
        createdWorktree = worktree
      }
    }
    guard let createdWorktree else {
      let wtURL = try wtScriptURL()
      let command =
        ([wtURL.lastPathComponent]
        + Self.createWorktreeArguments(
          baseDirectory: baseDirectory,
          name: name,
          copyIgnored: copyFiles.ignored,
          copyUntracked: copyFiles.untracked,
          baseRef: baseRef
        )).joined(separator: " ")
      throw GitClientError.commandFailed(command: command, message: "Empty output")
    }
    return createdWorktree
  }

  nonisolated func createWorktreeStream(
    _ request: GitWorktreeCreateRequest
  ) -> AsyncThrowingStream<GitWorktreeCreateEvent, Error> {
    AsyncThrowingStream { continuation in
      Task {
        let repositoryRootURL = request.repoRoot.standardizedFileURL
        do {
          let wtURL = try wtScriptURL()
          let arguments = Self.createWorktreeArguments(
            baseDirectory: request.baseDirectory,
            name: request.name,
            copyIgnored: request.copyFiles.ignored,
            copyUntracked: request.copyFiles.untracked,
            baseRef: request.baseRef,
            directoryOverride: request.directoryOverride
          )
          let envURL = URL(fileURLWithPath: "/usr/bin/env")
          let git = try await resolveGit(false)
          let localeArguments = git.environmentArguments + ["LC_MESSAGES=C"]
          let invocationArguments = localeArguments + [wtURL.path(percentEncoded: false)] + arguments
          let command = ([envURL.path(percentEncoded: false)] + invocationArguments).joined(separator: " ")
          var pathLine: String?
          do {
            for try await streamEvent in shell.runLoginStream(
              envURL,
              invocationArguments,
              request.repoRoot
            ) {
              switch streamEvent {
              case .line(let line):
                continuation.yield(.outputLine(line))
                if line.source == .stdout {
                  let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                  if !trimmed.isEmpty {
                    pathLine = trimmed
                  }
                }
              case .finished(let output):
                if pathLine == nil {
                  pathLine = lastNonEmptyLine(in: output.stdout)
                }
                guard let pathLine else {
                  throw GitClientError.commandFailed(command: command, message: "Empty output")
                }
                let worktreeURL = Self.listedWorktreeURL(forCreatedPath: pathLine)
                let detail = Self.relativePath(from: repositoryRootURL, to: worktreeURL)
                let resourceValues = try? worktreeURL.resourceValues(forKeys: [
                  .creationDateKey, .contentModificationDateKey,
                ])
                let createdAt = resourceValues?.creationDate ?? resourceValues?.contentModificationDate
                let worktree = Worktree(
                  name: request.name,
                  detail: detail,
                  location: .local(worktreeURL),
                  repositoryLocation: .local(repositoryRootURL),
                  createdAt: createdAt
                )
                continuation.yield(.finished(worktree))
                continuation.finish()
                return
              }
            }
            continuation.finish(throwing: GitClientError.commandFailed(command: command, message: "Empty output"))
          } catch {
            if let gitError = error as? GitClientError {
              continuation.finish(throwing: gitError)
            } else {
              continuation.finish(
                throwing: wrapShellError(
                  error, operation: .worktreeCreate, command: command,
                  directory: repositoryRootURL.path(percentEncoded: false))
              )
            }
          }
        } catch {
          continuation.finish(throwing: error)
        }
      }
    }
  }

  /// The URL of a new worktree as `worktrees(for:)` gives it after the next load. `wt`
  /// prints the folder as the caller placed it, also through a link, and git lists the
  /// physical folder. One spelling from the start keeps the ID of the worktree, and with it
  /// its terminal state and its setup script, through that load.
  nonisolated static func listedWorktreeURL(forCreatedPath path: String) -> URL {
    guard let resolved = realpath(path, nil) else {
      return URL(fileURLWithPath: path).standardizedFileURL
    }
    defer { free(resolved) }
    return URL(fileURLWithPath: String(cString: resolved)).standardizedFileURL
  }

  /// The `wt` arguments of a creation; the remote host runs the same ones (docs-ai 084 B3c).
  nonisolated static func createWorktreeArguments(
    baseDirectory: URL,
    name: String,
    copyIgnored: Bool,
    copyUntracked: Bool,
    baseRef: String,
    directoryOverride: URL? = nil
  ) -> [String] {
    var arguments = ["--base-dir", baseDirectory.path(percentEncoded: false), "sw"]
    if copyIgnored {
      arguments.append("--copy-ignored")
    }
    if copyUntracked {
      arguments.append("--copy-untracked")
    }
    if !baseRef.isEmpty {
      arguments.append("--from")
      arguments.append(baseRef)
    }
    if let directoryOverride {
      arguments.append("--path")
      arguments.append(directoryOverride.path(percentEncoded: false))
    }
    if copyIgnored || copyUntracked {
      arguments.append("--verbose")
    }
    arguments.append(name)
    return arguments
  }

  nonisolated func renameBranch(in worktreeURL: URL, to branchName: String) async throws {
    let path = worktreeURL.path(percentEncoded: false)
    _ = try await runGit(
      operation: .branchRename,
      arguments: ["-C", path, "branch", "-m", branchName]
    )
  }

  nonisolated func branchName(for worktreeURL: URL) async -> String? {
    let headURL = await MainActor.run {
      GitWorktreeHeadResolver.headURL(
        for: worktreeURL,
        fileManager: .default
      )
    }
    guard let headURL else {
      return nil
    }
    guard
      let line = try? String(contentsOf: headURL, encoding: .utf8)
        .split(whereSeparator: \.isNewline)
        .first
    else {
      return nil
    }
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    let refPrefix = "ref:"
    if trimmed.hasPrefix(refPrefix) {
      let ref = trimmed.dropFirst(refPrefix.count).trimmingCharacters(in: .whitespaces)
      let headsPrefix = "refs/heads/"
      if ref.hasPrefix(headsPrefix) {
        return String(ref.dropFirst(headsPrefix.count))
      }
      return String(ref)
    }
    return "HEAD"
  }

  nonisolated func lineChanges(at worktreeURL: URL) async -> GitLineChanges? {
    if await isWorktreeIndexLocked(worktreeURL) {
      return nil
    }
    let path = worktreeURL.path(percentEncoded: false)
    do {
      async let diffOutput = runGit(
        operation: .lineChanges,
        arguments: ["-C", path, "diff", "HEAD", "--shortstat"]
      )
      async let untrackedOutput = runGit(
        operation: .untrackedFilePaths,
        arguments: ["-C", path, "-c", "core.quotePath=false", "ls-files", "--others", "--exclude-standard", "-z"]
      )
      let tracked = parseShortstat(try await diffOutput)
      let untrackedPaths = parseNULFileList(try await untrackedOutput)
      let untracked = Self.countLinesInFiles(untrackedPaths, relativeTo: worktreeURL)
      return GitLineChanges(
        added: tracked.added + untracked.lines,
        removed: tracked.removed,
        skippedUntrackedFileCount: untracked.skippedFileCount
      )
    } catch {
      return nil
    }
  }

  nonisolated static func indexEntryCount(at worktreeURL: URL) -> Int? {
    let gitDir = resolveGitDirectory(for: worktreeURL)
    guard let gitDir else { return nil }
    let indexURL = gitDir.appending(path: "index")
    guard let handle = try? FileHandle(forReadingFrom: indexURL) else { return nil }
    defer { try? handle.close() }
    guard let header = try? handle.read(upToCount: 12), header.count == 12 else { return nil }
    guard header.prefix(4).elementsEqual("DIRC".utf8) else { return nil }
    let version = Self.bigEndianUInt32(from: header, offset: 4)
    guard (2...4).contains(version) else { return nil }
    return Int(Self.bigEndianUInt32(from: header, offset: 8))
  }

  nonisolated static let untrackedLineCountByteBudget = 32 * 1_024 * 1_024
  nonisolated static let untrackedLineCountCacheUpdateBatchSize = 256

  nonisolated static func countLinesInFiles(
    _ relativePaths: [String],
    relativeTo base: URL,
    cache: UntrackedLineCountCache = .shared,
    byteBudget: Int = untrackedLineCountByteBudget
  ) -> UntrackedLineCountResult {
    struct FileToCount {
      let relativePath: String
      let url: URL
      let fingerprint: UntrackedLineFileFingerprint
    }

    let resourceKeys: Set<URLResourceKey> = [
      .contentModificationDateKey,
      .fileResourceIdentifierKey,
      .fileSizeKey,
    ]
    var skippedFileCount = 0
    let files = relativePaths.compactMap { relativePath -> FileToCount? in
      let fileURL = base.appending(path: relativePath)
      guard let values = try? fileURL.resourceValues(forKeys: resourceKeys),
        let byteCount = values.fileSize,
        let modificationDate = values.contentModificationDate
      else {
        if FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) {
          skippedFileCount += 1
        }
        return nil
      }
      return FileToCount(
        relativePath: relativePath,
        url: fileURL,
        fingerprint: UntrackedLineFileFingerprint(
          byteCount: byteCount,
          modificationDate: modificationDate,
          resourceIdentifier: values.fileResourceIdentifier.map { String(describing: $0) }
        )
      )
    }
    let worktreeKey = base.standardizedFileURL.path(percentEncoded: false)
    let cacheFiles = files.map {
      UntrackedLineCacheFile(relativePath: $0.relativePath, fingerprint: $0.fingerprint)
    }
    let cachedValues = cache.cachedValues(for: cacheFiles, worktreeKey: worktreeKey)

    var total = 0
    var misses: [FileToCount] = []
    for file in files {
      switch cachedValues[file.relativePath] {
      case .text(let lines):
        total += lines
      case .binary:
        break
      case nil:
        misses.append(file)
      }
    }

    var remainingByteBudget = max(0, byteBudget)
    var cacheUpdates: [UntrackedLineCacheUpdate] = []
    cacheUpdates.reserveCapacity(untrackedLineCountCacheUpdateBatchSize)
    for file in misses.sorted(by: { lhs, rhs in
      if lhs.fingerprint.byteCount == rhs.fingerprint.byteCount {
        return lhs.relativePath < rhs.relativePath
      }
      return lhs.fingerprint.byteCount < rhs.fingerprint.byteCount
    }) {
      guard file.fingerprint.byteCount <= remainingByteBudget else {
        skippedFileCount += 1
        continue
      }
      let cacheUpdate: UntrackedLineCacheUpdate?
      switch Self.countLines(in: file.url, maximumByteCount: remainingByteBudget) {
      case .text(let lines, let bytesRead):
        total += lines
        remainingByteBudget -= bytesRead
        cacheUpdate = UntrackedLineCacheUpdate(
          relativePath: file.relativePath,
          fingerprint: file.fingerprint,
          value: .text(lines)
        )
      case .binary(let bytesRead):
        remainingByteBudget -= bytesRead
        cacheUpdate = UntrackedLineCacheUpdate(
          relativePath: file.relativePath,
          fingerprint: file.fingerprint,
          value: .binary
        )
      case .budgetExceeded:
        remainingByteBudget = 0
        skippedFileCount += 1
        cacheUpdate = nil
      case .unavailable(let bytesRead):
        remainingByteBudget -= bytesRead
        skippedFileCount += 1
        cacheUpdate = nil
      }
      if let cacheUpdate {
        cacheUpdates.append(cacheUpdate)
        if cacheUpdates.count == untrackedLineCountCacheUpdateBatchSize {
          cache.store(cacheUpdates, worktreeKey: worktreeKey)
          cacheUpdates.removeAll(keepingCapacity: true)
        }
      }
    }
    cache.store(cacheUpdates, worktreeKey: worktreeKey)
    return UntrackedLineCountResult(lines: total, skippedFileCount: skippedFileCount)
  }

  nonisolated private static func bigEndianUInt32(from data: Data, offset: Int) -> UInt32 {
    data[offset..<(offset + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
  }

  nonisolated private enum FileLineCountResult {
    case text(lines: Int, bytesRead: Int)
    case binary(bytesRead: Int)
    case budgetExceeded
    case unavailable(bytesRead: Int)
  }

  nonisolated private static func countLines(
    in fileURL: URL,
    maximumByteCount: Int
  ) -> FileLineCountResult {
    guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
      return .unavailable(bytesRead: 0)
    }
    defer { try? handle.close() }

    let binaryProbeByteCount = 8_192
    let chunkByteCount = 64 * 1_024
    var bytesRead = 0
    var probedByteCount = 0
    var lineCount = 0
    var isEmpty = true
    var lastByte: UInt8?

    while true {
      let chunk: Data
      do {
        // The extra byte distinguishes a file exactly at the budget from one
        // that grew after its metadata fingerprint was collected.
        let allowedReadCount = min(chunkByteCount, maximumByteCount - bytesRead + 1)
        guard allowedReadCount > 0 else { return .budgetExceeded }
        guard let readChunk = try handle.read(upToCount: allowedReadCount) else { break }
        chunk = readChunk
      } catch {
        return .unavailable(bytesRead: bytesRead)
      }
      guard !chunk.isEmpty else { break }
      bytesRead += chunk.count
      guard bytesRead <= maximumByteCount else { return .budgetExceeded }

      isEmpty = false
      if probedByteCount < binaryProbeByteCount {
        let remainingProbeCount = binaryProbeByteCount - probedByteCount
        let probe = chunk.prefix(remainingProbeCount)
        if probe.containsByte(0x00) { return .binary(bytesRead: bytesRead) }
        probedByteCount += probe.count
      }
      lineCount += chunk.countOccurrences(of: 0x0A)
      lastByte = chunk.last
    }

    if !isEmpty, lastByte != 0x0A {
      lineCount += 1
    }
    return .text(lines: lineCount, bytesRead: bytesRead)
  }

  nonisolated private static func resolveGitDirectory(for worktreeURL: URL) -> URL? {
    let gitURL = worktreeURL.appending(path: ".git")
    var isDirectory = ObjCBool(false)
    guard
      FileManager.default.fileExists(
        atPath: gitURL.path(percentEncoded: false),
        isDirectory: &isDirectory
      )
    else {
      return nil
    }
    if isDirectory.boolValue {
      return gitURL
    }
    guard
      let contents = try? String(contentsOf: gitURL, encoding: .utf8),
      let line = contents.split(whereSeparator: \.isNewline).first
    else {
      return nil
    }
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("gitdir:") else { return nil }
    let pathPart = trimmed.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !pathPart.isEmpty else { return nil }
    return URL(fileURLWithPath: String(pathPart), relativeTo: worktreeURL).standardizedFileURL
  }

  nonisolated private func isWorktreeIndexLocked(_ worktreeURL: URL) async -> Bool {
    let headURL = await MainActor.run {
      GitWorktreeHeadResolver.headURL(
        for: worktreeURL,
        fileManager: .default
      )
    }
    guard let headURL else {
      return false
    }
    let gitDirectory = headURL.deletingLastPathComponent()
    let lockURL = gitDirectory.appending(path: "index.lock")
    return FileManager.default.fileExists(atPath: lockURL.path(percentEncoded: false))
  }

  nonisolated func diffNameStatus(at worktreeURL: URL) async -> String {
    let path = worktreeURL.path(percentEncoded: false)
    do {
      return try await runGit(
        operation: .diffNameStatus,
        arguments: ["-C", path, "-c", "core.quotePath=false", "diff", "HEAD", "--name-status"]
      )
    } catch {
      return ""
    }
  }

  /// Resolves the base an outgoing comparison should diff against. The ladder
  /// advances only when a source is absent; a source that is present but fails
  /// to resolve throws its own `OutgoingBaseResolutionError` instead of
  /// cascading, so explicit intent (a pull request, a configured base) is
  /// never silently replaced by a guess.
  nonisolated func outgoingBaseResolution(
    pullRequest: GitPullRequestBase?,
    configuredBaseRef: String?,
    in worktreeURL: URL
  ) async throws -> OutgoingBaseResolution {
    if let pullRequest {
      return try await pullRequestBaseResolution(pullRequest, in: worktreeURL)
    }
    let configured = configuredBaseRef?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !configured.isEmpty {
      guard let qualified = await qualifiedBaseRef(named: configured, repoRoot: worktreeURL) else {
        throw OutgoingBaseResolutionError.unresolvedRepositorySettingBase(configured)
      }
      return OutgoingBaseResolution(
        ref: qualified.ref,
        displayName: qualified.displayName,
        source: .repositorySetting
      )
    }
    if let automatic = await automaticWorktreeBaseRef(for: worktreeURL),
      let qualified = await qualifiedBaseRef(named: automatic, repoRoot: worktreeURL)
    {
      return OutgoingBaseResolution(
        ref: qualified.ref,
        displayName: qualified.displayName,
        source: .automatic
      )
    }
    throw OutgoingBaseResolutionError.noResolvableBase
  }

  nonisolated private func pullRequestBaseResolution(
    _ pullRequest: GitPullRequestBase,
    in worktreeURL: URL
  ) async throws -> OutgoingBaseResolution {
    let branch = pullRequest.baseRefName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !branch.isEmpty else {
      throw OutgoingBaseResolutionError.incompletePullRequest
    }
    guard let pullRequestRepository = Self.pullRequestRepositoryWebInfo(pullRequest.url) else {
      throw OutgoingBaseResolutionError.invalidPullRequestURL(pullRequest.url)
    }
    let matchingRemotes = await remoteWebCandidates(for: worktreeURL)
      .filter { Self.matches($0.info, pullRequestRepository) }
      .map(\.name)
    guard !matchingRemotes.isEmpty else {
      throw OutgoingBaseResolutionError.noMatchingRemote(
        host: pullRequestRepository.host,
        repositoryPath: pullRequestRepository.repositoryPath
      )
    }
    guard matchingRemotes.count == 1, let remote = matchingRemotes.first else {
      throw OutgoingBaseResolutionError.multipleMatchingRemotes(matchingRemotes.sorted())
    }
    let qualifiedRef = "refs/remotes/\(remote)/\(branch)"
    guard await refExists(qualifiedRef, repoRoot: worktreeURL) else {
      throw OutgoingBaseResolutionError.unresolvedPullRequestBase(remote: remote, branch: branch)
    }
    return OutgoingBaseResolution(
      ref: qualifiedRef,
      displayName: "\(remote)/\(branch)",
      source: .pullRequest
    )
  }

  /// Qualifies a user- or heuristic-provided base name (`origin/main`, `main`)
  /// into a full ref, preferring the remote-tracking namespace. Names that are
  /// already fully qualified are verified as-is.
  nonisolated private func qualifiedBaseRef(
    named name: String,
    repoRoot: URL
  ) async -> (ref: String, displayName: String)? {
    if name.hasPrefix("refs/") {
      guard await refExists(name, repoRoot: repoRoot) else { return nil }
      let displayName =
        name
        .replacing(/^refs\/(remotes|heads)\//, with: "", maxReplacements: 1)
      return (name, displayName)
    }
    let remoteRef = "refs/remotes/\(name)"
    if await refExists(remoteRef, repoRoot: repoRoot) {
      return (remoteRef, name)
    }
    let headRef = "refs/heads/\(name)"
    if await refExists(headRef, repoRoot: repoRoot) {
      return (headRef, name)
    }
    return nil
  }

  /// Captures the immutable Git revisions used by a three-dot pull request
  /// comparison. The merge base is the left side; the current HEAD is the
  /// right side. Capturing both keeps the file list and all file documents
  /// internally consistent even if refs move while the window is loading.
  nonisolated func outgoingChangesComparison(
    base: OutgoingBaseResolution,
    at worktreeURL: URL
  ) async throws -> GitOutgoingChangesComparison {
    let path = worktreeURL.path(percentEncoded: false)
    let head = try await runGit(
      operation: .outgoingChangesComparison,
      arguments: ["-C", path, "rev-parse", "--verify", "HEAD"]
    ).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !head.isEmpty else {
      throw GitClientError.commandFailed(command: "git rev-parse --verify HEAD", message: "Empty output")
    }
    let mergeBase = try await runGit(
      operation: .outgoingChangesComparison,
      arguments: ["-C", path, "merge-base", base.ref, head]
    ).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !mergeBase.isEmpty else {
      throw GitClientError.commandFailed(command: "git merge-base \(base.ref) \(head)", message: "Empty output")
    }
    return GitOutgoingChangesComparison(base: base, mergeBase: mergeBase, head: head)
  }

  /// Lists committed files in a captured pull-request comparison. Unlike
  /// `diffNameStatus(at:)`, errors deliberately propagate so callers never
  /// mistake a missing base for an empty outgoing diff.
  nonisolated func outgoingDiffNameStatus(
    for comparison: GitOutgoingChangesComparison,
    at worktreeURL: URL
  ) async throws -> String {
    let path = worktreeURL.path(percentEncoded: false)
    return try await runGit(
      operation: .outgoingDiffNameStatus,
      arguments: [
        "-C",
        path,
        "-c",
        "core.quotePath=false",
        "diff",
        "--name-status",
        comparison.mergeBase,
        comparison.head,
      ]
    )
  }

  nonisolated func untrackedFilePaths(at worktreeURL: URL) async -> [String] {
    let path = worktreeURL.path(percentEncoded: false)
    do {
      let output = try await runGit(
        operation: .untrackedFilePaths,
        arguments: ["-C", path, "-c", "core.quotePath=false", "ls-files", "--others", "--exclude-standard"]
      )
      return
        output
        .split(whereSeparator: \.isNewline)
        .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    } catch {
      return []
    }
  }

  nonisolated func showFileAtHEAD(_ relativePath: String, in worktreeURL: URL) async -> String? {
    await showFile(relativePath, at: "HEAD", in: worktreeURL)
  }

  nonisolated func showFile(_ relativePath: String, at revision: String, in worktreeURL: URL) async -> String? {
    let path = worktreeURL.path(percentEncoded: false)
    do {
      return try await runGit(
        operation: .showFile,
        arguments: ["-C", path, "show", "\(revision):\(relativePath)"]
      )
    } catch {
      return nil
    }
  }

  nonisolated func repositoryWebURL(for repositoryRoot: URL) async -> URL? {
    await remoteWebInfo(for: repositoryRoot)?.repositoryURL
  }

  nonisolated func githubRemoteInfos(for repositoryRoot: URL) async -> [GithubRemoteInfo] {
    let candidates = await remoteWebCandidates(for: repositoryRoot).compactMap {
      candidate -> (
        name: String,
        info: GithubRemoteInfo
      )? in
      guard let info = Self.parseGithubRemoteInfo(candidate.info) else {
        return nil
      }
      return (name: candidate.name, info: info)
    }
    return Self.prioritizedGithubRemoteInfos(candidates)
  }

  nonisolated func remoteInfo(for repositoryRoot: URL) async -> GithubRemoteInfo? {
    guard let remoteWebInfo = await remoteWebInfo(for: repositoryRoot) else {
      return nil
    }
    return Self.parseGithubRemoteInfo(remoteWebInfo)
  }

  nonisolated private func remoteWebInfo(for repositoryRoot: URL) async -> GitRemoteWebInfo? {
    let candidates = await remoteWebCandidates(for: repositoryRoot)
    return Self.originFirstRemoteWebCandidates(candidates).first?.info
  }

  nonisolated private func remoteWebCandidates(
    for repositoryRoot: URL
  ) async -> [(name: String, info: GitRemoteWebInfo)] {
    let path = repositoryRoot.path(percentEncoded: false)
    guard
      let remotesOutput = try? await runGit(
        operation: .remoteInfo,
        arguments: ["-C", path, "remote"]
      )
    else {
      return []
    }
    let remotes =
      remotesOutput
      .split(whereSeparator: \.isNewline)
      .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    var candidates: [(name: String, info: GitRemoteWebInfo)] = []
    for remote in remotes {
      guard
        let remoteURL = try? await runGit(
          operation: .remoteInfo,
          arguments: ["-C", path, "remote", "get-url", remote]
        )
      else {
        continue
      }
      if let info = Self.parseRepositoryWebInfo(remoteURL) {
        candidates.append((name: remote, info: info))
      }
    }
    return candidates
  }

  nonisolated private static func originFirstRemoteWebCandidates(
    _ candidates: [(name: String, info: GitRemoteWebInfo)]
  ) -> [(name: String, info: GitRemoteWebInfo)] {
    guard candidates.contains(where: { $0.name == "origin" }) else {
      return candidates
    }
    return candidates.filter { $0.name == "origin" } + candidates.filter { $0.name != "origin" }
  }

  nonisolated private static func pullRequestRepositoryWebInfo(_ pullRequestURL: String) -> GitRemoteWebInfo? {
    guard let pullRequestInfo = parseRepositoryWebInfo(pullRequestURL) else {
      return nil
    }
    if let mergeRequest = pullRequestInfo.repositoryPath.firstRange(of: "/-/merge_requests/") {
      return GitRemoteWebInfo(
        host: pullRequestInfo.host,
        repositoryPath: String(pullRequestInfo.repositoryPath[..<mergeRequest.lowerBound]),
        port: pullRequestInfo.port
      )
    }
    let components = pullRequestInfo.repositoryPath.split(separator: "/", omittingEmptySubsequences: true)
    guard components.count >= 4,
      components[2].caseInsensitiveCompare("pull") == .orderedSame
    else {
      return nil
    }
    return GitRemoteWebInfo(
      host: pullRequestInfo.host,
      repositoryPath: "\(components[0])/\(components[1])",
      port: pullRequestInfo.port
    )
  }

  nonisolated private static func matches(_ lhs: GitRemoteWebInfo, _ rhs: GitRemoteWebInfo) -> Bool {
    // Pull request URLs use the web transport while remotes commonly use SSH;
    // their ports do not identify different repositories.
    // A GitLab instance can also have another host name for SSH.
    func webHost(_ info: GitRemoteWebInfo) -> String { GitlabHosts.canonicalHost(info.host) ?? info.host }
    return webHost(lhs).caseInsensitiveCompare(webHost(rhs)) == .orderedSame
      && lhs.repositoryPath.caseInsensitiveCompare(rhs.repositoryPath) == .orderedSame
  }

  nonisolated static func prioritizedGithubRemoteInfos(
    _ candidates: [(name: String, info: GithubRemoteInfo)]
  ) -> [GithubRemoteInfo] {
    var seen = Set<String>()
    return
      candidates
      .enumerated()
      .sorted { lhs, rhs in
        let lhsPriority = githubPullRequestRemotePriority(lhs.element.name)
        let rhsPriority = githubPullRequestRemotePriority(rhs.element.name)
        if lhsPriority != rhsPriority {
          return lhsPriority < rhsPriority
        }
        let nameComparison = lhs.element.name.localizedStandardCompare(rhs.element.name)
        if nameComparison != .orderedSame {
          return nameComparison == .orderedAscending
        }
        return lhs.offset < rhs.offset
      }
      .compactMap { entry in
        let info = entry.element.info
        let key = [
          info.host.lowercased(),
          info.owner.lowercased(),
          info.repo.lowercased(),
        ].joined(separator: "/")
        guard seen.insert(key).inserted else {
          return nil
        }
        return info
      }
  }

  nonisolated private static func githubPullRequestRemotePriority(_ name: String) -> Int {
    switch name.lowercased() {
    case "origin":
      0
    case "upstream":
      1
    default:
      2
    }
  }

  nonisolated func remoteNames(for repoRoot: URL) async throws -> [String] {
    let path = repoRoot.path(percentEncoded: false)
    let output = try await runGit(
      operation: .remoteList,
      arguments: ["-C", path, "remote"]
    )
    return
      output
      .split(whereSeparator: \.isNewline)
      .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
  }

  nonisolated func fetchRemote(_ remote: String, for repoRoot: URL) async throws {
    let path = repoRoot.path(percentEncoded: false)
    _ = try await runGit(
      operation: .fetchRemote,
      arguments: ["-C", path, "fetch", remote]
    )
  }

  nonisolated func fetchAllRemotes(for repoRoot: URL) async throws {
    _ = try await runGit(
      operation: .fetchRemote,
      arguments: ["-C", repoRoot.path(percentEncoded: false), "fetch", "--all", "--quiet"]
    )
  }

  /// A timer must not fetch, even for a partial clone or a submodule with stale refs.
  nonisolated func idleCloseHold(in tree: MissionWorktree) async throws -> MissionIdleHold? {
    var local = self
    local.localRefsOnly = true
    let before = try await local.idleRevision(in: tree)
    let risks = await local.removalRisks(at: URL(filePath: tree.path), mergedPullRequestHead: nil)
    for risk in risks {
      switch risk.kind {
      case .uncommittedFiles: return .changes
      case .unpushedCommits:
        if risk.submodulePath == nil {
          let refs = try await local.runGit(
            operation: .removalRisks,
            arguments: ["-C", tree.path, "for-each-ref", "--count=1", "--format=%(refname)", "refs/remotes/"])
          if refs.isEmpty { return .noRemote }
        }
        return .unpushed
      case .unverifiable, .checkFailed: return .checkout
      }
    }
    guard try await local.idleRevision(in: tree) == before else { return .checkout }
    return nil
  }

  /// Compare the full Git output before and after the risk check, not the branch at Mission creation.
  nonisolated private func idleRevision(in tree: MissionWorktree) async throws -> String {
    guard let checkout = try await checkoutRevision(at: tree.path, repositoryRoot: tree.root) else {
      throw MissionIdleHold.checkout
    }
    return checkout.output
  }

  /// Lists the work that `git worktree remove --force` would lose: commits that no remote-tracking
  /// ref contains, uncommitted files, and the same in every initialized submodule. Commits that
  /// `mergedPullRequestHead` contains count as upstream, because a squash merge leaves them off
  /// every remote ref.
  ///
  /// The remote refs of the worktree itself are not fetched here: all worktrees of a repository
  /// share them, so the caller fetches once with `fetchAllRemotes`. A submodule clone belongs to
  /// one worktree and has its own refs, so this fetches it when it seems to hold unpushed commits.
  nonisolated func removalRisks(at worktreeURL: URL, mergedPullRequestHead: String?) async -> [GitRemovalRisk] {
    do {
      let upstream = ["--remotes"] + [mergedPullRequestHead].compactMap(\.self)
      let risks = try await workRisks(at: worktreeURL, upstream: upstream, submodulePath: nil)
      return try await risks + submoduleRemovalRisks(in: worktreeURL, pathPrefix: "")
    } catch {
      return [GitRemovalRisk(submodulePath: nil, kind: .checkFailed(error.localizedDescription))]
    }
  }

  nonisolated private func submoduleRemovalRisks(in repositoryURL: URL, pathPrefix: String) async throws
    -> [GitRemovalRisk]
  {
    var risks: [GitRemovalRisk] = []
    for path in try await submodulePaths(in: repositoryURL) {
      let submodulePath = pathPrefix + path
      // No trailing slash: a file or a link at the path must be seen as itself.
      let submoduleURL = repositoryURL.appending(path: path)
      guard FileManager.default.fileExists(atPath: submoduleURL.appending(path: ".git").path(percentEncoded: false))
      else {
        // An uninitialized submodule has an empty folder or none. Anything else there belongs to no
        // repository, and `--ignore-submodules=all` hides it from the status of the worktree.
        if !Self.isEmptyOrMissingFolder(submoduleURL) {
          risks.append(GitRemovalRisk(submodulePath: submodulePath, kind: .unverifiable))
        }
        continue
      }
      do {
        risks += try await workRisks(at: submoduleURL, upstream: ["--remotes"], submodulePath: submodulePath)
        risks += try await submoduleRemovalRisks(in: submoduleURL, pathPrefix: submodulePath + "/")
      } catch {
        risks.append(GitRemovalRisk(submodulePath: submodulePath, kind: .unverifiable))
      }
    }
    return risks
  }

  nonisolated private static func isEmptyOrMissingFolder(_ url: URL) -> Bool {
    let path = url.path(percentEncoded: false)
    if let contents = try? FileManager.default.contentsOfDirectory(atPath: path) {
      return contents.isEmpty
    }
    // Not a folder: a file or a link is there unless nothing is. This does not follow links.
    return (try? FileManager.default.attributesOfItem(atPath: path)) == nil
  }

  nonisolated private func workRisks(at url: URL, upstream: [String], submodulePath: String?) async throws
    -> [GitRemovalRisk]
  {
    let path = url.path(percentEncoded: false)
    // The check runs next to agents that use the worktree: it must not take the index lock. It
    // names the untracked-file mode, because `status.showUntrackedFiles=no` would hide them.
    let status = try await runGit(
      operation: .removalRisks,
      arguments: [
        "-C", path, "--no-optional-locks", "status", "--porcelain=v1", "--untracked-files=normal",
        "--ignore-submodules=all",
      ]
    )
    var unpushedCount = try await unpushedCommitCount(at: path, upstream: upstream)
    if !localRefsOnly, submodulePath != nil, unpushedCount > 0, (try? await fetchAllRemotes(for: url)) != nil {
      unpushedCount = try await unpushedCommitCount(at: path, upstream: upstream)
    }
    let uncommittedCount = status.split(whereSeparator: \.isNewline).count
    var risks: [GitRemovalRisk] = []
    if unpushedCount > 0 {
      risks.append(GitRemovalRisk(submodulePath: submodulePath, kind: .unpushedCommits(unpushedCount)))
    }
    if uncommittedCount > 0 {
      risks.append(GitRemovalRisk(submodulePath: submodulePath, kind: .uncommittedFiles(uncommittedCount)))
    }
    return risks
  }

  nonisolated private func unpushedCommitCount(at path: String, upstream: [String]) async throws -> Int {
    let arguments = ["-C", path, "rev-list", "--count", "--ignore-missing", "HEAD", "--not"] + upstream
    let output = try await runGit(operation: .removalRisks, arguments: arguments)
    guard let count = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
      throw GitClientError.commandFailed(command: "git rev-list --count", message: output)
    }
    return count
  }

  /// The submodule paths that `.gitmodules` in the working tree lists.
  nonisolated private func submodulePaths(in repositoryURL: URL) async throws -> [String] {
    let gitmodulesPath = repositoryURL.appending(path: ".gitmodules").path(percentEncoded: false)
    guard FileManager.default.fileExists(atPath: gitmodulesPath) else { return [] }
    let output = try await runGit(
      operation: .removalRisks,
      arguments: ["config", "--file", gitmodulesPath, "--list"]
    )
    return output.split(whereSeparator: \.isNewline).compactMap { line in
      guard let separator = line.firstIndex(of: "=") else { return nil }
      let key = line[..<separator]
      let path = line[line.index(after: separator)...]
      // An empty path would name the repository itself.
      guard key.hasPrefix("submodule."), key.hasSuffix(".path"), !path.isEmpty else { return nil }
      return String(path)
    }
  }

  nonisolated struct ArchiveRevision: Sendable, Equatable {
    let head: String
    let branch: String?
  }

  nonisolated func archiveRevision(_ tree: Worktree) async -> ArchiveRevision? {
    try? await checkoutRevision(at: tree.location.path, repositoryRoot: tree.repositoryLocation.path)?.revision
  }

  /// Git can find a parent checkout after a directory is replaced. Check both the top level
  /// and the common Git directory that linked worktrees share.
  nonisolated private func checkoutRevision(
    at path: String, repositoryRoot: String
  ) async throws -> (output: String, revision: ArchiveRevision)? {
    let output = try await runGit(
      operation: .removalRisks,
      arguments: [
        "-C", path, "rev-parse", "--show-toplevel", "--path-format=absolute", "--git-common-dir",
        "HEAD", "--symbolic-full-name", "HEAD",
      ])
    let lines = output.split(separator: "\n").map(String.init)
    func absolute(_ path: String) -> String { PathPolicy.trimmingTrailingSlashes(Self.canonicalWorktreePath(path)) }
    let root = absolute(repositoryRoot)
    guard lines.count == 4, absolute(lines[0]) == absolute(path),
      absolute(lines[1]) == root + "/.git" || absolute(lines[1]) == root,
      [40, 64].contains(lines[2].count), lines[2].allSatisfy(\.isHexDigit)
    else { return nil }
    let prefix = "refs/heads/"
    guard lines[3] == "HEAD" || lines[3].hasPrefix(prefix) else { return nil }
    let branch = lines[3] == "HEAD" ? nil : String(lines[3].dropFirst(prefix.count))
    return (output, ArchiveRevision(head: lines[2], branch: branch))
  }

  nonisolated func removeWorktree(_ worktree: Worktree, deleteBranch: Bool) async throws -> URL {
    // The local client removes local worktrees only (RepositoryHost routes by location).
    guard let workingDirectory = worktree.localURL, let repositoryRootURL = worktree.repositoryLocalURL else {
      throw RepositoryHostError.remoteUnavailable(worktree.location)
    }
    let rootPath = repositoryRootURL.path(percentEncoded: false)
    let worktreeURL = workingDirectory.standardizedFileURL
    let worktreePath = Self.canonicalWorktreePath(worktreeURL.path(percentEncoded: false))
    let initialWorktreePaths = try await registeredWorktreePaths(rootPath: rootPath)
    guard initialWorktreePaths.contains(worktreePath) else {
      throw GitClientError.worktreeNotRegistered(
        path: workingDirectory.path(percentEncoded: false)
      )
    }
    let relocatedURL =
      Self.worktreeDirectoryHasGitMetadata(worktreeURL)
      ? Self.relocateWorktreeDirectory(worktreeURL)
      : nil
    if let relocatedURL {
      do {
        _ = try? await runGit(
          operation: .worktreePrune,
          arguments: ["-C", rootPath, "worktree", "prune", "--expire=now"]
        )
        let remainingWorktreePaths = try await registeredWorktreePaths(rootPath: rootPath)
        if remainingWorktreePaths.contains(worktreePath) {
          try await runGitWorktreeRemove(rootPath: rootPath, worktreePath: worktreePath)
        }
      } catch {
        let removalError = error
        do {
          try FileManager.default.moveItem(at: relocatedURL, to: worktreeURL)
        } catch {
          throw GitClientError.worktreeRecoveryFailed(
            path: worktreeURL.path(percentEncoded: false),
            removalError: removalError.localizedDescription,
            recoveryError: error.localizedDescription
          )
        }
        throw removalError
      }
      if deleteBranch {
        _ = try? await deleteLocalBranch(
          named: worktree.name,
          for: repositoryRootURL,
          force: false
        )
      }
      Self.worktreeTrashQueue.async {
        try? FileManager.default.removeItem(at: relocatedURL)
      }
      return workingDirectory
    }
    try await runGitWorktreeRemove(rootPath: rootPath, worktreePath: worktreePath)
    if deleteBranch {
      _ = try? await deleteLocalBranch(
        named: worktree.name,
        for: repositoryRootURL,
        force: false
      )
    }
    return workingDirectory
  }

  nonisolated private func registeredWorktreePaths(rootPath: String) async throws -> Set<String> {
    let output = try await runGit(
      operation: .worktreeList,
      arguments: ["-C", rootPath, "worktree", "list", "--porcelain"]
    )
    // `git worktree list --porcelain` reports the raw on-disk path (e.g. `/private/tmp/foo`),
    // while `worktrees(for:)` stores `standardizedFileURL` paths (which resolve `/private`
    // symlinks to `/tmp`). Canonicalize both sides identically so the removal guard matches
    // externally-created worktrees living under symlinked roots like /tmp or /var.
    return Set(Self.parseGitWorktreePorcelainPaths(output).map(Self.canonicalWorktreePath))
  }

  /// Creates the branch `branchName` at `startPoint`. Git refuses a name that exists, and the
  /// ref update is atomic, so a success proves that this call made the branch. A start
  /// point that is a remote-tracking branch sets the upstream, as `git worktree add -b` does.
  nonisolated func createBranch(named branchName: String, for repoRoot: URL, startPoint: String) async throws {
    _ = try await runGit(
      operation: .branchCreate,
      arguments: ["-C", repoRoot.path(percentEncoded: false), "branch", branchName, startPoint]
    )
  }

  /// The branches that the worktrees of the repository have checked out, as full refs
  /// (`refs/heads/<name>`), as `git worktree list --porcelain` lists them.
  nonisolated func checkedOutBranchRefs(for repoRoot: URL) async throws -> Set<String> {
    let output = try await runGit(
      operation: .worktreeList,
      arguments: ["-C", repoRoot.path(percentEncoded: false), "worktree", "list", "--porcelain"]
    )
    return Self.parseGitWorktreePorcelainBranchRefs(output)
  }

  /// Deletes the branch `branchName` only while it is at `commit`. Git compares the old value
  /// and deletes the ref in one locked update, so a branch that moved stays, and the call
  /// fails. Unlike `git branch -D`, the update does not remove the `branch.<name>` config.
  nonisolated func deleteBranch(named branchName: String, ifAt commit: String, for repoRoot: URL) async throws {
    _ = try await runGit(
      operation: .branchDelete,
      arguments: [
        "-C", repoRoot.path(percentEncoded: false), "update-ref", "--no-deref", "-d", "refs/heads/\(branchName)",
        commit,
      ]
    )
  }

  /// Removes the `branch.<name>` section of the repository config (the upstream that
  /// `git branch` set). A config without the section is not an error.
  nonisolated func removeBranchConfig(named branchName: String, for repoRoot: URL) async throws {
    let arguments = [
      "-C", repoRoot.path(percentEncoded: false), "config", "--remove-section", "branch.\(branchName)",
    ]
    let git = try await resolveGit(false)
    do {
      _ = try await git.run(arguments, shell: shell)
    } catch let error as RemoteRepositoryHostError {
      // A remote host that cannot be reached is not a git failure (docs-ai 084 B3b).
      throw error
    } catch let error as ShellClientError where error.stderr.contains("no such section") {
      return
    } catch {
      let command = ([git.url.path(percentEncoded: false)] + arguments).joined(separator: " ")
      throw wrapShellError(
        error, operation: .branchConfigRemove, command: command, directory: gitWorkingDirectory(arguments))
    }
  }

  nonisolated func deleteLocalBranch(
    named branchName: String,
    for repoRoot: URL,
    force: Bool
  ) async throws -> LocalBranchDeletionOutcome {
    guard !branchName.isEmpty else { return .notRequested }
    let rootPath = repoRoot.path(percentEncoded: false)
    let normalizedName = branchName.lowercased()
    let names = try await localBranchNames(for: repoRoot)
    guard names.contains(normalizedName) else { return .notFound }
    let protectedNames = await protectedLocalBranchNames(for: repoRoot)
    guard !protectedNames.contains(normalizedName) else { return .protected }
    _ = try await runGit(
      operation: .branchDelete,
      arguments: ["-C", rootPath, "branch", force ? "-D" : "-d", branchName]
    )
    return .deleted
  }

  /// `main`, `master`, and the default branch of `origin`, lowercased. A failed read of the
  /// default branch leaves it out.
  nonisolated func protectedLocalBranchNames(for repoRoot: URL) async -> Set<String> {
    var names: Set<String> = ["main", "master"]
    if let defaultRef = try? await defaultRemoteBranchRef(for: repoRoot),
      let defaultBranchName = Self.localBranchName(fromRef: defaultRef)
    {
      names.insert(defaultBranchName.lowercased())
    }
    return names
  }

  nonisolated private static func localBranchName(fromRef ref: String) -> String? {
    let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard let slashIndex = trimmed.firstIndex(of: "/") else {
      return trimmed
    }
    let name = trimmed[trimmed.index(after: slashIndex)...]
    return name.isEmpty ? nil : String(name)
  }

  nonisolated private func parseShortstat(_ output: String) -> (added: Int, removed: Int) {
    let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return (0, 0)
    }
    var added = 0
    var removed = 0
    if let match = trimmed.firstMatch(of: /(\d+)\s+insertions?\(\+\)/) {
      added = Int(match.1) ?? 0
    }
    if let match = trimmed.firstMatch(of: /(\d+)\s+deletions?\(-\)/) {
      removed = Int(match.1) ?? 0
    }
    return (added, removed)
  }

  nonisolated private func parseFileList(_ output: String) -> [String] {
    output
      .split(whereSeparator: \.isNewline)
      .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
  }

  nonisolated private func parseNULFileList(_ output: String) -> [String] {
    output
      .split(separator: "\0", omittingEmptySubsequences: true)
      .map(String.init)
  }

  nonisolated private func parseFileListCount(_ output: String) -> Int {
    parseFileList(output).count
  }

  nonisolated private func lastNonEmptyLine(in output: String) -> String? {
    output
      .split(whereSeparator: \.isNewline)
      .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
      .last { !$0.isEmpty }
  }

  nonisolated private func parseRefLines(_ output: String, prefix: String) -> [String] {
    output
      .split(whereSeparator: \.isNewline)
      .compactMap { line -> String? in
        let ref = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty else {
          return nil
        }
        return ref.hasPrefix(prefix) ? String(ref.dropFirst(prefix.count)) : ref
      }
  }

  nonisolated private func parseRemoteBranchRefs(_ output: String) -> (refs: [String], defaultBranch: String?) {
    var refs: [String] = []
    var defaultBranch: String?
    for rawLine in output.split(whereSeparator: \.isNewline) {
      let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
      if line.hasPrefix("ref:") {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[1] == "HEAD" else {
          continue
        }
        let target = parts[0]
          .dropFirst("ref:".count)
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if let branch = normalizeHeadRef(target) {
          defaultBranch = branch
        }
        continue
      }
      let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
      guard parts.count >= 2,
        let branch = normalizeHeadRef(String(parts[1]))
      else {
        continue
      }
      refs.append(branch)
    }
    return (deduplicated(refs), defaultBranch)
  }

  nonisolated private func normalizeHeadRef(_ value: String) -> String? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    let prefix = "refs/heads/"
    guard trimmed.hasPrefix(prefix) else {
      return nil
    }
    let branch = String(trimmed.dropFirst(prefix.count))
    return branch.isEmpty ? nil : branch
  }

  nonisolated private func deduplicated(_ values: [String]) -> [String] {
    var seen = Set<String>()
    return values.filter { seen.insert($0).inserted }
  }

  nonisolated private func deduplicatedOptions(_ options: [GitBranchRefOption]) -> [GitBranchRefOption] {
    var seen = Set<String>()
    return options.filter { seen.insert($0.id).inserted }
  }

  nonisolated private func normalizeRemoteRef(_ value: String) -> String? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return nil
    }
    let prefix = "refs/remotes/"
    if trimmed.hasPrefix(prefix) {
      return String(trimmed.dropFirst(prefix.count))
    }
    return trimmed
  }

  nonisolated private func localHeadBranchRef(for repoRoot: URL) async throws -> String? {
    let path = repoRoot.path(percentEncoded: false)
    let output = try await runGit(
      operation: .localHeadRef,
      arguments: ["-C", path, "symbolic-ref", "--short", "HEAD"]
    )
    let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  nonisolated private func resolveLocalHead(_ localHead: String?, repoRoot: URL) async -> String? {
    guard let localHead else { return nil }
    if await refExists(localHead, repoRoot: repoRoot) {
      return localHead
    }
    return nil
  }

  nonisolated static func preferredBaseRef(remote: String?, localHead: String?) -> String? {
    remote ?? localHead
  }

  nonisolated private func refExists(_ ref: String, repoRoot: URL) async -> Bool {
    let path = repoRoot.path(percentEncoded: false)
    do {
      _ = try await runGit(
        operation: .defaultRemoteBranchRef,
        arguments: ["-C", path, "rev-parse", "--verify", "--quiet", ref]
      )
      return true
    } catch {
      return false
    }
  }

  nonisolated private func runGit(
    operation: GitOperation,
    arguments: [String]
  ) async throws -> String {
    let git = try await resolveGit(false)
    let command = ([git.url.path(percentEncoded: false)] + arguments).joined(separator: " ")
    do {
      return try await git.run(arguments, localRefsOnly: localRefsOnly, shell: shell).stdout
    } catch let error as RemoteRepositoryHostError {
      // A remote host that cannot be reached is not a git failure (docs-ai 084 B3b).
      throw error
    } catch {
      throw wrapShellError(
        error, operation: operation, command: command, directory: gitWorkingDirectory(arguments))
    }
  }

  nonisolated private func runWtList(repoRoot: URL) async throws -> String {
    let wtURL = try wtScriptURL()
    let arguments = ["ls", "--json"]
    return try await runBundledWtProcess(
      operation: .worktreeList,
      executableURL: wtURL,
      arguments: arguments,
      currentDirectoryURL: repoRoot
    )
  }

  nonisolated private func wtScriptURL() throws -> URL {
    try executor.wtScriptURL()
  }

  nonisolated private func runBundledWtProcess(
    operation: GitOperation,
    executableURL: URL,
    arguments: [String],
    currentDirectoryURL: URL?
  ) async throws -> String {
    let git = try await resolveGit(false)
    let command = ([executableURL.path(percentEncoded: false)] + arguments).joined(separator: " ")
    do {
      return try await shell.run(
        URL(fileURLWithPath: "/usr/bin/env"),
        git.environmentArguments + [executableURL.path(percentEncoded: false)] + arguments,
        currentDirectoryURL
      ).stdout
    } catch {
      throw wrapShellError(
        error, operation: operation, command: command,
        directory: currentDirectoryURL?.path(percentEncoded: false))
    }
  }

  /// The path of `target` relative to `base`, from path components only. The remote
  /// host uses it for paths on another machine (docs-ai 084 B3).
  nonisolated static func relativePath(from base: URL, to target: URL) -> String {
    let baseComponents = base.standardizedFileURL.pathComponents
    let targetComponents = target.standardizedFileURL.pathComponents
    var index = 0
    while index < min(baseComponents.count, targetComponents.count),
      baseComponents[index] == targetComponents[index]
    {
      index += 1
    }
    var result: [String] = []
    if index < baseComponents.count {
      result.append(contentsOf: Array(repeating: "..", count: baseComponents.count - index))
    }
    if index < targetComponents.count {
      result.append(contentsOf: targetComponents[index...])
    }
    if result.isEmpty {
      return "."
    }
    return result.joined(separator: "/")
  }

  nonisolated private static func directoryURL(for path: URL) -> URL {
    if path.hasDirectoryPath {
      return path
    }
    return path.deletingLastPathComponent()
  }

  nonisolated private func runGitWorktreeRemove(
    rootPath: String,
    worktreePath: String
  ) async throws {
    _ = try await runGit(
      operation: .worktreeRemove,
      arguments: [
        "-C",
        rootPath,
        "worktree",
        "remove",
        "--force",
        worktreePath,
      ]
    )
  }

  /// Deletes relocated worktrees one at a time. A large worktree takes many seconds, so this work
  /// must not hold a thread of the cooperative pool.
  nonisolated private static let worktreeTrashQueue = DispatchQueue(
    label: "com.onevcat.prowl.worktree-trash", qos: .utility)

  nonisolated private static func relocateWorktreeDirectory(_ worktreeURL: URL) -> URL? {
    let fileManager = FileManager.default
    let worktreePath = worktreeURL.path(percentEncoded: false)
    guard fileManager.fileExists(atPath: worktreePath) else {
      return nil
    }
    let candidates = [
      URL(filePath: "/tmp", directoryHint: .isDirectory),
      fileManager.temporaryDirectory,
    ]
    for baseURL in candidates {
      let trashBaseURL = baseURL.appending(
        path: "prowl-worktree-trash",
        directoryHint: URL.DirectoryHint.isDirectory
      )
      do {
        try fileManager.createDirectory(at: trashBaseURL, withIntermediateDirectories: true)
      } catch {
        continue
      }
      let destinationURL = trashBaseURL.appending(
        path: "\(worktreeURL.lastPathComponent)-\(UUID().uuidString)",
        directoryHint: URL.DirectoryHint.isDirectory
      )
      do {
        try fileManager.moveItem(at: worktreeURL, to: destinationURL)
        return destinationURL
      } catch {
        continue
      }
    }
    return nil
  }

  nonisolated private static func worktreeDirectoryHasGitMetadata(_ worktreeURL: URL) -> Bool {
    let gitMetadataURL = worktreeURL.appending(path: ".git")
    return FileManager.default.fileExists(atPath: gitMetadataURL.path(percentEncoded: false))
  }

  /// Resolves filesystem symlinks and normalizes a worktree path so Git's raw on-disk paths
  /// compare equal to the URLs Prowl tracks internally.
  nonisolated static func canonicalWorktreePath(_ path: String) -> String {
    URL(fileURLWithPath: path)
      .standardizedFileURL
      .resolvingSymlinksInPath()
      .standardizedFileURL
      .path(percentEncoded: false)
  }

  nonisolated static func parseGitWorktreePorcelainPaths(_ output: String) -> Set<String> {
    Set(
      output
        .split(whereSeparator: \.isNewline)
        .compactMap { line -> String? in
          let prefix = "worktree "
          guard line.hasPrefix(prefix) else {
            return nil
          }
          return String(line.dropFirst(prefix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        .filter { !$0.isEmpty }
    )
  }

  nonisolated static func parseGitWorktreePorcelainBranchRefs(_ output: String) -> Set<String> {
    Set(
      output
        .split(whereSeparator: \.isNewline)
        .compactMap { line -> String? in
          let prefix = "branch "
          guard line.hasPrefix(prefix) else {
            return nil
          }
          return String(line.dropFirst(prefix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        .filter { !$0.isEmpty }
    )
  }

  nonisolated static func parseRepositoryWebInfo(_ remoteURL: String) -> GitRemoteWebInfo? {
    let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return nil
    }
    if trimmed.hasPrefix("git@") {
      let parts = trimmed.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: true)
      guard parts.count == 2 else {
        return nil
      }
      let hostAndPath = parts[1]
      let hostParts = hostAndPath.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: true)
      guard hostParts.count == 2 else {
        return nil
      }
      return parseRepositoryWebInfo(host: String(hostParts[0]), port: nil, path: String(hostParts[1]))
    }
    guard let url = URL(string: trimmed), let host = url.host else {
      return nil
    }
    let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    return parseRepositoryWebInfo(host: host, port: url.port, path: path)
  }

  nonisolated static func parseGithubRemoteInfo(_ remoteURL: String) -> GithubRemoteInfo? {
    guard let remoteWebInfo = parseRepositoryWebInfo(remoteURL) else {
      return nil
    }
    return parseGithubRemoteInfo(remoteWebInfo)
  }

  nonisolated private static func parseRepositoryWebInfo(
    host: String,
    port: Int?,
    path: String
  ) -> GitRemoteWebInfo? {
    let components = path.split(separator: "/", omittingEmptySubsequences: true)
    guard components.count >= 2 else {
      return nil
    }
    var repositoryPath = components.map(String.init).joined(separator: "/")
    if repositoryPath.hasSuffix(".git") {
      repositoryPath = String(repositoryPath.dropLast(4))
    }
    guard !repositoryPath.isEmpty else {
      return nil
    }
    return GitRemoteWebInfo(host: host, repositoryPath: repositoryPath, port: port)
  }

  nonisolated private static func parseGithubRemoteInfo(_ remoteWebInfo: GitRemoteWebInfo) -> GithubRemoteInfo? {
    let normalizedHost = remoteWebInfo.host.lowercased()
    if GitlabHosts.contains(normalizedHost) {
      return GitlabHosts.remoteInfo(host: remoteWebInfo.host, path: remoteWebInfo.repositoryPath)
    }
    guard normalizedHost.contains("github") else {
      return nil
    }
    let components = remoteWebInfo.repositoryPath.split(separator: "/", omittingEmptySubsequences: true)
    guard components.count >= 2 else {
      return nil
    }
    let owner = String(components[0])
    let repo = String(components[1])
    guard !owner.isEmpty, !repo.isEmpty else {
      return nil
    }
    return GithubRemoteInfo(host: remoteWebInfo.host, owner: owner, repo: repo)
  }

}

/// Byte scans over `Data`'s contiguous storage.
///
/// `Data` conforms to `Sequence`, so `reduce` and `contains` walk it through
/// `Data.Iterator` with a value-witness call per byte. Sampling a running instance
/// for 300 s attributed roughly one whole core to exactly that path inside
/// `countLines` — 31% in `Sequence.reduce`, 30% in `Data.Iterator.next`, 22% in
/// value witnesses — about 72% of everything the process was burning, while
/// counting lines in untracked files. `memchr` scans sparse matches in vectorized
/// segments; a raw-pointer fallback bounds the cost when matches are dense.
extension Data {
  /// Occurrences of `byte` in the whole buffer.
  fileprivate nonisolated func countOccurrences(of byte: UInt8) -> Int {
    withUnsafeBytes { raw -> Int in
      guard let base = raw.baseAddress, !raw.isEmpty else { return 0 }
      var count = 0
      var scanned = 0
      let denseMatchLimit = 2_048
      while scanned < raw.count,
        let hit = memchr(base + scanned, Int32(byte), raw.count - scanned)
      {
        // memchr returns the hit itself, so resume one byte past it.
        scanned = base.distance(to: UnsafeRawPointer(hit)) + 1
        count += 1
        if count == denseMatchLimit {
          let remaining = raw.count - scanned
          let bytes = (base + scanned).assumingMemoryBound(to: UInt8.self)
          for index in 0..<remaining {
            count += bytes[index] == byte ? 1 : 0
          }
          break
        }
      }
      return count
    }
  }

  /// Whether `byte` occurs anywhere in the buffer. Stops at the first hit.
  fileprivate nonisolated func containsByte(_ byte: UInt8) -> Bool {
    withUnsafeBytes { raw -> Bool in
      guard let base = raw.baseAddress, !raw.isEmpty else { return false }
      return memchr(base, Int32(byte), raw.count) != nil
    }
  }
}
