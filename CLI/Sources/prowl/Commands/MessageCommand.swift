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
      Ask with message <pane> --ask [--task <id>] --text -. Both agents need inboxes.
      End your turn if you have nothing else to do. A reply or no answer wakes you.
      Forward a linked question to the task giver with message --forward <question-id>.
      Answer with message --reply <question-id> --text - or withdraw your own question
      with message --withdraw <question-id>. A reply wakes the original sender.

      For an agent with an inbox, Prowl stores the message and sends a line with the command \
      to read it. Without an inbox, the line contains the text with line breaks shown as ⏎. \
      The receipt names the mode (inbox or inline). Delivered means Enter was sent, not that \
      the agent read it. A blocked agent or a protected input box queues the line. Inline \
      messages expire when the agent exits or the app quits. A resumed agent regains its inbox \
      and receives pointers to unread messages. \
      After a resume or a session change, "Still open:" lists any questions to answer and \
      submissions to review. Limit: \(MessageInput.maximumCharacterCount) characters.
      """
  )

  @Argument(help: "Target agent pane handle (pN) or pane UUID from prowl agents.")
  var pane: String?

  @Option(name: .long, help: "Message source; the only supported value is '-' for piped stdin.")
  var text: String?

  @Flag(help: "Ask the target agent for an answer.")
  var ask = false

  @Option(help: "The task you hold or gave that this question concerns.")
  var task: String?

  @Option(help: "Answer a question by ID. The sender is resolved automatically.")
  var reply: String?

  @Option(help: "Withdraw your question by ID.")
  var withdraw: String?

  @Option(help: "Ask the task giver on behalf of the sender. You still owe the original reply.")
  var forward: String?

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    try CLIExecution.run(command: "message", output: options.outputMode, colorEnabled: options.colorEnabled) {
      let envelope = CommandEnvelope(output: options.outputMode, command: .message(try makeInput()))
      try CLIRunner.execute(envelope)
    }
  }

  func validate() throws {
    let actions = [ask, reply != nil, withdraw != nil, forward != nil].filter { $0 }.count
    guard actions <= 1, task == nil || ask else {
      throw ValidationError("Choose one action. Only --ask accepts --task.")
    }
    if let id = reply ?? withdraw ?? forward {
      guard pane == nil, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw ValidationError("Use a question ID without a target pane.")
      }
    } else if !AgentsDispatchCommand.isExplicitPaneTarget(pane ?? "") {
      throw ValidationError("message requires a pane handle (pN) or pane UUID.")
    }
    if withdraw != nil || forward != nil {
      guard text == nil else { throw ValidationError("Withdrawal and forwarding take no text.") }
    } else if text != "-" {
      throw ValidationError("Use --text - to read the message from stdin.")
    }
  }

  func makeInput(
    stdinIsTerminal: Bool = isatty(fileno(stdin)) != 0,
    readStdin: () throws -> Data? = { try FileHandle.standardInput.readToEnd() }
  ) throws -> MessageInput {
    if let forward { return MessageInput(question: .forward(id: forward)) }
    if let withdraw { return MessageInput(question: .withdraw(id: withdraw)) }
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
    let input: MessageInput
    if let reply {
      input = MessageInput(question: .reply(id: reply), text: body)
    } else if let pane {
      input =
        ask ? MessageInput(question: .ask(pane: pane, task: task), text: body) : MessageInput(pane: pane, text: body)
    } else {
      throw ValidationError("Expected a target pane.")
    }
    if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      throw ExitError(code: CLIErrorCode.emptyInput, message: "The message is empty.")
    }
    if let message = input.validationErrorMessage {
      throw ExitError(code: CLIErrorCode.invalidArgument, message: message)
    }
    return input
  }
}
