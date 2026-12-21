import ArgumentParser
import ProwlCLIShared

struct TaskCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "task", abstract: "Read or answer work assigned to this pane.",
    subcommands: [Read.self, Done.self, Fail.self])

  struct Read: ParsableCommand {
    @Argument var id: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
      try TaskCommand.execute(TaskInput(action: .read, id: id), options: options)
    }
  }

  struct Answer: ParsableArguments {
    @Argument var id: String
    @Option var assignment: Int
    @Option var summary: String
    @OptionGroup var options: GlobalOptions

    func send(_ action: TaskInput.Action) throws {
      try TaskCommand.execute(
        TaskInput(action: action, id: id, assignment: assignment, summary: summary), options: options)
    }
  }

  struct Done: ParsableCommand {
    @OptionGroup var answer: Answer
    func run() throws { try answer.send(.done) }
  }

  struct Fail: ParsableCommand {
    @OptionGroup var answer: Answer
    func run() throws { try answer.send(.fail) }
  }

  private static func execute(_ input: TaskInput, options: GlobalOptions) throws {
    let command = Command.task(input)
    try CLIExecution.run(command: command.name, output: options.outputMode, colorEnabled: options.colorEnabled) {
      if let message = input.validationErrorMessage {
        throw ExitError(code: CLIErrorCode.invalidArgument, message: message)
      }
      try CLIRunner.execute(CommandEnvelope(output: options.outputMode, command: command))
    }
  }
}
