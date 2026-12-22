import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

@testable import prowl

final class EventsCommandTests: XCTestCase {
  func testExportParsesItsRangeAndSaysThatItIsExperimental() throws {
    XCTAssertTrue(ProwlCommand.helpMessage().contains("coordination log (experimental)"))
    XCTAssertTrue(EventsCommand.Export.helpMessage().contains("(experimental)"))
    let plain = try XCTUnwrap(ProwlCommand.parseAsRoot(["events", "export", "--json"]) as? EventsCommand.Export)
    XCTAssertEqual([plain.after, plain.limit], [0, 1_000])
    let page = try XCTUnwrap(
      ProwlCommand.parseAsRoot(["events", "export", "--after", "7", "--limit", "5000"]) as? EventsCommand.Export)
    XCTAssertEqual([page.after, page.limit], [7, 5_000])
    for arguments in [["--after=-1"], ["--limit", "0"], ["--limit", "5001"], ["extra"]] {
      XCTAssertThrowsError(try ProwlCommand.parseAsRoot(["events", "export"] + arguments))
    }
  }

  func testWireCommandAndText() throws {
    let input = EventsExportInput(after: 7, limit: 2)
    let data = try JSONEncoder().encode(CommandEnvelope(output: .json, command: .eventsExport(input)))
    let command = try JSONDecoder().decode(CommandEnvelope.self, from: data).command
    XCTAssertEqual(command.name, "events.export")
    guard case .eventsExport(let result) = command else { return XCTFail("Expected an export") }
    XCTAssertEqual(result, input)

    XCTAssertEqual(OutputRenderer.eventsText(.init(events: [], commands: nil, next: nil)), "No events.")
    XCTAssertEqual(
      OutputRenderer.eventsText(.init(events: [event], commands: [try recorded()], next: 8)),
      """
      8  2026-12-22T00:00:00.000Z  dispatch.bound  d1  pane:p
      Recorded commands: 1 (use --json)
      More events: use --after 8
      """)
  }

  func testSchemaHasOptionalCommandsAndNoBodyInAnEvent() throws {
    let schema = try Schema(instance: XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8)))
    func encoded(_ payload: EventsExportPayload) throws -> String {
      let response = CommandResponse(
        ok: true, command: "events.export", schemaVersion: "prowl.cli.events.export.v1",
        data: try RawJSON(encoding: payload))
      return String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
    }
    let plain = try encoded(.init(events: [event], commands: nil, next: nil))
    XCTAssertTrue(try schema.validate(instance: plain).isValid)
    XCTAssertFalse(plain.contains("commands"))
    XCTAssertTrue(try schema.validate(instance: encoded(.init(events: [event], commands: [recorded()], next: 8))).isValid)
    let body = plain.replacingOccurrences(of: #""kind":"#, with: #""body":"text","kind":"#)
    XCTAssertNotEqual(body, plain)
    XCTAssertFalse(try schema.validate(instance: body).isValid)
  }

  private let event = CoordinationEvent(
    sequence: 8, time: "2026-12-22T00:00:00.000Z", actor: "pane:p", kind: "dispatch.bound", recordID: "d1")

  private func recorded() throws -> RecordedCommand {
    let response = CommandResponse(ok: true, command: "inbox", schemaVersion: "prowl.cli.inbox.v1")
    return RecordedCommand(
      caller: "pane:p", command: "inbox", input: try RawJSON(encoding: Command.inbox(.list)),
      response: try RawJSON(encoding: response), after: 7, through: 8)
  }
}
