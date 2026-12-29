// ProwlCLI/Commands/WorktreeCommand.swift

import ArgumentParser
import Foundation
import ProwlCLIShared

struct WorktreeCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "worktree",
    abstract: "Manage the worktrees of a repository.",
    subcommands: [
      WorktreeCreateCommand.self,
      WorktreeArchiveCommand.self,
      WorktreeListCommand.self,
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
      repository: WorktreeCommand.reference(repository, currentDirectory: currentDirectory),
      branch: try required(branch, "--branch"),
      base: try required(base, "--base"),
      fetch: fetch
    )
  }

}

struct WorktreeArchiveCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "archive",
    abstract: "Archive a worktree in the background.",
    discussion: """
      The archive closes each terminal of the worktree and runs the archive script of the \
      repository. No alert opens. Without --force, the command archives nothing when a pane \
      of the worktree has an agent that works, a command that has reported progress for 10 \
      seconds or more, or recent input: the error is WORKTREE_PROTECTED and names the panes. \
      A command that reports no progress is not protected: the archive closes it. The \
      command has no time limit for the archive script. When you stop it, the archive \
      continues in the app.
      """
  )

  @Argument(help: "The worktree: its id, path or name. A remote folder is 'alias:/path'.")
  var worktree: String

  @Flag(
    name: .long,
    help: """
      Archive also when a pane of the worktree has work that Prowl protects. The panes \
      close, also your own pane when it is in the worktree. This flag cannot override an open Mission.
      """
  )
  var force = false

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    try CLIExecution.run(
      command: "worktree.archive", output: options.outputMode, colorEnabled: options.colorEnabled
    ) {
      let input = try makeInput()
      try CLIRunner.execute(CommandEnvelope(output: options.outputMode, command: .worktreeArchive(input)))
    }
  }

  func makeInput(
    currentDirectory: String = FileManager.default.currentDirectoryPath
  ) throws -> WorktreeArchiveInput {
    guard !worktree.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw ExitError(code: CLIErrorCode.invalidArgument, message: "The worktree must not be empty.")
    }
    return WorktreeArchiveInput(
      worktree: WorktreeCommand.reference(worktree, currentDirectory: currentDirectory), force: force)
  }
}

struct WorktreeListCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "list",
    abstract: "List the worktrees of a repository, also those without a pane.",
    discussion: """
      Without a repository, the command lists the worktrees of each loaded Git repository, \
      in the order of the sidebar. Plain folders and workspaces are not in the list. The \
      command reads the list that Prowl has loaded, and changes nothing. Prowl loads a \
      worktree that 'git worktree add' made outside Prowl about 2 seconds later for a \
      repository on this Mac. A remote repository updates when Prowl polls it, and not \
      while the app is inactive.
      """
  )

  @Argument(
    help: """
      The repository: its id, path or name, or the id, path or name of one of its worktrees. \
      A remote folder is 'alias:/path'. Omit to list each loaded Git repository.
      """
  )
  var repository: String?

  @Flag(name: .long, help: "List also the archived worktrees, after the other worktrees of each repository.")
  var includeArchived = false

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    try CLIExecution.run(
      command: "worktree.list", output: options.outputMode, colorEnabled: options.colorEnabled
    ) {
      let input = try makeInput()
      try CLIRunner.execute(CommandEnvelope(output: options.outputMode, command: .worktreeList(input)))
    }
  }

  func makeInput(
    currentDirectory: String = FileManager.default.currentDirectoryPath
  ) throws -> WorktreeListInput {
    guard let repository else { return WorktreeListInput(includeArchived: includeArchived) }
    guard !repository.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw ExitError(code: CLIErrorCode.invalidArgument, message: "The repository must not be empty.")
    }
    return WorktreeListInput(
      repository: WorktreeCommand.reference(repository, currentDirectory: currentDirectory),
      includeArchived: includeArchived)
  }
}

extension WorktreeCommand {
  /// Only the CLI knows the current directory, so it resolves `.` and `..`, as `create tab`
  /// does. Any other spelling stays as typed: it can be a name, or a path on a remote host.
  static func reference(_ value: String, currentDirectory: String) -> String {
    guard value == "." || value == ".." || value.hasPrefix("./") || value.hasPrefix("../") else { return value }
    return PathArgument.normalized(value, currentDirectory: currentDirectory)
  }
}
