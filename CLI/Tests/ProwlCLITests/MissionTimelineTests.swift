import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

@testable import prowl

final class MissionTimelineTests: XCTestCase {
  func testSelectorsAndBounds() throws {
    let base = ["mission", "timeline"]
    let byID = ["--coordinator", "id"]
    for options in [[], byID, ["--agent", "a", "--json"], ["--after", "1", "--limit", "5000"]] {
      XCTAssertNoThrow(try ProwlCommand.parseAsRoot(base + options))
    }
    for options in [
      byID + ["--agent", "a"], ["--after", "-1"], ["--limit", "0"], ["--limit", "5001"], ["--agent", ""],
    ] {
      XCTAssertThrowsError(try ProwlCommand.parseAsRoot(base + options))
    }
  }

  func testNegativeCursorAndLeadingBlankLines() {
    XCTAssertThrowsError(try ProwlCommand.parseAsRoot(["mission", "timeline", "--after", "-1"])) {
      XCTAssertTrue(ProwlCommand.message(for: $0).contains("--after must be a nonnegative integer"))
    }
    var event = MissionTimelinePayload.Event(sequence: 7, time: "now", kind: "dispatch.bound", actor: "person")
    event.taskID = "t"
    event.missionID = "m"
    event.text = "\n  \n  First\n\nSecond"
    let page = MissionTimelinePayload(coordinatorID: "c", events: [event], next: nil)
    XCTAssertEqual(OutputRenderer.timelineText(page), "7  now  dispatch.bound  m  task t  by person\n    First\n  \n  Second")
    XCTAssertEqual(page.events?.first?.text, event.text)
    event = .init(sequence: 8, time: "now", kind: "mission.started", actor: "person")
    event.missingBrief = true
    let old = MissionTimelinePayload(coordinatorID: "c", events: [event], next: nil)
    XCTAssertTrue(OutputRenderer.timelineText(old).hasSuffix("The brief is unavailable."))
  }

  func testTimelineHasTwoDistinctShapes() throws {
    let schema = try Schema(instance: XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8)))
    func accepts(_ data: String) throws -> Bool {
      let response = """
        {"ok":true,"command":"mission.timeline","schema_version":"prowl.cli.mission.timeline.v1","data":\(data)}
        """
      return try schema.validate(instance: response).isValid
    }
    let entry = #""coordinator_id":"c","sequence":1,"time":"now","last_event":"coordinator.created""#
    XCTAssertTrue(try accepts(#"{"coordinators":[{\#(entry),"request_preview":"Build the CLI"}]}"#))
    XCTAssertFalse(try accepts(#"{"coordinators":[{\#(entry)}]}"#))
    XCTAssertTrue(try accepts(#"{"coordinators":[]}"#))
    XCTAssertTrue(try accepts(#"{"coordinator_id":"c","events":[]}"#))
    XCTAssertFalse(try accepts(#"{"coordinators":[],"coordinator_id":"c","events":[]}"#))
    XCTAssertFalse(try accepts(#"{"coordinator_id":"c","events":[],"next":0}"#))
    XCTAssertFalse(try accepts(#"{"coordinator_id":"c","events":[{"text":"hello"}]}"#))
  }

  func testTimelineSeparatesSubjectActorAndDetails() {
    func line(_ event: MissionTimelinePayload.Event) -> String {
      OutputRenderer.timelineText(.init(coordinatorID: "c", events: [event], next: nil))
    }
    let subject = AgentIdentity(agentID: "agent-1", paneID: "pane-2", name: "Writer")
    var resumed = MissionTimelinePayload.Event(sequence: 1, time: "now", kind: "agent.resumed", actor: "pane:p1")
    resumed.agent = subject
    resumed.actorAgent = .init(paneID: "p1")
    XCTAssertEqual(line(resumed), "1  now  agent.resumed  agent agent-1 (Writer, pane pane-2)  by pane:p1")
    var change = MissionTimelinePayload.Event(sequence: 2, time: "now", kind: "mission.adopted", actor: "person")
    change.otherAgent = subject
    change.direction = "out"
    XCTAssertTrue(line(change).contains("handed to agent agent-1 (Writer, pane pane-2)  by person"))
    change.direction = "in"
    XCTAssertTrue(line(change).contains("taken over from agent agent-1"))
    var failed = MissionTimelinePayload.Event(sequence: 3, time: "now", kind: "mission.start_failed", actor: "pane:p1")
    failed.actorAgent = .init(agentID: "a1", paneID: "p1")
    failed.reason = "MISSION_FAILED"
    XCTAssertTrue(line(failed).hasSuffix("by pane:p1 (agent a1)  MISSION_FAILED"))
    var manual = MissionTimelinePayload.Event(sequence: 4, time: "now", kind: "coordinator.created", actor: "app")
    manual.noRequest = true
    XCTAssertTrue(line(manual).hasSuffix("by app\n  No request was submitted."))
    var launch = MissionTimelinePayload.Event(sequence: 5, time: "now", kind: "coordinator.start_failed", actor: "app")
    launch.reason = "Failure\nDetail"
    XCTAssertTrue(line(launch).hasSuffix("by app\n  Failure\n  Detail"))
  }
}
