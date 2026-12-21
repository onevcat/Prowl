// ProwlCLI/Commands/ProfilesCommand.swift

import ArgumentParser
import Foundation
import ProwlCLIShared

struct ProfilesCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "profiles",
    abstract: "Inspect and change configured Agent Profiles.",
    subcommands: [
      ProfilesListCommand.self,
      ProfilesRuntimesCommand.self,
      ProfilesAddCommand.self,
      ProfilesUpdateCommand.self,
    ]
  )

  static func execute(_ command: Command, options: GlobalOptions) throws {
    try CLIExecution.run(command: command.name, output: options.outputMode, colorEnabled: options.colorEnabled) {
      try CLIRunner.execute(CommandEnvelope(output: options.outputMode, command: command))
    }
  }
}

struct ProfilesListCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "list",
    abstract: "List enabled and disabled Agent Profiles with runtime availability."
  )

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    try ProfilesCommand.execute(.profiles(ProfilesInput()), options: options)
  }
}

struct ProfilesRuntimesCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "runtimes",
    abstract: "List the agent runtimes with what a Profile of each can set."
  )

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    try ProfilesCommand.execute(.profilesRuntimes(ProfilesRuntimesInput()), options: options)
  }
}

/// The fields that `profiles add` and `profiles update` can set.
struct ProfileFieldOptions: ParsableArguments {
  @Option(name: .long, help: "Display name of the Profile.")
  var name: String?

  @Option(name: .long, help: "Model ID. An empty value means the default of the runtime.")
  var model: String?

  @Option(name: .customLong("reasoning-effort"), help: "Reasoning effort. An empty value means the default.")
  var reasoningEffort: String?

  @Option(name: .customLong("execution-mode"), help: "'standard' or 'unrestricted'.")
  var executionMode: String?

  @Option(
    name: .customLong("trust-project-folders"),
    help: ArgumentHelp(
      "'true' or 'false'. True: a launch in a Git repository or worktree of Prowl skips the folder trust prompt.",
      discussion: "Only for a runtime that 'profiles runtimes' lists with folder trust."
    )
  )
  var trustProjectFolders: Bool?

  @Flag(
    name: .customLong("confirm-unrestricted"),
    help: "Store the Profile also when it runs unrestricted (by its mode or by its Extra Arguments)."
  )
  var confirmUnrestricted = false
}

struct ProfilesAddCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "add",
    abstract: "Add an Agent Profile from fields, or as a duplicate of one."
  )

  @Option(name: .long, help: "Runtime ID from 'profiles runtimes'. Required without --duplicate-of.")
  var runtime: String?

  @Option(
    name: .customLong("duplicate-of"),
    help: "UUID of the Profile to copy. The copy keeps its other settings, except the Dedicated Home."
  )
  var duplicateOf: String?

  @Option(
    name: .customLong("source-revision"),
    help: "The 'revision' of the Profile to copy, from 'profiles list --json'. Required with --duplicate-of."
  )
  var sourceRevision: String?

  @Option(name: .long, help: "UUID of the new Profile. A repeat with the same UUID returns the stored Profile.")
  var id: String?

  @OptionGroup var fields: ProfileFieldOptions
  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    let options = options
    try CLIExecution.run(command: "profiles.add", output: options.outputMode, colorEnabled: options.colorEnabled) {
      let input = try makeInput()
      try CLIRunner.execute(CommandEnvelope(output: options.outputMode, command: .profilesAdd(input)))
    }
  }

  func makeInput(newID: () -> UUID = UUID.init) throws -> ProfilesAddInput {
    if duplicateOf == nil {
      guard runtime != nil, fields.name != nil else {
        throw ExitError(
          code: CLIErrorCode.invalidArgument,
          message: "Give --runtime and --name, or --duplicate-of with --source-revision."
        )
      }
      guard sourceRevision == nil else {
        throw ExitError(code: CLIErrorCode.invalidArgument, message: "--source-revision requires --duplicate-of.")
      }
    } else if sourceRevision == nil {
      throw ExitError(code: CLIErrorCode.invalidArgument, message: "--duplicate-of requires --source-revision.")
    }
    if let id, UUID(uuidString: id) == nil {
      throw ExitError(code: CLIErrorCode.invalidArgument, message: "--id must be a UUID.")
    }
    return ProfilesAddInput(
      id: id ?? newID().uuidString,
      name: fields.name,
      runtime: runtime,
      model: fields.model,
      reasoningEffort: fields.reasoningEffort,
      executionMode: fields.executionMode,
      trustProjectFolders: fields.trustProjectFolders,
      duplicateOf: duplicateOf,
      sourceRevision: sourceRevision,
      confirmUnrestricted: fields.confirmUnrestricted
    )
  }
}

struct ProfilesUpdateCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "update",
    abstract: "Change the given fields of one Agent Profile."
  )

  @Argument(help: "UUID of the Profile.")
  var id: String

  @Option(
    name: .customLong("base-revision"),
    help: "The 'revision' of the Profile from 'profiles list --json'. The change fails when the Profile changed since."
  )
  var baseRevision: String

  @OptionGroup var fields: ProfileFieldOptions
  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    let options = options
    try CLIExecution.run(command: "profiles.update", output: options.outputMode, colorEnabled: options.colorEnabled) {
      let input = try makeInput()
      try CLIRunner.execute(CommandEnvelope(output: options.outputMode, command: .profilesUpdate(input)))
    }
  }

  func makeInput() throws -> ProfilesUpdateInput {
    guard UUID(uuidString: id) != nil else {
      throw ExitError(code: CLIErrorCode.invalidArgument, message: "The Profile must be given as a UUID.")
    }
    guard
      fields.name != nil || fields.model != nil || fields.reasoningEffort != nil || fields.executionMode != nil
        || fields.trustProjectFolders != nil
    else {
      throw ExitError(
        code: CLIErrorCode.invalidArgument,
        message:
          "Give at least one of --name, --model, --reasoning-effort, --execution-mode and --trust-project-folders."
      )
    }
    return ProfilesUpdateInput(
      id: id,
      baseRevision: baseRevision,
      name: fields.name,
      model: fields.model,
      reasoningEffort: fields.reasoningEffort,
      executionMode: fields.executionMode,
      trustProjectFolders: fields.trustProjectFolders,
      confirmUnrestricted: fields.confirmUnrestricted
    )
  }
}
