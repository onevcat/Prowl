// ProwlCLI/Commands/WorktreeCommand.swift

import ArgumentParser
import Foundation
import ProwlCLIShared

struct WorktreeCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "worktree",
    abstract: "Manage the worktrees of a repository.",
    subcommands: [
      WorktreeCreateCommand.self
    ]
  )
}

struct WorktreeCreateCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "create",
    abstract: "Create a worktree in the background.",
    discussion: """
      The selection, the focus and the front window do not change. The copy rules, the \
      location and the setup script are those of a worktree that is created in the app. \
      The command returns after the first tab of the worktree exists, so give the 'id' of \
      the result to 'prowl create tab' for more tabs. The command has no time limit for the \
      creation. When you stop it, the creation continues in the app.
      """
  )

  @Argument(
    help: """
      The repository: its id, path or name, or the id, path or name of one of its worktrees. \
      A remote folder is 'alias:/path'.
      """
  )
  var repository: String

  @Option(name: .long, help: "The branch of the new worktree. Omit to let Prowl make a name.")
  var branch: String?

  @Option(
    name: .long,
    help: ArgumentHelp(
      "The ref that the branch starts at. Omit to use the base ref of the repository settings.",
      valueName: "ref"
    )
  )
  var base: String?

  @Flag(
    name: .long,
    help: "Fetch the remote of the base ref first. Omit to use the setting of the app."
  )
  var fetch = false

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    try CLIExecution.run(
      command: "worktree.create", output: options.outputMode, colorEnabled: options.colorEnabled
    ) {
      let input = try makeInput()
      try CLIRunner.execute(CommandEnvelope(output: options.outputMode, command: .worktreeCreate(input)))
    }
  }

  func makeInput(
    currentDirectory: String = FileManager.default.currentDirectoryPath
  ) throws -> WorktreeCreateInput {
    func required(_ value: String?, _ name: String) throws -> String? {
      guard let value else { return nil }
      guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw ExitError(code: CLIErrorCode.invalidArgument, message: "\(name) must not be empty.")
      }
      return value
    }
    guard let repository = try required(repository, "The repository") else {
      throw ExitError(code: CLIErrorCode.invalidArgument, message: "The repository must not be empty.")
    }
    return WorktreeCreateInput(
      repository: Self.repositoryReference(repository, currentDirectory: currentDirectory),
      branch: try required(branch, "--branch"),
      base: try required(base, "--base"),
      fetch: fetch
    )
  }

  /// Only the CLI knows the current directory, so it resolves `.` and `..`, as `create tab`
  /// does. Any other spelling stays as typed: it can be a name, or a path on a remote host.
  static func repositoryReference(_ value: String, currentDirectory: String) -> String {
    guard value == "." || value == ".." || value.hasPrefix("./") || value.hasPrefix("../") else { return value }
    return PathArgument.normalized(value, currentDirectory: currentDirectory)
  }
}
