import ArgumentParser
import Foundation
import ProwlCLIShared

struct TaskCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "task", abstract: "Read, answer or adjudicate a task.",
    subcommands: [Read.self, Done.self, Fail.self, Accept.self, Return.self, Cancel.self, Move.self, Gate.self])

  struct Read: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Inspect the current assignment, submission and decision.")

    @Argument var id: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
      try TaskCommand.execute(TaskInput(action: .read, id: id), options: options)
    }
  }

  struct Answer: ParsableArguments {
    @Argument var id: String
    @Option(help: "Current assignment number from task read.") var assignment: Int
    @Option(help: "A summary of the work or failure for the giver.") var summary: String
    @OptionGroup var options: GlobalOptions

    func send(_ action: TaskInput.Action) throws {
      try TaskCommand.execute(
        TaskInput(action: action, id: id, assignment: assignment, summary: summary), options: options)
    }
  }

  struct Done: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Report success for the giver to review.")

    @OptionGroup var answer: Answer
    func run() throws { try answer.send(.done) }
  }

  struct Fail: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Report failure for the giver to review.")

    @OptionGroup var answer: Answer
    func run() throws { try answer.send(.fail) }
  }

  struct Version: ParsableArguments {
    @Argument var id: String
    @Option(help: "Current assignment number from task read.") var assignment: Int
    @OptionGroup var options: GlobalOptions

    @Option(help: "Current gate attempt. Required only on gated submissions.") var attempt: Int?

    func send(_ action: TaskInput.Action, submission: Int?) throws {
      try TaskCommand.execute(
        TaskInput(action: action, id: id, assignment: assignment, submission: submission, attempt: attempt), options: options)
    }
  }

  struct Gate: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Retry or cancel the current submit gate.")

    @OptionGroup var version: Version
    @Option(help: "Submission number from task read.") var submission: Int
    @Flag(help: "Run the gate again.") var retry = false
    @Flag(help: "Stop this gate without deciding the task.") var cancel = false

    func validate() throws {
      guard version.attempt != nil else { throw ValidationError("Supply --attempt from task read.") }
    }

    func run() throws {
      try TaskCommand.execute(
        TaskInput(
          action: .gate, id: version.id, assignment: version.assignment, submission: submission,
          gate: retry == cancel ? nil : (retry ? .retry : .cancel), attempt: version.attempt),
        options: version.options)
    }
  }

  struct Accept: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Accept a successful submission as the giver.")

    @OptionGroup var version: Version
    @Option(help: "Current submission number from task read.") var submission: Int
    @Option(help: "Why you accept without a verified clean verdict. Use '-' to read a reason from stdin.") var reason: String?
    @Flag(help: "The person accepted the result in this pane. Only for the lead of a Mission.") var fromPerson = false

    func run() throws {
      let options = version.options
      try CLIExecution.run(command: "task.accept", output: options.outputMode, colorEnabled: options.colorEnabled) {
        let text = reason == "-" ? try TaskCommand.pipedReason() : reason
        let input = TaskInput(
          action: .accept, id: version.id, assignment: version.assignment, submission: submission,
          reason: text, attempt: version.attempt, fromPerson: fromPerson ? true : nil)
        if let message = input.validationErrorMessage {
          throw ExitError(code: CLIErrorCode.invalidArgument, message: message)
        }
        try CLIRunner.execute(CommandEnvelope(output: options.outputMode, command: .task(input)))
      }
    }
  }

  struct Cancel: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Stop a task without accepting its result.")

    @OptionGroup var version: Version
    @Option(help: "Current submission number, required when a submission exists.") var submission: Int?
    func run() throws { try version.send(.cancel, submission: submission) }
  }

  struct Move: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Reassign a task to another live agent.")

    @OptionGroup var version: Version
    @Option(help: "Current submission number, required when a submission exists.") var submission: Int?
    @Option(help: "A different live agent pane (pN or UUID), or a seat or member of the Mission of the task.") var to: String

    func run() throws {
      try TaskCommand.execute(
        TaskInput(action: .move, id: version.id, assignment: version.assignment, submission: submission, destination: to, attempt: version.attempt),
        options: version.options)
    }
  }

  struct Return: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Send a submission back to its holder for changes.")

    @OptionGroup var version: Version
    @Option(help: "Current submission number from task read.") var submission: Int
    @Option(help: "Use '-' for a UTF-8 reason on stdin.") var reason: String
    @Flag(help: "The person asked for the changes in this pane. Only for the lead of a Mission.") var fromPerson = false

    func run() throws {
      let options = version.options
      try CLIExecution.run(command: "task.return", output: options.outputMode, colorEnabled: options.colorEnabled) {
        let input = try makeInput()
        try CLIRunner.execute(CommandEnvelope(output: options.outputMode, command: .task(input)))
      }
    }

    func makeInput(
      terminal: Bool = isatty(fileno(stdin)) != 0,
      read: () throws -> Data? = { try FileHandle.standardInput.readToEnd() }
    ) throws -> TaskInput {
      guard reason == "-" else {
        throw ExitError(code: CLIErrorCode.invalidArgument, message: "Use --reason - with piped UTF-8 input.")
      }
      let text = try TaskCommand.pipedReason(terminal: terminal, read: read)
      let input = TaskInput(
        action: .return, id: version.id, assignment: version.assignment, submission: submission, reason: text,
        attempt: version.attempt, fromPerson: fromPerson ? true : nil)
      if let message = input.validationErrorMessage {
        throw ExitError(code: CLIErrorCode.invalidArgument, message: message)
      }
      return input
    }
  }

  private static func pipedReason(
    terminal: Bool = isatty(fileno(stdin)) != 0,
    read: () throws -> Data? = { try FileHandle.standardInput.readToEnd() }
  ) throws -> String {
    guard !terminal else {
      throw ExitError(code: CLIErrorCode.invalidArgument, message: "Use --reason - with piped UTF-8 input.")
    }
    let data = try read() ?? Data()
    guard var text = String(data: data, encoding: .utf8) else {
      throw ExitError(code: CLIErrorCode.invalidArgument, message: "The piped reason must be UTF-8 text.")
    }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw ExitError(code: CLIErrorCode.invalidArgument, message: "The piped reason is empty. Supply a nonempty reason.")
    }
    while text.last?.isNewline == true { text.removeLast() }
    return text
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
