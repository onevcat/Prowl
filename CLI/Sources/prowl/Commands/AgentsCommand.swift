// ProwlCLI/Commands/AgentsCommand.swift

import ArgumentParser
import ProwlCLIShared

struct AgentsCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "agents",
    abstract: "List or report agent state.",
    discussion: "List live agents. Separate rows show suspended local processes with their PID and task counts.",
    subcommands: [
      AgentsReadCommand.self,
      AgentsSignalCommand.self,
      AgentsHookCommand.self,
      AgentsDispatchCommand.self,
      AgentsDispatchCompleteCommand.self,
      AgentsDispatchAbandonCommand.self,
      AgentsWaitCommand.self,
      AgentsResumeCommand.self,
    ]
  )

  @OptionGroup var options: GlobalOptions

  @Flag(
    name: .long,
    help: "List gone Profile agents, newest first, with counts of tasks given and held.")
  var gone = false

  mutating func run() throws {
    let gone = gone
    try CLIExecution.run(command: "agents", output: options.outputMode, colorEnabled: options.colorEnabled) {
      let envelope = CommandEnvelope(
        output: options.outputMode,
        command: .agents(AgentsInput(gone: gone))
      )
      try CLIRunner.execute(envelope) { response in
        if gone { try Self.validateGoneResponse(response) }
      }
    }
  }

  /// An app from before A6a ignores `gone` and answers with the live roster in the same schema
  /// version, which must not pass for a list of gone records.
  static func validateGoneResponse(_ response: CommandResponse) throws {
    guard let data = response.data, (try? data.decode(as: AgentsGonePayload.self)) != nil else {
      throw ExitError(
        code: CLIErrorCode.agentsFailed,
        message: "The running Prowl app did not honor --gone. Update or restart Prowl, then retry."
      )
    }
  }
}
