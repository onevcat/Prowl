import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

@testable import prowl

final class MessageCommandTests: XCTestCase {
  func testHelpExplainsRecovery() {
    let help = MessageCommand.helpMessage().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    XCTAssertTrue(help.contains("resumed agent regains its inbox"), help)
    XCTAssertTrue(help.contains("Still open:"), help)
    XCTAssertTrue(help.contains("questions to answer and submissions to review"), help)
  }

  func testQuestionsUseOneActionAndOnlyReadTextWhenNeeded() throws {
    _ = try MessageCommand.parse(["p3", "--ask", "--task", "job", "--text", "-"])
    _ = try MessageCommand.parse(["--reply", "q", "--text", "-"])
    let forward = try MessageCommand.parse(["--forward", "q"])
    let input = try forward.makeInput(stdinIsTerminal: true) {
      XCTFail("Forward must not read stdin")
      return nil
    }
    XCTAssertEqual(input, MessageInput(question: .forward(id: "q")))
    let withdrawal = try MessageCommand.parse(["--withdraw", "q"])
    _ = try withdrawal.makeInput(
      stdinIsTerminal: true,
      readStdin: {
        XCTFail("Unexpected stdin")
        return nil
      })
    for args in [
      ["--forward", "q", "--text", "-"], ["--forward", "q", "--reply", "q"],
      ["--forward", ""], ["p1", "--forward", "q"], ["--forward", "q", "--task", "j"],
      ["--ask", "--text", "-"], ["p1", "--reply", "q", "--text", "-"], ["--reply", "q", "--withdraw", "q"],
      ["p1", "--task", "job", "--text", "-"], ["--withdraw", "q", "--text", "-"],
    ] {
      XCTAssertThrowsError(try MessageCommand.parse(args))
    }
  }

  func testMessageReadsStdinAndKeepsInnerLineBreaks() throws {
    let command = try MessageCommand.parse(["p3", "--text", "-", "--json"])
    let input = try command.makeInput(stdinIsTerminal: false, readStdin: { Data("CI is green.\nMerge when ready.\n\n".utf8) })
    XCTAssertEqual(input, MessageInput(pane: "p3", text: "CI is green.\nMerge when ready."))
    XCTAssertTrue(command.options.json)
    XCTAssertEqual(
      try MessageCommand.parse(["6E1A2A10-D99F-4E3F-920C-D93AA3C05764", "--text", "-"]).pane,
      "6E1A2A10-D99F-4E3F-920C-D93AA3C05764")
  }

  func testMessageRequiresExplicitPaneStdinAndBoundedControlFreeText() throws {
    XCTAssertThrowsError(try MessageCommand.parse(["main", "--text", "-"]))
    XCTAssertThrowsError(try MessageCommand.parse(["p3"]))
    XCTAssertThrowsError(try MessageCommand.parse(["p3", "--text", "inline"]))

    let command = try MessageCommand.parse(["p3", "--text", "-"])
    func code(_ data: Data, terminal: Bool = false) -> String? {
      do {
        _ = try command.makeInput(stdinIsTerminal: terminal, readStdin: { data })
        return nil
      } catch {
        return (error as? ExitError)?.code
      }
    }
    XCTAssertEqual(code(Data("hi".utf8), terminal: true), CLIErrorCode.invalidArgument)
    XCTAssertEqual(code(Data(" \n\n".utf8)), CLIErrorCode.emptyInput)
    XCTAssertEqual(code(Data("clear\u{1b}[2J".utf8)), CLIErrorCode.invalidArgument)
    XCTAssertEqual(code(Data([0xFF, 0xFE])), CLIErrorCode.emptyInput)
    let long = String(repeating: "x", count: MessageInput.maximumCharacterCount + 1)
    XCTAssertEqual(code(Data(long.utf8)), CLIErrorCode.invalidArgument)
  }

  func testQuestionReceiptsAndReplyHint() throws {
    let input = MessageInput(question: .ask(pane: "p2", task: "job"), text: "Which?")
    XCTAssertEqual(try JSONDecoder().decode(MessageInput.self, from: JSONEncoder().encode(input)), input)
    let receipt =
      #"{"ok":true,"command":"message","schema_version":"prowl.cli.message.v1","data":{"id":"q","state":"open"}}"#
    try assert(receipt, valid: true)
    try assert(receipt.replacingOccurrences(of: "open", with: "read"), valid: false)
    try assert(receipt.replacingOccurrences(of: #""open""#, with: #""no_answer","sent_as_message":true"#), valid: true)
    XCTAssertTrue(OutputRenderer.questionText(.init(id: "q", state: .open)).contains("End your turn"))
    XCTAssertTrue(OutputRenderer.questionText(.init(id: "q", state: .withdrawn, sentAsMessage: true)).contains("plain message"))
    XCTAssertFalse(OutputRenderer.questionText(.init(id: "q", state: .withdrawn)).contains("plain message"))
    var item = InboxItem(id: "q", kind: .question, sender: "Sender", wake: true)
    item.question = QuestionReceipt(id: "q", state: .open)
    XCTAssertTrue(OutputRenderer.inboxReadText(.init(item: item, body: "Which?")).contains("--reply q --text -"))
    item.question = QuestionReceipt(id: "q", state: .withdrawn)
    let text = OutputRenderer.inboxReadText(.init(item: item, body: "Which?"))
    XCTAssertTrue(text.contains("Question q (withdrawn)"))
    XCTAssertFalse(text.contains("--reply"))
  }

  func testMessageWireModelRoundTrips() throws {
    let input = MessageInput(pane: "p3", text: "one\ntwo")
    let data = try JSONEncoder().encode(CommandEnvelope(output: .json, command: .message(input)))
    let decoded = try JSONDecoder().decode(CommandEnvelope.self, from: data)
    XCTAssertEqual(decoded.command.name, "message")
    guard case .message(let actual) = decoded.command else { return XCTFail("Expected a message command") }
    XCTAssertEqual(actual, input)
  }

  func testTextOutputNamesTheStatusAndTheSender() {
    let payload = MessageCommandPayload(status: .queued, messageID: "m1", target: target, sender: "Reviewer (p2)")
    XCTAssertEqual(
      OutputRenderer.messageText(payload), "Queued message m1\n  delivery mode: inline\n  pane: pane\n  sender: Reviewer (p2)")
  }

  func testSchemaAcceptsMessageReceiptsAndRejectsUnknownStatus() throws {
    let encoded = try XCTUnwrap(
      String(
        data: JSONEncoder().encode(
          MessageCommandPayload(status: .delivered, messageID: "m1", target: target, sender: "outside Prowl")),
        encoding: .utf8))
    XCTAssertTrue(encoded.contains(#""delivery_mode":"inline""#))
    let success = #"{"ok":true,"command":"message","schema_version":"prowl.cli.message.v1","data":"# + encoded + "}"
    try assert(success, valid: true)
    try assert(success.replacingOccurrences(of: #""delivered""#, with: #""queued""#), valid: true)
    try assert(success.replacingOccurrences(of: #""delivered""#, with: #""sent""#), valid: false)
    try assert(
      #"{"ok":false,"command":"message","schema_version":"prowl.cli.message.v1","error":{"code":"MESSAGE_QUEUE_FULL","message":"Full."}}"#,
      valid: true)
  }

  private let target = TabTarget(
    worktree: .init(id: "wt", name: "main", path: "/Projects/Prowl", rootPath: "/Projects/Prowl", kind: "git"),
    tab: .init(id: "tab", title: "Tab", selected: true),
    pane: .init(id: "pane", title: "Pane", cwd: "/Projects/Prowl", focused: true))

  private func assert(_ instance: String, valid: Bool, file: StaticString = #filePath, line: UInt = #line) throws {
    let schemaText = try XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8))
    let result = try Schema(instance: schemaText).validate(instance: instance)
    XCTAssertEqual(result.isValid, valid, "\(result.errors ?? [])", file: file, line: line)
  }
}
