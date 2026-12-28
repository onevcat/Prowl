import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

@testable import prowl

final class InboxCommandTests: XCTestCase {
  func testListAndReadAreDiscoverable() throws {
    XCTAssertTrue(ProwlCommand.helpMessage().contains("inbox"))
    let list = try XCTUnwrap(ProwlCommand.parseAsRoot(["inbox", "--json"]) as? InboxCommand)
    XCTAssertTrue(list.options.json)
    let read = try XCTUnwrap(ProwlCommand.parseAsRoot(["inbox", "read", "i1", "--json"]) as? InboxCommand.Read)
    XCTAssertEqual(read.id, "i1")
    XCTAssertTrue(read.options.json)
    XCTAssertThrowsError(try ProwlCommand.parseAsRoot(["inbox", "read"]))
    XCTAssertThrowsError(try ProwlCommand.parseAsRoot(["inbox", "--agent", "a"]))
    XCTAssertThrowsError(try ProwlCommand.parseAsRoot(["inbox", "read", "i1", "i2"]))
  }

  func testWithdrawnQuestionIsHistoricalEvenWhenTheOldPointerArrives() {
    var item = InboxItem(id: "q", kind: .question, sender: "peer", wake: true)
    item.question = QuestionReceipt(id: "q", state: .withdrawn)
    let read = OutputRenderer.inboxReadText(.init(item: item, body: "Where?"))
    XCTAssertTrue(read.contains("No reply needed"))
    XCTAssertFalse(read.contains("--reply"))
    XCTAssertTrue(read.contains("Where?"))
  }

  func testWireCommandsAndText() throws {
    for input in [InboxInput.list, .read("i1")] {
      let data = try JSONEncoder().encode(CommandEnvelope(output: .json, command: .inbox(input)))
      let command = try JSONDecoder().decode(CommandEnvelope.self, from: data).command
      XCTAssertEqual(command.name, input == .list ? "inbox" : "inbox.read")
      guard case .inbox(let result) = command else { return XCTFail("Expected an inbox command") }
      XCTAssertEqual(result, input)
    }
    var item = InboxItem(id: "i1", kind: .message, sender: "Reviewer", wake: true)
    XCTAssertEqual(OutputRenderer.inboxText(.init(items: [])), "No unread items.")
    XCTAssertEqual(OutputRenderer.inboxText(.init(items: [item])), "i1  message from Reviewer (queued)")
    item.state = .read
    XCTAssertEqual(
      OutputRenderer.inboxReadText(.init(item: item, body: "one\ntwo")), "i1  message from Reviewer\none\ntwo")
  }

  func testTextEscapesTerminalControlsButJSONPreservesThem() throws {
    let body = "hi\n\t猫\u{1b}[2J\r\u{7}\u{9b}x"
    let value = InboxReadPayload(item: .init(id: "i", kind: .message, sender: "s", wake: true), body: body)
    XCTAssertEqual(OutputRenderer.inboxReadText(value), "i  message from s\nhi\n\t猫\\u{1B}[2J\\u{D}\\u{7}\\u{9B}x")
    XCTAssertEqual(try JSONDecoder().decode(InboxReadPayload.self, from: JSONEncoder().encode(value)).body, body)
  }

  func testSchemaSeparatesBodiesFromListEntries() throws {
    let schemaText = try XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8))
    let schema = try Schema(instance: schemaText)
    var item = InboxItem(
      id: "i1", kind: .accepted, sender: "Prowl", wake: false, task: .init(id: "j1", assignment: 2, submission: 1))
    func encoded(_ command: String, _ payload: some Encodable) throws -> String {
      let response = CommandResponse(
        ok: true, command: command, schemaVersion: "prowl.cli.\(command).v1", data: try RawJSON(encoding: payload))
      return String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
    }
    var old = InboxItem(
      id: "old", kind: .submission, sender: "Worker", wake: true, task: .init(id: "j1", assignment: 1, submission: 1))
    old.historical = true
    XCTAssertTrue(try schema.validate(instance: encoded("inbox", InboxListPayload(items: [old]))).isValid)
    XCTAssertTrue(OutputRenderer.inboxText(.init(items: [old])).contains("historical"))
    let moved = InboxItem(
      id: "i2", kind: .moved, sender: "Prowl", wake: true, task: .init(id: "j2", assignment: 1, submission: nil))
    let beforeAnswer = try encoded("inbox", InboxListPayload(items: [moved]))
    XCTAssertTrue(try schema.validate(instance: beforeAnswer).isValid)
    XCTAssertFalse(
      try schema.validate(instance: beforeAnswer.replacingOccurrences(of: "moved", with: "submission")).isValid)
    var late = InboxItem(
      id: "i3", kind: .noAction, sender: "Prowl", wake: true, task: .init(id: "j1", assignment: 1, submission: nil))
    late.undecided = .init(id: "j2", assignment: 2, submission: 1)
    XCTAssertTrue(try schema.validate(instance: encoded("inbox", InboxListPayload(items: [late]))).isValid)
    late.undecided = .init(id: "j2", assignment: 2, submission: nil)
    XCTAssertFalse(try schema.validate(instance: encoded("inbox", InboxListPayload(items: [late]))).isValid)
    XCTAssertEqual(
      OutputRenderer.inboxReadText(.init(item: moved, body: "Stop.")),
      "i2  moved from Prowl\nTask j2, assignment 1\nStop.")
    let list = try encoded("inbox", InboxListPayload(items: [item]))
    XCTAssertTrue(try schema.validate(instance: list).isValid)
    XCTAssertFalse(try schema.validate(instance: list.replacingOccurrences(of: "queued", with: "bad")).isValid)
    XCTAssertFalse(
      try schema.validate(
        instance: list.replacingOccurrences(of: #""wake":false"#, with: #""wake":false,"body":"text""#)
      ).isValid)
    item.state = .read
    let read = try encoded("inbox.read", InboxReadPayload(item: item, body: "Accepted"))
    XCTAssertTrue(try schema.validate(instance: read).isValid)
    let alreadyRead = try encoded("inbox", InboxListPayload(items: [item]))
    XCTAssertFalse(try schema.validate(instance: alreadyRead).isValid)
    XCTAssertFalse(try schema.validate(instance: read.replacingOccurrences(of: "body", with: "text")).isValid)
  }
}
