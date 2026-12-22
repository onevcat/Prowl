import ArgumentParser
import ProwlCLIShared

struct InboxCommand: ParsableCommand {
  // Keep this out of general help until the first producer ships.
  static let configuration = CommandConfiguration(
    commandName: "inbox", shouldDisplay: false, subcommands: [Read.self])

  @OptionGroup var options: GlobalOptions

  func run() throws {
    try Self.execute(.list, options: options)
  }

  struct Read: ParsableCommand {
    @Argument var id: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
      try InboxCommand.execute(.read(id), options: options)
    }
  }

  private static func execute(_ input: InboxInput, options: GlobalOptions) throws {
    let envelope = CommandEnvelope(output: options.outputMode, command: .inbox(input))
    try CLIExecution.run(command: envelope.command.name, output: options.outputMode, colorEnabled: options.colorEnabled) {
      try CLIRunner.execute(envelope)
    }
  }
}
