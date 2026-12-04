// ProwlCLI/Commands/ProjectsCommand.swift

import ArgumentParser
import Foundation
import ProwlCLIShared

struct ProjectsCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "projects",
    abstract: "Find folders to add as projects, and add them.",
    discussion: """
      Prowl does not read inside a location that macOS protects (Desktop, Documents, Downloads, \
      Library with iCloud Drive, and volumes), except inside a project that Prowl already has. \
      For such a folder the error is FOLDER_NEEDS_MAC: add the folder in Prowl on the Mac once.
      """,
    subcommands: [
      ProjectsSuggestCommand.self,
      ProjectsResolveCommand.self,
      ProjectsAddCommand.self,
    ]
  )

  static func execute(_ command: Command, options: GlobalOptions) throws {
    try CLIExecution.run(command: command.name, output: options.outputMode, colorEnabled: options.colorEnabled) {
      try CLIRunner.execute(CommandEnvelope(output: options.outputMode, command: command))
    }
  }
}

struct ProjectsSuggestCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "suggest",
    abstract: "List Git repositories next to your projects that are not projects yet, newest first."
  )

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    try ProjectsCommand.execute(.projectsSuggest(ProjectsSuggestInput()), options: options)
  }
}

struct ProjectsResolveCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "resolve",
    abstract: "Show the project that a folder makes, without a change.",
    discussion: """
      A folder inside a Git repository makes a project at the repository root. Give the \
      'root' of the result to 'projects add --expected-root'.
      """
  )

  @Argument(help: "The folder. A relative path starts at the current directory.")
  var path: String

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    try ProjectsCommand.execute(.projectsResolve(makeInput()), options: options)
  }

  func makeInput(currentDirectory: String = FileManager.default.currentDirectoryPath) -> ProjectsResolveInput {
    ProjectsResolveInput(path: PathArgument.normalized(path, currentDirectory: currentDirectory))
  }
}

struct ProjectsAddCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "add",
    abstract: "Add a folder as a project in the background.",
    discussion: """
      The selection, the focus and the front window do not change. A repeat for a folder that \
      is already a project returns that project.
      """
  )

  @Argument(help: "The folder. A relative path starts at the current directory.")
  var path: String

  @Option(
    name: .customLong("expected-root"),
    help: ArgumentHelp(
      "The 'root' from 'projects resolve'. When the folder makes another root now, nothing is added.",
      valueName: "root"
    )
  )
  var expectedRoot: String?

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    try ProjectsCommand.execute(.projectsAdd(makeInput()), options: options)
  }

  func makeInput(currentDirectory: String = FileManager.default.currentDirectoryPath) -> ProjectsAddInput {
    ProjectsAddInput(
      path: PathArgument.normalized(path, currentDirectory: currentDirectory),
      expectedRoot: expectedRoot.map { PathArgument.normalized($0, currentDirectory: currentDirectory) }
    )
  }
}
