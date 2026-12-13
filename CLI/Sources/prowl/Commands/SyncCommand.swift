// ProwlCLI/Commands/SyncCommand.swift
// Local-only sync of ~/.prowl/config through a backend (docs-ai 102). Never opens the socket.

import ArgumentParser
import Foundation
import ProwlCLIShared

struct SyncCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "sync",
    abstract: "Back up and sync ~/.prowl/config (profiles, commands, workflows) through Git.",
    discussion: """
      Runs locally; it never contacts or launches the app. Connect this Mac once with \
      `prowl sync setup git <remote-url>`; `prowl sync status` shows the state. Use a private \
      repository. `prowl sync` commits this Mac's changes, pulls and pushes; `pull` and `push` do one \
      direction. A conflict stops the command with the files and a prompt for a coding agent. \
      Commands that change data take --dry-run.
      """,
    subcommands: [
      SyncRunCommand.self,
      SyncSetupCommand.self,
      SyncStatusCommand.self,
      SyncPullCommand.self,
      SyncPushCommand.self,
      SyncAbortCommand.self,
      SyncDisconnectCommand.self,
    ],
    defaultSubcommand: SyncRunCommand.self
  )
}

struct SyncSetupCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "setup",
    abstract: "Connect this Mac's config folder to a backend.",
    subcommands: [SyncSetupGitCommand.self]
  )
}

struct SyncSetupGitCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "git",
    abstract: "Connect config to a Git remote. Setup never merges and never pushes.",
    discussion: """
      Give the remote URL, or --create <name> to use or create a private GitHub repository \
      through gh. When this Mac and the remote both have settings with unrelated histories, \
      choose --merge (the first `prowl sync` merges them) or --replace-local (this Mac's \
      config folder goes to the Trash and the remote is cloned).
      """
  )

  @Argument(help: "The remote URL. Leave it out with --create.")
  var remoteURL: String?

  @Option(name: .long, help: "Use or create this private GitHub repository through gh (name or owner/name).")
  var create: String?

  @Option(name: .long, help: "The branch. Defaults to the default branch of the remote, or main.")
  var branch: String?

  @Flag(name: .long, help: "Merge this Mac's settings with the remote in the first `prowl sync`.")
  var merge = false

  @Flag(name: .long, help: "Replace this Mac's config folder with a clone of the remote (the old one goes to the Trash).")
  var replaceLocal = false

  @Flag(name: .long, help: "Report what setup would do, and change nothing.")
  var dryRun = false

  @Flag(name: .long, help: "Commit or push values that look like tokens or keys, after you checked them.")
  var allowFindings = false

  @OptionGroup var options: GlobalOptions

  func makeRequest() throws -> GitSyncSetupRequest {
    let remote: GitSyncSetupRequest.Remote
    switch (remoteURL, create) {
    case (let url?, nil): remote = .url(url)
    case (nil, let name?): remote = .create(name)
    default:
      throw ExitError(code: CLIErrorCode.invalidArgument, message: "Give a remote URL or --create <name>, not both.")
    }
    guard !(merge && replaceLocal) else {
      throw ExitError(code: CLIErrorCode.invalidArgument, message: "Use --merge or --replace-local, not both.")
    }
    let choice: GitSyncSetupRequest.Choice? = merge ? .merge : replaceLocal ? .replaceLocal : nil
    return GitSyncSetupRequest(
      remote: remote, branch: branch, choice: choice, dryRun: dryRun, allowFindings: allowFindings)
  }

  mutating func run() throws {
    try SyncCommandRunner.run(options: options, input: makeRequest) { sync, request in
      .setup(try await sync.setupGit(request))
    }
  }
}

struct SyncStatusCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "status",
    abstract: "Show the sync state of this Mac. Works offline for the local part."
  )

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    try SyncCommandRunner.run(options: options) { sync, _ in
      .status(try await sync.status())
    }
  }
}

/// Bare `prowl sync`.
struct SyncRunCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "run",
    abstract: "Commit this Mac's changes, pull, and push (the default of `prowl sync`).",
    shouldDisplay: false
  )

  @Flag(name: .long, help: "Report what the command would do, and change nothing.")
  var dryRun = false

  @Flag(name: .long, help: "Commit or push values that look like tokens or keys, after you checked them.")
  var allowFindings = false

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    let dryRun = dryRun
    let allowFindings = allowFindings
    try SyncCommandRunner.run(options: options) { sync, _ in
      .sync(try await sync.transfer(.sync, dryRun: dryRun, allowFindings: allowFindings))
    }
  }
}

struct SyncPullCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "pull",
    abstract: "Commit this Mac's changes and take the changes of the remote. Never pushes."
  )

  @Flag(name: .long, help: "Report what pull would do (with the conflicts it would give), and change nothing.")
  var dryRun = false

  @Flag(name: .long, help: "Commit or push values that look like tokens or keys, after you checked them.")
  var allowFindings = false

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    let dryRun = dryRun
    let allowFindings = allowFindings
    try SyncCommandRunner.run(options: options) { sync, _ in
      .pull(try await sync.transfer(.pull, dryRun: dryRun, allowFindings: allowFindings))
    }
  }
}

struct SyncPushCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "push",
    abstract: "Commit this Mac's changes and send them. Never merges: pull first when the remote moved."
  )

  @Flag(name: .long, help: "Report what push would do, and change nothing.")
  var dryRun = false

  @Flag(name: .long, help: "Commit or push values that look like tokens or keys, after you checked them.")
  var allowFindings = false

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    let dryRun = dryRun
    let allowFindings = allowFindings
    try SyncCommandRunner.run(options: options) { sync, _ in
      .push(try await sync.transfer(.push, dryRun: dryRun, allowFindings: allowFindings))
    }
  }
}

struct SyncAbortCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "abort",
    abstract: "Undo a pull that stopped with a conflict (git merge --abort)."
  )

  @Flag(name: .long, help: "Report what abort would discard, and change nothing.")
  var dryRun = false

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    let dryRun = dryRun
    try SyncCommandRunner.run(options: options) { sync, _ in
      .abort(try await sync.abort(dryRun: dryRun))
    }
  }
}

struct SyncDisconnectCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "disconnect",
    abstract: "Forget the sync connection. The config folder and its .git folder stay."
  )

  @Flag(name: .long, help: "Report what disconnect would do, and change nothing.")
  var dryRun = false

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    let dryRun = dryRun
    try SyncCommandRunner.run(options: options) { sync, _ in
      .disconnect(try sync.disconnect(dryRun: dryRun))
    }
  }
}

enum SyncCommandRunner {
  static let commandName = "sync"

  /// Runs `body` inside `CLIExecution`, so that every failure (also an argument check in `input`)
  /// gives the `prowl.cli.sync.v1` error envelope.
  static func run<Input: Sendable>(
    options: GlobalOptions,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    input: () throws -> Input,
    _ body: @escaping @Sendable (ConfigSync, Input) async throws -> SyncCommandPayload
  ) throws {
    try CLIExecution.run(command: commandName, output: options.outputMode, colorEnabled: options.colorEnabled) {
      let payload: SyncCommandPayload
      do {
        let value = try input()
        let sync = ConfigSync(paths: .current(environment: environment), shell: try .current(environment: environment))
        payload = try blockingAwait { try await body(sync, value) }
      } catch let error as ExitError {
        throw error
      } catch let error as ConfigSyncError {
        let details = try error.conflict.map(RawJSON.init(encoding:)) ?? error.findings.map(RawJSON.init(encoding:))
        throw ExitError(code: error.code, message: error.message, details: details)
      } catch {
        throw ExitError(code: ConfigSyncErrorCode.failed, message: error.localizedDescription)
      }
      let response = CommandResponse(
        ok: true,
        command: commandName,
        schemaVersion: SyncCommandPayload.schemaVersion,
        data: try RawJSON(encoding: payload)
      )
      OutputRenderer.render(response, mode: options.outputMode)
    }
  }

  static func run(
    options: GlobalOptions,
    _ body: @escaping @Sendable (ConfigSync, Void) async throws -> SyncCommandPayload
  ) throws {
    try run(options: options, input: {}, body)
  }

  /// The commands are synchronous; the shared backend is async so that Settings can run it off the
  /// main actor.
  private static func blockingAwait<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
    let box = SyncResultBox<T>()
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached {
      do { box.result = .success(try await operation()) } catch { box.result = .failure(error) }
      semaphore.signal()
    }
    semaphore.wait()
    return try box.result!.get()
  }
}

private final class SyncResultBox<T: Sendable>: @unchecked Sendable {
  var result: Result<T, Error>?
}
