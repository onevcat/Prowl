import ArgumentParser
import ProwlCLIShared

struct EventsCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "events", abstract: "Read the coordination log (experimental).", subcommands: [Export.self])

  struct Export: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Export the events of tasks, messages, inboxes and agents (experimental).",
      discussion: "The output can change. An event names a record and never contains the text of a message or a task.")

    @Option(help: "Export the events after this sequence number.") var after = 0
    @Option(help: "Export at most this number of events (1-5000).") var limit = EventsExportInput.defaultLimit
    @OptionGroup var options: GlobalOptions

    func validate() throws {
      guard EventsExportInput(after: after, limit: limit).isValid else {
        throw ValidationError("--after must not be negative and --limit must be from 1 to 5000.")
      }
    }

    func run() throws {
      let envelope = CommandEnvelope(
        output: options.outputMode, command: .eventsExport(EventsExportInput(after: after, limit: limit)))
      try CLIExecution.run(
        command: envelope.command.name, output: options.outputMode, colorEnabled: options.colorEnabled
      ) {
        try CLIRunner.execute(envelope)
      }
    }
  }
}
