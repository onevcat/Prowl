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
    let start = try XCTUnwrap(
      ProwlCommand.parseAsRoot([
        "mission", "start", "--adhoc", "--seat", "lead=A=B", "--seat", "dev=C", "--new-worktree", "/repo",
        "--branch", "x", "--brief", "-", "--protocol", "rules.md", "--name", "Work",
      ]) as? MissionCommand.Start)
    let input = try start.makeInput(currentDirectory: "/") { value, option in option + value }
    XCTAssertEqual(input.seats, [.init(name: "lead", profile: "A=B"), .init(name: "dev", profile: "C")])
    XCTAssertEqual([input.brief, input.protocolText, input.name], ["--brief-", "--protocolrules.md", "Work"])
    guard case .new(let place) = input.place else { return XCTFail("Expected a new worktree") }
    XCTAssertEqual([place.repository, place.branch], ["/repo", "x"])
    let assign = try XCTUnwrap(
      ProwlCommand.parseAsRoot(["mission", "assign", "dev", "--prompt", "-"]) as? MissionCommand.Assign)
    XCTAssertEqual(try assign.makeInput { _, _ in "Write" }, .init(target: "dev", prompt: "Write"))
    XCTAssertThrowsError(try assign.makeInput { _, _ in " " })
    let report = try XCTUnwrap(
      ProwlCommand.parseAsRoot([
        "mission", "report", "--kind", "result", "--task", "b1", "--assignment", "2", "--failed", "--summary", "-",
      ]) as? MissionCommand.Report)
    XCTAssertEqual(
      try report.makeInput { _, _ in "No" },
      .init(kind: .result, outcome: .failed, summary: "No", task: "b1", assignment: 2))
    let progress = try XCTUnwrap(
      ProwlCommand.parseAsRoot(["mission", "report", "--kind", "progress", "--summary", "-"]) as? MissionCommand.Report)
    XCTAssertThrowsError(try progress.makeInput { _, _ in "Half" })
    XCTAssertNotNil(try ProwlCommand.parseAsRoot(["mission", "card"]) as? MissionCommand.Card)
    for arguments in [
      ["start", "--seat", "lead=A"], ["start", "--adhoc", "--branch", "x"],
      ["start", "--adhoc", "--worktree", "a", "--new-worktree", "b"],
      ["start", "--adhoc", "--brief", "-", "--protocol", "-"], ["assign", "dev"], ["report", "--kind", "result"],
      ["log"], ["log", "m1", "--limit", "0"], ["log", "m1", "--after=-1"], ["status", "a", "b"],
    ] {
      XCTAssertThrowsError(try ProwlCommand.parseAsRoot(["mission"] + arguments))
    }
  }

  func testWireCommandsAndText() throws {
    for (input, name) in [
      (MissionInput.status(id: nil), "mission.status"), (.status(id: "m1"), "mission.status"),
      (.log(.init(id: "m1", after: 1, limit: 2)), "mission.log"), (.card, "mission.card"),
      (
        .start(
          .init(
            seats: [.init(name: "lead", profile: "A")], place: .new(.init(repository: "r")), brief: "b",
            protocolText: "p", name: "n")), "mission.start"
      ),
      (.assign(.init(target: "dev", mission: "m1", prompt: "p")), "mission.assign"),
      (.dismiss(.init(member: "dev-1", force: true)), "mission.dismiss"),
      (
        .report(.init(kind: .result, outcome: .failed, summary: "s", task: "t", assignment: 1)), "mission.report"
      ),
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
        brief b1: accepted, lead, assignment 2, submission 3
        task t1: pending, assignment 1
      """)
    XCTAssertTrue(
      OutputRenderer.missionStartText(.init(mission: mission(parent: nil), brief: "b1"))
        .hasSuffix("The lead has the brief b1. Its result comes to your inbox."))
    XCTAssertTrue(
      OutputRenderer.missionStartText(
        .init(mission: mission(parent: nil), brief: nil, warnings: [.init(code: "W", message: "slow\u{1b}")])
      ).hasSuffix("The lead waits for you. Type into its pane.\nWarning: slow\\u{1B}"))
    XCTAssertEqual(
      OutputRenderer.missionAssignText(assigned),
      "Started dev-1 with task t1\n  status: delivered\n  pane: \(assigned.target.pane.id)")
    XCTAssertTrue(OutputRenderer.missionReportText(reported).hasPrefix("Sent the result as submission 1 of the brief b1"))
    XCTAssertEqual(
      OutputRenderer.missionLogText(log),
      """
      8  2026-12-28T00:00:00.000Z  mission.started  app
      9  2026-12-28T00:00:00.000Z  task.read  lead  b1  app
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
    let started = MissionStartPayload(
      mission: mission(parent: nil), brief: "b1", warnings: [.init(code: "W", message: "w")])
    for text in [
      try encoded("mission.start", started),
      try encoded("mission.start", MissionStartPayload(mission: mission(parent: nil), brief: nil)),
      try encoded("mission.assign", assigned), try encoded("mission.assign", resumed),
      try encoded("mission.dismiss", dismissed), try encoded("mission.report", reported),
      try encoded("mission.card", MissionCardPayload(mission: "m1", member: "lead", text: "You are lead")),
    ] {
      XCTAssertTrue(try schema.validate(instance: text).isValid, text)
      let extra = text.replacingOccurrences(of: #""data":{"#, with: #""data":{"extra":1,"#)
      XCTAssertNotEqual(extra, text)
      XCTAssertFalse(try schema.validate(instance: extra).isValid)
    }
    let assignment = try encoded("mission.assign", assigned)
    let partial = assignment.replacingOccurrences(of: #""status":"delivered","#, with: "")
    XCTAssertNotEqual(partial, assignment)
    XCTAssertFalse(try schema.validate(instance: partial).isValid)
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
      ],
      tasks: [
        .init(id: "b1", brief: true, member: "lead", state: .completed, assignment: 2, submission: 3, decision: .accepted),
        .init(id: "t1", brief: false, member: nil, state: .pending, assignment: 1, submission: nil, decision: nil),
      ])
  }

  private let target = TabTarget(
    worktree: .init(id: "/w", name: "w", path: "/w", rootPath: "/w", kind: "git"),
    tab: .init(id: "T", title: "Tab", selected: true), pane: .init(id: "P", title: "Pane", cwd: "/w", focused: false))

  private var assigned: MissionAssignPayload {
    MissionAssignPayload(
      mission: "m1", member: "dev-1", started: true, target: target, task: .init(id: "t1", status: .delivered))
  }

  private var resumed: MissionAssignPayload {
    MissionAssignPayload(
      mission: "m1", member: "dev-1", session: .resumed, target: target, task: nil, continued: ["t1", "t2"])
  }

  func testAssignTakesASessionInsteadOfATask() throws {
    func input(_ arguments: String...) throws -> MissionAssignInput {
      let command = try MissionCommand.Assign.parse(["dev-1"] + arguments)
      return try command.makeInput { value, _ in value }
    }
    XCTAssertEqual(try input("--resume"), .init(target: "dev-1", session: .resume))
    XCTAssertEqual(try input("--new", "--prompt", "Go"), .init(target: "dev-1", prompt: "Go", session: .new))
    XCTAssertThrowsError(try input())
    XCTAssertThrowsError(try input("--new", "--resume"))
  }

  func testAssignTextSaysWhatHappenedToTheMember() {
    XCTAssertEqual(
      OutputRenderer.missionAssignText(assigned), "Started dev-1 with task t1\n  status: delivered\n  pane: P")
    XCTAssertEqual(OutputRenderer.missionAssignText(resumed), "Resumed dev-1\n  pane: P\n  open tasks: t1, t2")
    let renewed = MissionAssignPayload(
      mission: "m1", member: "dev-1", session: .new, target: target, task: .init(id: "t1", status: .delivered))
    XCTAssertEqual(
      OutputRenderer.missionAssignText(renewed),
      "dev-1 has a new session with task t1\n  status: delivered\n  pane: P")
  }

  func testDismissNamesWhatItEnded() throws {
    XCTAssertFalse(try MissionCommand.Dismiss.parse(["dev-1"]).force)
    XCTAssertTrue(try MissionCommand.Dismiss.parse(["dev-1", "--force"]).force)
    XCTAssertEqual(
      OutputRenderer.missionDismissText(dismissed),
      "Dismissed dev-1.\n  cancelled tasks: t1, t2\n  questions with no answer: q1\nWarning: w")
    XCTAssertEqual(
      OutputRenderer.missionDismissText(.init(mission: "m1", member: "dev-1", replayed: true)),
      "dev-1 was dismissed before.")
  }

  func testMoveTakesAPaneOrAMember() {
    func problem(_ destination: String) -> String? {
      TaskInput(action: .move, id: "t1", assignment: 1, destination: destination).validationErrorMessage
    }
    for name in ["p3", UUID().uuidString, "dev", "dev-1"] { XCTAssertNil(problem(name), name) }
    for name in ["", "Dev", "p0 x", "-1"] { XCTAssertNotNil(problem(name), name) }
    XCTAssertFalse(TaskInput.isMember("p3"))
  }

  private let dismissed = MissionDismissPayload(
    mission: "m1", member: "dev-1", cancelled: ["t1", "t2"], unanswered: ["q1"],
    warnings: [.init(code: "W", message: "w")])

  private let reported = MissionReportPayload(
    mission: "m1", kind: .result, task: "b1", assignment: 1, submission: 1, outcome: .succeeded, replayed: false)

  private let log = MissionLogPayload(
    id: "m1",
    events: [
      .init(sequence: 8, time: "2026-12-28T00:00:00.000Z", actor: "app", kind: "mission.started", member: nil),
      .init(sequence: 9, time: "2026-12-28T00:00:00.000Z", actor: "app", kind: "task.read", member: "lead", task: "b1"),
    ], next: 9)
}
