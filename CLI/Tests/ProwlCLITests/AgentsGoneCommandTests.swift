import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

@testable import prowl

/// `prowl agents --gone` and the `agent_id` of the roster (docs-ai 103 A6a).
final class AgentsGoneCommandTests: XCTestCase {
  func testHelpDescribesSuspendedProcessesAndTaskCounts() {
    let help = AgentsCommand.helpMessage().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    XCTAssertTrue(help.contains("suspended"))
    XCTAssertTrue(help.contains("PID"))
    XCTAssertTrue(help.contains("tasks given and held"))
  }

  func testGoneIsAFlagOfAgentsAndIsSentOnlyWhenSet() throws {
    XCTAssertTrue(try AgentsCommand.parse(["--gone", "--json"]).gone)
    XCTAssertFalse(try AgentsCommand.parse([]).gone)

    let roster = try JSONEncoder().encode(CommandEnvelope(output: .json, command: .agents(AgentsInput())))
    XCTAssertFalse(String(decoding: roster, as: UTF8.self).contains("gone"))
    let data = try JSONEncoder().encode(CommandEnvelope(output: .json, command: .agents(AgentsInput(gone: true))))
    let decoded = try JSONDecoder().decode(CommandEnvelope.self, from: data)
    XCTAssertEqual(decoded.command.name, "agents")
    guard case .agents(let input) = decoded.command else { return XCTFail("Expected an agents command") }
    XCTAssertEqual(input, AgentsInput(gone: true))
  }

  func testTextOutputGroupsGoneRecordsAndNamesTheResumeCommand() throws {
    XCTAssertEqual(OutputRenderer.goneAgentsText(AgentsGonePayload(count: 0, gone: []), all: false), "No gone agents.")
    let ids = (
      near: "B41B5FE2-AFCA-4948-BB47-505E5BA21F05", twin: "B41B5FE2-0FCA-4948-BB47-505E5BA21F05",
      closed: "20F89E79-68D5-47C5-A15B-233FDAC87E7B"
    )
    let gone = [
      gone(ids.closed, reason: "pane-closed", tasks: .init(given: 2, held: 1)),
      gone(ids.near, reason: "restart", tasks: .init()),
      gone(ids.twin, reason: "restart", changed: "2026-12-21T23:30:00Z", tasks: .init(held: 1)),
      gone("C1", runtime: "pi", reason: "restart"),
      gone("C2", session: nil, reason: "agent-exit"),
      gone("C3", profile: nil, reason: "agent-exit"),
    ]
    let now = try Date("2026-12-22T05:00:00Z", strategy: .iso8601)
    // At UTC+9, 23:30Z of the day before is already today.
    let tokyo = try XCTUnwrap(TimeZone(secondsFromGMT: 9 * 3_600))
    XCTAssertEqual(
      OutputRenderer.goneAgentsText(AgentsGonePayload(count: 6, gone: gone), all: true, now: now, timeZone: tokyo),
      """
      Stopped when Prowl quit
        Reviewer           claude  today 12:58  main
          prowl agents resume B41B5FE2-A
        Reviewer           claude  today 08:30  main  1 task held
          prowl agents resume B41B5FE2-0
        Reviewer           pi      today 12:58  main
          cannot be resumed: Prowl does not support it for pi

      Agent ended
        Reviewer           claude  today 12:58  main
          cannot be resumed: its session is unknown
        (deleted Profile)  claude  today 12:58  main
          cannot be resumed: its Profile was deleted

      Pane closed
        Reviewer           claude  today 12:58  main  2 tasks given, 1 task held
          prowl agents resume 20F89E79
      """)
    let later = try Date("2026-12-23T05:00:00Z", strategy: .iso8601)
    XCTAssertTrue(
      OutputRenderer.goneAgentsText(AgentsGonePayload(count: 1, gone: [record]), all: true, now: later, timeZone: tokyo)
        .contains("2026-12-22 12:58"))
  }

  func testTextOutputHidesClosedAndOldAgentsWithoutOpenTasks() throws {
    let now = try Date("2026-12-22T05:00:00Z", strategy: .iso8601)
    let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
    func text(_ gone: [AgentsGoneAgent], all: Bool = false) -> String {
      OutputRenderer.goneAgentsText(AgentsGonePayload(count: gone.count, gone: gone), all: all, now: now, timeZone: utc)
    }
    let quit = gone("AAAAAAAA-1", reason: "restart")
    // It is not listed, but the short ID of the listed agent must not match it.
    let closed = gone("AAAAAAAA-2", reason: "pane-closed", tasks: .init())
    let old = gone("CCCCCCCC-3", reason: "agent-exit", changed: "2026-12-15T04:59:59Z")
    let oldWithTask = gone(
      "DDDDDDDD-4", reason: "pane-closed", changed: "2026-11-01T00:00:00Z", tasks: .init(given: 1))
    XCTAssertEqual(
      text([quit, closed, old, oldWithTask]),
      """
      Stopped when Prowl quit
        Reviewer  claude  today 03:58  main
          prowl agents resume AAAAAAAA-1

      Pane closed
        Reviewer  claude  2026-11-01 00:00  main  1 task given
          prowl agents resume DDDDDDDD

      2 more agents with a closed pane, or stopped more than 7 days ago.
      To list all: prowl agents --gone --all
      """)
    XCTAssertEqual(
      text([closed]),
      """
      No agents were interrupted in the last 7 days.

      1 more agent with a closed pane, or stopped more than 7 days ago.
      To list all: prowl agents --gone --all
      """)
    XCTAssertTrue(text([quit, closed, old], all: true).contains("prowl agents resume CCCCCCCC"))
    XCTAssertFalse(text([quit, closed, old], all: true).contains("--all"))
  }

  func testAllNeedsGone() throws {
    XCTAssertTrue(try AgentsCommand.parse(["--gone", "--all"]).all)
    XCTAssertThrowsError(try AgentsCommand.parse(["--all"]))
  }

  private func gone(
    _ id: String, profile: String? = "Reviewer", runtime: String = "claude", session: String? = "S1", reason: String,
    changed: String = "2026-12-22T03:58:42Z", tasks: AgentTaskCounts? = nil
  ) -> AgentsGoneAgent {
    AgentsGoneAgent(
      agentID: id, profile: .init(id: "P1", name: profile), runtime: runtime, sessionID: session,
      worktree: .init(id: "/repo", path: "/repo", branch: "main"), lastPane: "pane", goneReason: reason,
      changed: changed, tasks: tasks)
  }

  func testOldPayloadsDoNotInventCountsOrProcesses() throws {
    let live = try JSONDecoder().decode(AgentsCommandPayload.self, from: Data(#"{"count":0,"agents":[]}"#.utf8))
    XCTAssertNil(live.suspended)
    XCTAssertEqual(OutputRenderer.renderAgents(live), "No agents found.")
    let old = try JSONDecoder().decode(AgentsGoneAgent.self, from: JSONEncoder().encode(deleted))
    XCTAssertNil(old.tasks)
  }

  func testStoppedProcessesHaveNoPaneAndExplainHowToResume() throws {
    let stopped = AgentsSuspendedAgent(
      agentID: "A1", profile: record.profile, runtime: record.runtime, worktree: record.worktree,
      pid: 123, tasks: .init(held: 1))
    let payload = AgentsCommandPayload(count: 0, agents: [], suspended: [stopped])
    let text = OutputRenderer.renderAgents(payload)
    XCTAssertTrue(text.contains("Suspended  Reviewer  claude  feature/a6a  pid=123  tasks: 0 given, 1 held  agent=A1"))
    XCTAssertTrue(text.contains("prowl agents resume A1"))
    XCTAssertTrue(text.contains("fg"))
    XCTAssertFalse(text.contains("No agents found."))
    let prefix = #"{"ok":true,"command":"agents","schema_version":"prowl.cli.agents.v1","data":"#
    let json = prefix + (try encoded(payload)) + "}"
    try assert(json, valid: true)
    try assert(json.replacingOccurrences(of: #""pid":123"#, with: #""pid":0"#), valid: false)
    try assert(json.replacingOccurrences(of: #""held":1"#, with: #""held":-1"#), valid: false)
    try assert(json.replacingOccurrences(of: #""given":0,"#, with: ""), valid: false)
  }

  func testSchemaAcceptsGoneRecordsAndTheRosterAgentID() throws {
    let gone = try encoded(AgentsGonePayload(count: 2, gone: [record, deleted]))
    XCTAssertTrue(gone.contains(#""session_id":null"#) && gone.contains(#""name":null"#))
    let success = #"{"ok":true,"command":"agents","schema_version":"prowl.cli.agents.v1","data":"# + gone + "}"
    try assert(success, valid: true)
    try assert(success.replacingOccurrences(of: #""pane-closed""#, with: #""closed""#), valid: false)
    try assert(success.replacingOccurrences(of: #""last_pane":"pane-1","#, with: ""), valid: false)

    let agent = AgentsCommandAgent(
      id: "pane", type: "claude", name: "Reviewer", status: .idle, rawState: "idle",
      lastChangedAt: "2026-12-22T00:00:00Z",
      project: .init(name: "Prowl", branch: "main", path: "/tmp/repo"),
      worktree: .init(id: "w", name: "main", path: "/tmp/repo", rootPath: "/tmp/repo", kind: "git"),
      tab: .init(id: "tab", title: "Terminal", selected: true),
      pane: .init(id: "pane", index: 1, title: "Claude", cwd: "/tmp/repo", focused: true))
    let none = try encoded(AgentsCommandPayload(count: 1, agents: [agent]))
    XCTAssertTrue(none.contains(#""agent_id":null"#))
    let roster = #"{"ok":true,"command":"agents","schema_version":"prowl.cli.agents.v1","data":"#
    try assert(roster + none + "}", valid: true)
    try assert(
      roster + none.replacingOccurrences(of: #""agent_id":null"#, with: #""agent_id":"A1""#) + "}", valid: true)
    try assert(roster + none.replacingOccurrences(of: #""agent_id":null"#, with: #""agent_id":7"#) + "}", valid: false)
  }

  private let record = AgentsGoneAgent(
    agentID: "A1", profile: .init(id: "P1", name: "Reviewer"), runtime: "claude", sessionID: "8d1f6936",
    worktree: .init(id: "/repo/a6a", path: "/repo/a6a", branch: "feature/a6a"), lastPane: "pane-1",
    goneReason: "pane-closed", changed: "2026-12-22T03:58:42Z", tasks: .init(given: 2))
  private let deleted = AgentsGoneAgent(
    agentID: "A2", profile: .init(id: "P2", name: nil), runtime: "codex", sessionID: nil,
    worktree: .init(id: "/repo", path: "/repo", branch: "main"), lastPane: "pane-2", goneReason: "restart",
    changed: "2026-12-22T03:00:00Z")

  private func encoded(_ value: some Encodable) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return String(decoding: try encoder.encode(value), as: UTF8.self)
  }

  private func assert(_ instance: String, valid: Bool, file: StaticString = #filePath, line: UInt = #line) throws {
    let schemaText = try XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8))
    let result = try Schema(instance: schemaText).validate(instance: instance)
    XCTAssertEqual(result.isValid, valid, "\(result.errors ?? [])", file: file, line: line)
  }
}
