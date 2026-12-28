import ArgumentParser
import ProwlCLIShared

struct MissionCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "mission", abstract: "Show Missions (experimental, off by default).", shouldDisplay: false,
    subcommands: [Status.self, Log.self])

  struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Show the Missions that are not closed, with their members.")
    @Argument(help: "Show only this Mission, in any state.") var id: String?
    @OptionGroup var options: GlobalOptions

    func run() throws {
      try MissionCommand.execute(.status(id: id), options: options)
    }
  }

  struct Log: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Show the events of a Mission and its members.",
      discussion: "An event never contains the text of a message or a task.")
    @Argument(help: "Mission ID.") var id: String
    @Option(help: "Show the events after this sequence number.") var after = 0
    @Option(help: "Show at most this number of events (1-5000).") var limit = EventsExportInput.defaultLimit
    @OptionGroup var options: GlobalOptions

    private var input: MissionLogInput { MissionLogInput(id: id, after: after, limit: limit) }

    func validate() throws {
      guard input.isValid else {
        throw ValidationError("--after must not be negative and --limit must be from 1 to 5000.")
      }
    }

    func run() throws {
      try MissionCommand.execute(.log(input), options: options)
    }
  }

  private static func execute(_ input: MissionInput, options: GlobalOptions) throws {
    let envelope = CommandEnvelope(output: options.outputMode, command: .mission(input))
    try CLIExecution.run(command: envelope.command.name, output: options.outputMode, colorEnabled: options.colorEnabled) {
      try CLIRunner.execute(envelope)
    }
  }
}
