import ArgumentParser
import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

@testable import prowl

/// `prowl agents resume <agent-id>` (docs-ai 103 A6a).
final class AgentsResumeCommandTests: XCTestCase {
  func testHelpExplainsRecovery() {
    let help = AgentsResumeCommand.helpMessage().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    XCTAssertTrue(help.contains("dispatch_ids lists only dispatches held by this agent"), help)
    XCTAssertTrue(help.contains("giver permissions"), help)
    XCTAssertTrue(help.contains("Still open:"), help)
    XCTAssertTrue(help.contains("questions to answer and submissions to review"), help)
  }

  func testResumeIsASubcommandOfAgentsWithATimeout() throws {
    let parsed = try XCTUnwrap(try AgentsCommand.parseAsRoot(["resume", "A1", "--json"]) as? AgentsResumeCommand)
    XCTAssertEqual(parsed.agentID, "A1")
    XCTAssertEqual(parsed.timeoutSeconds, AgentsResumeInput.defaultTimeoutSeconds)
    XCTAssertEqual(try AgentsResumeCommand.parse(["A1", "--timeout", "90"]).timeoutSeconds, 90)
    XCTAssertThrowsError(try AgentsResumeCommand.parse(["A1", "--timeout", "0"]))
    XCTAssertThrowsError(try AgentsResumeCommand.parse(["A1", "--timeout", "301"]))
    XCTAssertThrowsError(try AgentsResumeCommand.parse([" "]))
    XCTAssertThrowsError(try AgentsResumeCommand.parse([]))
  }

  func testWireModelRoundTrips() throws {
    let data = try JSONEncoder().encode(
      CommandEnvelope(output: .json, command: .agentsResume(AgentsResumeInput(agentID: "A1", timeoutSeconds: 45))))
    let text = String(decoding: data, as: UTF8.self)
    XCTAssertTrue(text.contains(#""agent_id":"A1""#) && text.contains(#""timeout_seconds":45"#), text)
    let decoded = try JSONDecoder().decode(CommandEnvelope.self, from: data)
    XCTAssertEqual(decoded.command.name, "agents.resume")
    guard case .agentsResume(let input) = decoded.command else { return XCTFail("Expected agents.resume") }
    XCTAssertEqual(input, AgentsResumeInput(agentID: "A1", timeoutSeconds: 45))
  }

  func testTextOutputNamesTheRecordThePaneAndTheCurrentSettings() {
    XCTAssertEqual(
      OutputRenderer.resumeText(payload),
      """
      Resumed agent A1 in p7 (6E1A2A10-D99F-4E3F-920C-D93AA3C05764)
        runtime: claude  session=8d1f6936
        profile: Reviewer (current settings)
        resumed dispatches: D1, D2
      """)
    let refused = CommandError(
      code: CLIErrorCode.agentResumeRefused, message: "Another call resumes this agent now.",
      details: try? RawJSON(encoding: AgentsResumeErrorDetails(reason: "resuming")))
    XCTAssertEqual(
      OutputRenderer.errorText(refused, command: "agents.resume"),
      "error [AGENT_RESUME_REFUSED]: Another call resumes this agent now.\n  reason: resuming")
    let failed = CommandError(
      code: CLIErrorCode.agentResumeFailed, message: "Timed out.",
      details: try? RawJSON(
        encoding: AgentsResumeErrorDetails(pane: .init(id: "P", handle: nil), cause: "timeout")))
    XCTAssertEqual(
      OutputRenderer.errorText(failed, command: "agents.resume"),
      "error [AGENT_RESUME_FAILED]: Timed out.\n  cause: timeout\n  pane: P")
    let notMoved = CommandError(
      code: CLIErrorCode.agentResumeFailed, message: "Not moved.",
      details: try? RawJSON(
        encoding: AgentsResumeErrorDetails(
          pane: .init(id: "P", handle: nil), cause: "dispatches-not-moved", dispatchIDs: ["d1", "d2"])))
    XCTAssertEqual(
      OutputRenderer.errorText(notMoved, command: "agents.resume"),
      "error [AGENT_RESUME_FAILED]: Not moved.\n  cause: dispatches-not-moved\n  pane: P\n"
        + "  dispatches not moved: d1, d2")
  }

  func testSchemaAcceptsTheResultAndTheRefusalAndFailureDetails() throws {
    let data = try encoded(payload)
    XCTAssertTrue(data.contains(#""settings":"current""#))
    let success = #"{"ok":true,"command":"agents.resume","schema_version":"prowl.cli.agents.resume.v1","data":"#
    try assert(success + data + "}", valid: true)
    let legacy = data.replacingOccurrences(of: #""dispatch_ids":["D1","D2"],"#, with: "")
    try assert(success + legacy + "}", valid: true)
    XCTAssertNil(try JSONDecoder().decode(AgentsResumePayload.self, from: Data(legacy.utf8)).dispatchIDs)
    try assert(success + data.replacingOccurrences(of: "D2", with: "D1") + "}", valid: false)
    try assert(success + data.replacingOccurrences(of: #""handle":7"#, with: #""handle":null"#) + "}", valid: true)
    try assert(success + data.replacingOccurrences(of: #""current""#, with: #""original""#) + "}", valid: false)
    try assert(success + data.replacingOccurrences(of: #","session_id":"8d1f6936""#, with: "") + "}", valid: false)

    let failure = #"{"ok":false,"command":"agents.resume","schema_version":"prowl.cli.agents.resume.v1","error":"#
    func error(_ code: String, _ details: AgentsResumeErrorDetails) throws -> String {
      #"{"code":"\#(code)","message":"m","details":"# + (try encoded(details)) + "}}"
    }
    try assert(failure + (try error("AGENT_RESUME_REFUSED", .init(reason: "live", pid: 123))), valid: true)
    try assert(failure + (try error("AGENT_RESUME_REFUSED", .init(reason: "live", pid: 0))), valid: false)
    try assert(failure + (try error("AGENT_RESUME_REFUSED", .init(reason: "pane-live"))), valid: true)
    try assert(failure + (try error("AGENT_RESUME_REFUSED", .init(reason: "busy"))), valid: false)
    try assert(failure + (try error("AGENT_RESUME_UNSUPPORTED", .init(reason: "mission-member"))), valid: true)
    let pane = AgentsResumePane(id: "P", handle: 3)
    try assert(failure + (try error("AGENT_RESUME_FAILED", .init(pane: pane, cause: "agent-exit"))), valid: true)
    try assert(failure + (try error("AGENT_RESUME_FAILED", .init(cause: "launch-failed"))), valid: true)
    let suspended = AgentsResumeErrorDetails(pid: 123, pane: pane, cause: "suspended")
    try assert(failure + (try error("AGENT_RESUME_FAILED", suspended)), valid: true)
    try assert(failure + (try error("AGENT_RESUME_FAILED", .init(pane: pane, cause: "suspended"))), valid: false)
    try assert(failure + (try error("AGENT_RESUME_FAILED", .init(pid: 123, cause: "suspended"))), valid: false)
    try assert(failure + (try error("AGENT_RESUME_FAILED", .init(pid: 0, pane: pane, cause: "suspended"))), valid: false)
    let notMoved = AgentsResumeErrorDetails(pane: pane, cause: "dispatches-not-moved", dispatchIDs: ["d1"])
    try assert(failure + (try error("AGENT_RESUME_FAILED", notMoved)), valid: true)
    XCTAssertTrue(try encoded(notMoved).contains(#""dispatch_ids":["d1"]"#))
    try assert(failure + (try error("AGENT_RESUME_FAILED", .init(pane: pane, cause: "crashed"))), valid: false)
    try assert(failure + #"{"code":"AGENT_NOT_FOUND","message":"m"}}"#, valid: true)
  }

  func testAResponseThatIsNoResumeFails() throws {
    let roster = try CommandResponse(
      ok: true, command: "agents", schemaVersion: "prowl.cli.agents.v1",
      data: RawJSON(encoding: AgentsCommandPayload(count: 0, agents: [])))
    XCTAssertThrowsError(try AgentsResumeCommand.validateResumeResponse(roster)) { error in
      XCTAssertEqual((error as? ExitError)?.code, CLIErrorCode.agentsFailed)
    }
    let resumed = try CommandResponse(
      ok: true, command: "agents.resume", schemaVersion: "prowl.cli.agents.resume.v1", data: RawJSON(encoding: payload))
    XCTAssertNoThrow(try AgentsResumeCommand.validateResumeResponse(resumed))
  }

  private let payload = AgentsResumePayload(
    agentID: "A1", pane: .init(id: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764", handle: 7), runtime: "claude",
    sessionID: "8d1f6936", profile: .init(id: "P1", name: "Reviewer"), dispatchIDs: ["D1", "D2"])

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
