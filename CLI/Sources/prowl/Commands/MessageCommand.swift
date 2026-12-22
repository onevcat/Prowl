import ArgumentParser
import Foundation
import ProwlCLIShared

/// `prowl message <pane> --text -`: give a running agent one line of information from another
/// agent. Experimental (docs-ai 103 A2).
struct MessageCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "message",
    abstract: "Send information to a running agent.",
    discussion: """
      For an agent with an inbox, Prowl stores the message and sends a line with the command \
      to read it. Without an inbox, the line contains the text with line breaks shown as ⏎. \
      The receipt names the mode (inbox or inline). Delivered means Enter was sent, not that \
      the agent read it. A blocked agent or a protected input box queues the line. Inline \
      messages expire when the agent exits or the app quits. Stored items survive, but a \
      resumed agent cannot access its former inbox yet. Limit: \(MessageInput.maximumCharacterCount) characters.
      """
  )

  @Argument(help: "Target agent pane handle (pN) or pane UUID from prowl agents.")
  var pane: String

  @Option(name: .long, help: "Message source; the only supported value is '-' for piped stdin.")
  var text: String

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    try CLIExecution.run(command: "message", output: options.outputMode, colorEnabled: options.colorEnabled) {
      let envelope = CommandEnvelope(output: options.outputMode, command: .message(try makeInput()))
      try CLIRunner.execute(envelope)
    }
  }

  func validate() throws {
    guard AgentsDispatchCommand.isExplicitPaneTarget(pane) else {
      throw ValidationError("message requires a pane handle (pN) or pane UUID.")
    }
    guard text == "-" else {
      throw ValidationError("--text accepts only '-' to read the message from stdin.")
    }
  }

  func makeInput(
    stdinIsTerminal: Bool = isatty(fileno(stdin)) != 0,
    readStdin: () throws -> Data? = { try FileHandle.standardInput.readToEnd() }
  ) throws -> MessageInput {
    guard !stdinIsTerminal else {
      throw ExitError(
        code: CLIErrorCode.invalidArgument,
        message: "--text - requires piped stdin; it cannot read from an interactive terminal."
      )
    }
    guard let data = try? readStdin(), let raw = String(data: data, encoding: .utf8) else {
      throw ExitError(code: CLIErrorCode.emptyInput, message: "Failed to read the message from stdin as UTF-8.")
    }
    // Heredocs end with a newline; it is not content.
    var body = raw
    while body.last?.isNewline == true { body.removeLast() }
    let input = MessageInput(pane: pane, text: body)
    if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      throw ExitError(code: CLIErrorCode.emptyInput, message: "The message is empty.")
    }
    if let message = input.validationErrorMessage {
      throw ExitError(code: CLIErrorCode.invalidArgument, message: message)
    }
    return input
  }
}
