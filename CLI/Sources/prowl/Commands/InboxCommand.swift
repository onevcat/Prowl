import ArgumentParser
import ProwlCLIShared

struct InboxCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "inbox", abstract: "List unread items for the calling agent.", subcommands: [Read.self])

  @OptionGroup var options: GlobalOptions

  func run() throws {
    try Self.execute(.list, options: options)
  }

  struct Read: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Read an inbox item and mark it read.")
    @Argument(help: "Item ID in this agent's inbox.") var id: String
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
