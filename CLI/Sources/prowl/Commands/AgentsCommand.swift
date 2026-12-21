// ProwlCLI/Commands/AgentsCommand.swift

import ArgumentParser
import ProwlCLIShared

struct AgentsCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "agents",
    abstract: "List or report agent state.",
    subcommands: [
      AgentsReadCommand.self,
      AgentsSignalCommand.self,
      AgentsHookCommand.self,
      AgentsDispatchCommand.self,
      AgentsDispatchCompleteCommand.self,
      AgentsDispatchAbandonCommand.self,
      AgentsWaitCommand.self,
    ]
  )

  @OptionGroup var options: GlobalOptions

  @Flag(
    name: .long,
    help: "List the agents that Prowl started from a Profile and that are gone, newest first.")
  var gone = false

  mutating func run() throws {
    try CLIExecution.run(command: "agents", output: options.outputMode, colorEnabled: options.colorEnabled) {
      let envelope = CommandEnvelope(
        output: options.outputMode,
        command: .agents(AgentsInput(gone: gone))
      )
      try CLIRunner.execute(envelope)
    }
  }
}
