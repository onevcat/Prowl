import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

@testable import prowl

final class MissionCommandTests: XCTestCase {
  func testCommandsParseAndStayOutOfTheRootHelp() throws {
    XCTAssertFalse(ProwlCommand.helpMessage().contains("mission"))
    let all = try XCTUnwrap(ProwlCommand.parseAsRoot(["mission", "status", "--json"]) as? MissionCommand.Status)
    XCTAssertNil(all.id)
    let one = try XCTUnwrap(ProwlCommand.parseAsRoot(["mission", "status", "m1"]) as? MissionCommand.Status)
    XCTAssertEqual(one.id, "m1")
    let log = try XCTUnwrap(
      ProwlCommand.parseAsRoot(["mission", "log", "m1", "--after", "7", "--limit", "5000"]) as? MissionCommand.Log)
    XCTAssertEqual([log.after, log.limit], [7, 5_000])
    for arguments in [["log"], ["log", "m1", "--limit", "0"], ["log", "m1", "--after=-1"], ["status", "a", "b"]] {
      XCTAssertThrowsError(try ProwlCommand.parseAsRoot(["mission"] + arguments))
    }
  }

  func testWireCommandsAndText() throws {
    for (input, name) in [
      (MissionInput.status(id: nil), "mission.status"), (.status(id: "m1"), "mission.status"),
      (.log(.init(id: "m1", after: 1, limit: 2)), "mission.log"),
    ] {
      let data = try JSONEncoder().encode(CommandEnvelope(output: .json, command: .mission(input)))
      let command = try JSONDecoder().decode(CommandEnvelope.self, from: data).command
      XCTAssertEqual(command.name, name)
      guard case .mission(let result) = command else { return XCTFail("Expected a mission command") }
      XCTAssertEqual(result, input)
    }
    XCTAssertEqual(OutputRenderer.missionStatusText(.init(missions: [])), "No open Missions.")
    XCTAssertEqual(
      OutputRenderer.missionStatusText(.init(missions: [mission(parent: "a9")])),
      """
      m1  Work\\u{1B} (running)
        worktree: /w (started on main)
        parent: agent a9
        seats: lead, dev
        lead: live, pane p1
        dev-1: starting
      """)
    XCTAssertEqual(
      OutputRenderer.missionLogText(log),
      """
      8  2026-12-28T00:00:00.000Z  mission.started  app
      9  2026-12-28T00:00:00.000Z  member.started  lead  app
      More events: use --after 9
      """)
    XCTAssertEqual(OutputRenderer.missionLogText(.init(id: "m1", events: [], next: nil)), "No events.")
  }

  func testSchemaAcceptsBothAnswersAndRefusesOthers() throws {
    let schema = try Schema(instance: XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8)))
    func encoded(_ command: String, _ payload: some Encodable) throws -> String {
      let response = CommandResponse(
        ok: true, command: command, schemaVersion: "prowl.cli.\(command).v1", data: try RawJSON(encoding: payload))
      return String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
    }
    for parent in ["a9", nil] {
      let status = try encoded("mission.status", MissionStatusPayload(missions: [mission(parent: parent)]))
      XCTAssertTrue(try schema.validate(instance: status).isValid)
      let wrong = status.replacingOccurrences(of: #""state":"running""#, with: #""state":"done""#)
      XCTAssertNotEqual(wrong, status)
      XCTAssertFalse(try schema.validate(instance: wrong).isValid)
    }
    let events = try encoded("mission.log", log)
    XCTAssertTrue(try schema.validate(instance: events).isValid)
    let body = events.replacingOccurrences(of: #""kind":"#, with: #""body":"text","kind":"#)
    XCTAssertFalse(try schema.validate(instance: body).isValid)
    let failure = CommandResponse(
      ok: false, command: "mission.status", schemaVersion: "prowl.cli.mission.status.v1",
      error: CommandError(code: CLIErrorCode.missionsDisabled, message: "off"))
    let text = String(decoding: try JSONEncoder().encode(failure), as: UTF8.self)
    XCTAssertTrue(try schema.validate(instance: text).isValid)
  }

  private func mission(parent: String?) -> MissionStatus {
    MissionStatus(
      id: "m1", name: "Work\u{1b}", state: .running, created: "2026-12-28T00:00:00.000Z",
      worktree: .init(id: "/w", path: "/w", root: "/w", branch: "main"), parent: .init(agentID: parent),
      seats: [.init(name: "lead", profileID: "x"), .init(name: "dev", profileID: "y")],
      members: [
        .init(name: "lead", seat: "lead", lead: true, state: .live, agentID: "a1", paneID: "p1"),
        .init(name: "dev-1", seat: "dev", lead: false, state: .starting, agentID: nil, paneID: nil),
      ])
  }

  private let log = MissionLogPayload(
    id: "m1",
    events: [
      .init(sequence: 8, time: "2026-12-28T00:00:00.000Z", actor: "app", kind: "mission.started", member: nil),
      .init(sequence: 9, time: "2026-12-28T00:00:00.000Z", actor: "app", kind: "member.started", member: "lead"),
    ], next: 9)
}
