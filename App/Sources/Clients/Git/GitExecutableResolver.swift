import ConcurrencyExtras
import Foundation

nonisolated struct GitExecutable: Sendable, Equatable {
  let url: URL
  let searchPath: String

  var environment: [String: String] {
    var values = ["PATH": searchPath, "LC_ALL": "C", "LANG": "C"]
    if let developerDirectory = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] {
      values["DEVELOPER_DIR"] = developerDirectory
    }
    return values
  }

  /// The app environment with the Git values applied, for a child process that gets a full environment.
  var processEnvironment: [String: String] {
    ProcessInfo.processInfo.environment.merging(environment) { _, selected in selected }
  }

  var environmentArguments: [String] {
    var arguments = ["PATH=\(searchPath)", "LC_ALL=C", "LANG=C"]
    if let developerDirectory = environment["DEVELOPER_DIR"] {
      arguments.append("DEVELOPER_DIR=\(developerDirectory)")
    }
    return arguments
  }

  func run(_ arguments: [String], in directory: URL? = nil, localRefsOnly: Bool = false, shell: ShellClient)
    async throws
    -> ShellOutput
  {
    var values = environmentArguments
    if localRefsOnly {
      // Older Git rejects --no-lazy-fetch and ignores GIT_NO_LAZY_FETCH. Deny all transports too.
      values += ["GIT_NO_LAZY_FETCH=1", "GIT_ALLOW_PROTOCOL=", "GIT_OPTIONAL_LOCKS=0"]
    }
    return try await shell.run(
      URL(fileURLWithPath: "/usr/bin/env"),
      values + [url.path(percentEncoded: false)] + arguments, directory)
  }
}

actor GitExecutableResolver {
  static let shared = GitExecutableResolver()

  // Synchronous workflow observation must not discover executables on the main thread.
  nonisolated var cachedExecutable: GitExecutable? { cached.value }
  nonisolated private let cached = LockIsolated<GitExecutable?>(nil)
  private var inFlight: Task<Void, Never>?
  private var discoveryID: UUID?
  private var waiters: [UUID: CheckedContinuation<GitExecutable, Error>] = [:]
  private let processPath: String
  private let fallbackPaths: [String]

  init(
    processPath: String = ProcessInfo.processInfo.environment["PATH"]
      ?? "/usr/bin:/bin:/usr/sbin:/sbin",
    fallbackPaths: [String] = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
  ) {
    self.processPath = processPath
    self.fallbackPaths = fallbackPaths
  }

  func resolve(revalidate: Bool = false, shell: ShellClient = .probe()) async throws
    -> GitExecutable
  {
    try Task.checkCancellation()
    if inFlight == nil, !revalidate, let executable = cached.value { return executable }
    let waiterID = UUID()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        guard !Task.isCancelled else {
          continuation.resume(throwing: CancellationError())
          return
        }
        waiters[waiterID] = continuation
        if inFlight == nil { startDiscovery(shell: shell) }
      }
    } onCancel: {
      Task { await self.cancelWaiter(waiterID) }
    }
  }

  private func startDiscovery(shell: ShellClient) {
    let id = UUID()
    discoveryID = id
    let previous = cached.value
    inFlight = Task {
      let result: Result<GitExecutable, Error>
      do {
        var diagnostics: [String] = []
        if let previous, try await validate(previous, shell: shell, diagnostics: &diagnostics) {
          result = .success(previous)
        } else {
          result = .success(try await discover(shell: shell, diagnostics: &diagnostics))
        }
      } catch {
        result = .failure(error)
      }
      finishDiscovery(id: id, result: result)
    }
  }

  private func finishDiscovery(id: UUID, result: Result<GitExecutable, Error>) {
    // A cancelled probe can finish after a new discovery has started.
    guard discoveryID == id else { return }
    cached.setValue(try? result.get())
    inFlight = nil
    discoveryID = nil
    let pending = waiters.values
    waiters = [:]
    for continuation in pending { continuation.resume(with: result) }
  }

  private func cancelWaiter(_ id: UUID) {
    guard let continuation = waiters.removeValue(forKey: id) else { return }
    continuation.resume(throwing: CancellationError())
    if waiters.isEmpty {
      inFlight?.cancel()
      inFlight = nil
      discoveryID = nil
    }
  }

  /// Selects Git in the order the user's login shell finds it, then from the process PATH
  /// and common locations. Child processes get the login PATH, so hooks and helpers
  /// (`git-lfs`, credential helpers, `ssh`) find the same tools as in a terminal.
  private func discover(shell: ShellClient, diagnostics: inout [String]) async throws
    -> GitExecutable
  {
    let loginPath = try await loginShellPath(shell: shell, diagnostics: &diagnostics)
    let childPath = loginPath ?? processPath
    var tried: Set<String> = []
    for candidates in [loginPath, processPath, fallbackPaths.joined(separator: ":")].compactMap(\.self) {
      if let executable = try await firstWorking(
        in: candidates, childPath: childPath, shell: shell, tried: &tried, diagnostics: &diagnostics)
      {
        return executable
      }
    }
    throw GitClientError.unavailable(details: diagnostics.joined(separator: "\n"))
  }

  private func loginShellPath(shell: ShellClient, diagnostics: inout [String]) async throws -> String? {
    do {
      try Task.checkCancellation()
      let output = try await shell.runLogin(
        URL(fileURLWithPath: "/usr/bin/printenv"), ["PATH"], nil, log: false
      ).stdout
      // Startup files can print to stdout before `printenv` runs; PATH is its last line.
      let path = output.split(whereSeparator: \.isNewline).last { !$0.allSatisfy(\.isWhitespace) }
      return path.map { String($0).trimmingCharacters(in: .whitespaces) }
    } catch {
      try Task.checkCancellation()
      diagnostics.append("Login PATH: \(error.localizedDescription)")
      return nil
    }
  }

  private func firstWorking(
    in candidates: String,
    childPath: String,
    shell: ShellClient,
    tried: inout Set<String>,
    diagnostics: inout [String]
  ) async throws -> GitExecutable? {
    try Task.checkCancellation()
    for directory in candidates.split(separator: ":") where directory.hasPrefix("/") {
      try Task.checkCancellation()
      let url = URL(fileURLWithPath: String(directory)).appending(path: "git")
      guard tried.insert(url.path).inserted, FileManager.default.isExecutableFile(atPath: url.path)
      else { continue }
      // Put the selected Git first only when another Git could shadow it. A prepended
      // directory also shadows the user's other tools, such as `python3` in /usr/bin.
      let searchPath =
        Self.isFirstGit(in: String(directory), path: childPath) ? childPath : "\(directory):\(childPath)"
      let executable = GitExecutable(url: url, searchPath: searchPath)
      if try await validate(executable, shell: shell, diagnostics: &diagnostics) {
        return executable
      }
    }
    return nil
  }

  /// Whether a bare `git` lookup on `path` finds `directory` first. An empty or relative
  /// entry resolves against the working directory, such as a repository with its own `git`,
  /// so one before `directory` counts as a possible shadow.
  private static func isFirstGit(in directory: String, path: String) -> Bool {
    for entry in path.split(separator: ":", omittingEmptySubsequences: false).map(String.init) {
      if entry == directory { return true }
      if !entry.hasPrefix("/") || FileManager.default.isExecutableFile(atPath: "\(entry)/git") {
        return false
      }
    }
    return false
  }

  private func validate(
    _ executable: GitExecutable, shell: ShellClient, diagnostics: inout [String]
  ) async throws -> Bool {
    do {
      try Task.checkCancellation()
      let output = try await executable.run(["--version"], shell: shell)
      try Task.checkCancellation()
      guard output.stdout.hasPrefix("git version ") else {
        diagnostics.append("\(executable.url.path): unexpected version output")
        return false
      }
      return true
    } catch {
      try Task.checkCancellation()
      diagnostics.append("\(executable.url.path): \(error.localizedDescription)")
      return false
    }
  }
}
