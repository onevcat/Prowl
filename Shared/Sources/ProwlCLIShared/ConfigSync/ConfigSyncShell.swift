import Foundation

/// The output of one `git` or `gh` process. A non-zero exit is a value, not an error: the caller
/// decides what it means.
nonisolated public struct ConfigSyncProcessOutput: Equatable, Sendable {
  public let succeeded: Bool
  public let stdout: String
  public let stderr: String

  public init(succeeded: Bool, stdout: String, stderr: String) {
    self.succeeded = succeeded
    self.stdout = stdout
    self.stderr = stderr
  }

  /// The first line of stderr (or stdout), for an error message.
  public var detail: String {
    let text = stderr.isEmpty ? stdout : stderr
    return
      text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
  }
}

/// Runs `git` and `gh` for config sync. The process never waits for input (docs-ai 102, "No
/// prompts, ever"): stdin is empty, the prompt helpers are off, and each call has a time limit.
nonisolated public struct ConfigSyncShell: Sendable {
  public let gitPath: String
  public let ghPath: String?
  public let baseEnvironment: [String: String]
  /// The time limit of a step that uses the network (`ls-remote`, `fetch`, `clone`, `gh`).
  public var networkTimeout: TimeInterval = 120

  public static let localTimeout: TimeInterval = 30

  public init(gitPath: String, ghPath: String?, baseEnvironment: [String: String]) {
    self.gitPath = gitPath
    self.ghPath = ghPath
    self.baseEnvironment = baseEnvironment
  }

  /// Finds `git` and `gh` on `PATH`. `/usr/bin/git` is a shim that opens an install dialog when the
  /// Command Line Tools are missing, so it counts only when the tools are installed.
  public static func current(
    environment: [String: String] = ProcessInfo.processInfo.environment, ghPath: String? = nil
  ) throws -> Self {
    let directories = (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init)
    let fileManager = FileManager.default
    func find(_ name: String) -> String? {
      directories.map { ($0 as NSString).appendingPathComponent(name) }.first {
        fileManager.isExecutableFile(atPath: $0)
      }
    }
    guard let git = find("git"), git != "/usr/bin/git" || developerToolsInstalled() else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.gitNotFound,
        "Git is not installed. Install the Command Line Tools with `xcode-select --install`, then try again.")
    }
    return Self(gitPath: git, ghPath: ghPath ?? find("gh"), baseEnvironment: environment)
  }

  private static func developerToolsInstalled() -> Bool {
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/xcode-select")
    process.arguments = ["-p"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return false }
    process.waitUntilExit()
    return process.terminationStatus == 0
  }

  /// Variables that only choose how Git connects or which user config it reads. All other `GIT_*`
  /// variables (for example `GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE`) are removed, so that an
  /// inherited value cannot point Git at a different repository.
  static let keptGitVariables: Set<String> = [
    "GIT_SSH_COMMAND", "GIT_SSH", "GIT_SSH_VARIANT", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_SYSTEM",
  ]

  func environment(ceiling: URL?) -> [String: String] {
    var environment = baseEnvironment.filter { key, _ in
      !key.hasPrefix("GIT_") || Self.keptGitVariables.contains(key)
    }
    environment["SSH_ASKPASS"] = nil
    environment["GIT_TERMINAL_PROMPT"] = "0"
    environment["GIT_MERGE_AUTOEDIT"] = "no"
    environment["GH_PROMPT_DISABLED"] = "1"
    environment["SSH_ASKPASS_REQUIRE"] = "never"
    environment["LC_ALL"] = "C"
    if environment["GIT_SSH_COMMAND"] == nil, environment["GIT_SSH"] == nil {
      environment["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes"
    }
    if let ceiling {
      environment["GIT_CEILING_DIRECTORIES"] = ceiling.path(percentEncoded: false)
    }
    return environment
  }

  /// Config for each command in the config repository, whatever the user's Git config says. Sync
  /// commits do not sign: no command here can answer a passphrase or a 1Password prompt, so a
  /// signed commit waits until the timeout and automatic sync pauses.
  static let repositoryConfig = ["-c", "commit.gpgSign=false"]

  /// `git` with `--git-dir` and `--work-tree` of `repository`, and a ceiling at its parent, so that
  /// Git never finds a different repository.
  /// `extra` sets variables after the inherited `GIT_*` ones are removed (for example a temporary
  /// `GIT_INDEX_FILE` of a dry run).
  /// `input` is the standard input of the process (for example the paths of `check-ignore --stdin`).
  public func git(
    _ arguments: [String], repository: URL, timeout: TimeInterval = Self.localTimeout, extra: [String: String] = [:],
    input: Data = Data()
  ) async throws -> ConfigSyncProcessOutput {
    let path = repository.path(percentEncoded: false).trimmingSuffix("/")
    return try await run(
      gitPath, ["--git-dir=\(path)/.git", "--work-tree=\(path)"] + Self.repositoryConfig + arguments,
      directory: repository,
      ceiling: repository.deletingLastPathComponent(), timeout: timeout, extra: extra, input: input)
  }

  /// `git` outside a repository (`ls-remote`, `clone`, `init`), from a folder that is not in one.
  public func gitOutside(
    _ arguments: [String], directory: URL? = nil, timeout: TimeInterval? = nil
  ) async throws -> ConfigSyncProcessOutput {
    let directory = directory ?? FileManager.default.temporaryDirectory
    return try await run(
      gitPath, arguments, directory: directory, ceiling: directory.deletingLastPathComponent(),
      timeout: timeout ?? networkTimeout)
  }

  /// `git` without a ceiling, for discovery only: it must see an enclosing repository.
  public func gitDiscover(_ arguments: [String], directory: URL) async throws -> ConfigSyncProcessOutput {
    try await run(gitPath, arguments, directory: directory, ceiling: nil, timeout: Self.localTimeout)
  }

  public func gh(_ arguments: [String]) async throws -> ConfigSyncProcessOutput {
    guard let ghPath else {
      throw ConfigSyncError(
        ConfigSyncErrorCode.ghNotFound, "GitHub CLI (gh) is not installed. Install it, or give the remote URL.")
    }
    return try await run(
      ghPath, arguments, directory: FileManager.default.temporaryDirectory, ceiling: nil,
      timeout: networkTimeout)
  }

  private func run(
    _ executable: String, _ arguments: [String], directory: URL, ceiling: URL?, timeout: TimeInterval,
    extra: [String: String] = [:], input: Data = Data()
  ) async throws -> ConfigSyncProcessOutput {
    let configuration = WorkflowScriptExecutor.Configuration(
      executable: executable, arguments: arguments, directory: directory,
      environment: environment(ceiling: ceiling).merging(extra) { $1 }
    ).limits(timeout: timeout)
    do {
      let result = try await WorkflowScriptExecutor.run(configuration, request: input)
      return ConfigSyncProcessOutput(
        succeeded: true, stdout: Self.text(result.stdout),
        stderr: Self.text(result.stderr))
    } catch let error as WorkflowScriptExecutionError {
      let name = (executable as NSString).lastPathComponent
      switch error.code {
      case "exit":
        return ConfigSyncProcessOutput(
          succeeded: false, stdout: Self.text(error.stdout),
          stderr: Self.text(error.stderr))
      case "timeout":
        throw ConfigSyncError(
          ConfigSyncErrorCode.timedOut, "`\(name) \(arguments.first ?? "")` did not end in \(Int(timeout)) seconds.")
      case "cancelled":
        throw CancellationError()
      default:
        throw ConfigSyncError(ConfigSyncErrorCode.gitFailed, "Cannot run \(name): \(error.message)")
      }
    }
  }

  /// Git output is UTF-8. Output that is not (for example a path in another encoding) is read as
  /// Latin-1, so that an error message is not lost.
  private static func text(_ data: Data) -> String {
    String(bytes: data, encoding: .utf8) ?? String(bytes: data, encoding: .isoLatin1) ?? ""
  }
}
