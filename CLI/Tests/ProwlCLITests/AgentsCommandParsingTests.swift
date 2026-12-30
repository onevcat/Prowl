import Foundation
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

@testable import prowl

final class AgentsCommandParsingTests: XCTestCase {
  func testNotifyRequiresAPromptAndTravelsWithBothRequests() throws {
    let args = ["--notify", "--prompt", "-"]
    let dispatch = try AgentsDispatchCommand.parse(["p3"] + args)
    let input = try dispatch.makeInput(stdinIsTerminal: false) { Data("go".utf8) }
    let create = try CreateLaunchOptions.parse(["--profile", "worker"] + args)
    let launch = try create.resolve(stdinIsTerminal: false) { Data("go".utf8) }.launch
    for data in try [JSONEncoder().encode(input), JSONEncoder().encode(launch)] {
      let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      XCTAssertEqual(object["notify"] as? Bool, true)
    }
    XCTAssertThrowsError(
      try CreateLaunchOptions.parse(["--profile", "worker", "--notify"]).resolve())
  }

  func testGateUsesAllThreeVersions() throws {
    let args = ["t1", "--assignment", "2", "--submission", "3", "--attempt", "4"]
    let retry = try TaskCommand.Gate.parse(args + ["--retry"])
    XCTAssertTrue(retry.retry)
    XCTAssertFalse(retry.cancel)
    XCTAssertTrue(try TaskCommand.Gate.parse(args + ["--cancel"]).cancel)
    XCTAssertThrowsError(try TaskCommand.Gate.parse(Array(args.dropLast(2)) + ["--cancel"]))
    XCTAssertNil(TaskInput(action: .gate, id: "t1", assignment: 2, submission: 3, gate: .retry, attempt: 4).validationErrorMessage)
    XCTAssertNotNil(TaskInput(action: .gate, id: "t1", assignment: 2, submission: 3, attempt: 4).validationErrorMessage)
    XCTAssertNil(TaskInput(action: .accept, id: "t1", assignment: 2, submission: 3, attempt: 4).validationErrorMessage)
    XCTAssertNotNil(TaskInput(action: .accept, id: "t1", assignment: 2, submission: 3, attempt: 0).validationErrorMessage)
    for decision in ["accept", "return", "cancel", "move"] {
      let rest = decision == "return" ? ["--reason", "-"] : (decision == "move" ? ["--to", "p2"] : [])
      XCTAssertNoThrow(try ProwlCommand.parseAsRoot(["task", decision] + args + rest))
    }
  }

  func testMoveVersionsAndParentTask() throws {
    let args = ["j123", "--assignment", "3", "--to", "p2"]
    XCTAssertNil(try TaskCommand.Move.parse(args).submission)
    XCTAssertEqual(try TaskCommand.Move.parse(args + ["--submission", "1"]).submission, 1)
    XCTAssertThrowsError(try TaskCommand.Move.parse(["j123", "--assignment", "1"]))
    XCTAssertNotNil(TaskInput(action: .move, id: "j123", assignment: 1, destination: "Focused").validationErrorMessage)
    XCTAssertNotNil(TaskInput(action: .read, id: "j123", destination: "p2").validationErrorMessage)
    let options = ["--prompt", "-", "--serves", "j123"]
    let dispatch = try AgentsDispatchCommand.parse(["p3"] + options)
    XCTAssertEqual(try dispatch.makeInput(stdinIsTerminal: false) { Data("go".utf8) }.serves, "j123")
    let create = try CreateLaunchOptions.parse(["--profile", "worker"] + options)
    let launch = try create.resolve(stdinIsTerminal: false) { Data("go".utf8) }.launch
    let encoded = try JSONEncoder().encode(launch)
    XCTAssertEqual(try JSONDecoder().decode(CreateLaunchInput.self, from: encoded).serves, "j123")
    XCTAssertThrowsError(try CreateLaunchOptions.parse(["--profile", "worker", "--serves", "j123"]).resolve())
  }

  func testReviewVersionsAndReturnReason() throws {
    let assignment = ["j123", "--assignment", "1"]
    let args = assignment + ["--submission", "2"]
    XCTAssertNil(try TaskCommand.Cancel.parse(assignment).submission)
    XCTAssertEqual(try TaskCommand.Accept.parse(args).submission, 2)
    XCTAssertThrowsError(try TaskCommand.Accept.parse(assignment))
    XCTAssertFalse(try TaskCommand.Accept.parse(args).fromPerson)
    XCTAssertTrue(try TaskCommand.Accept.parse(args + ["--from-person"]).fromPerson)
    let changes = try TaskCommand.Return.parse(args + ["--reason", "-", "--from-person"])
    XCTAssertEqual(try changes.makeInput(terminal: false) { Data("Add a test".utf8) }.fromPerson, true)
    XCTAssertThrowsError(try TaskCommand.Cancel.parse(assignment + ["--from-person"]))
    XCTAssertNotNil(TaskInput(action: .cancel, id: "j123", assignment: 1, fromPerson: true).validationErrorMessage)
    let command = try TaskCommand.Return.parse(args + ["--reason", "-"])
    XCTAssertThrowsError(try command.makeInput(terminal: true))
    XCTAssertThrowsError(try command.makeInput(terminal: false) { nil }) { error in
      XCTAssertTrue(String(describing: error).contains("piped reason is empty"))
    }
    XCTAssertThrowsError(try command.makeInput(terminal: false) { Data("  ".utf8) })
    let input = try command.makeInput(terminal: false) { Data("fix\nthis\n".utf8) }
    XCTAssertEqual(input.reason, "fix\nthis")
    XCTAssertEqual(input.submission, 2)
  }

  func testTaskAnswersRequireTheIDVersionAndSummary() throws {
    XCTAssertEqual(try TaskCommand.Read.parse(["j123", "--json"]).id, "j123")
    let args = ["j123", "--assignment", "1", "--summary", "result"]
    XCTAssertEqual(try TaskCommand.Done.parse(args).answer.assignment, 1)
    XCTAssertEqual(try TaskCommand.Fail.parse(args).answer.summary, "result")
    XCTAssertThrowsError(try TaskCommand.Done.parse(["j123", "--summary", "ok"]))
    XCTAssertThrowsError(try TaskCommand.Fail.parse(["--assignment", "1", "--summary", "failure"]))
    XCTAssertNotNil(TaskInput(action: .done, id: "j123", assignment: 0, summary: "result").validationErrorMessage)
    XCTAssertNotNil(TaskInput(action: .fail, id: "j123", assignment: 1, summary: "a\nb").validationErrorMessage)
  }

  func testListParsesWithoutSubcommand() throws {
    _ = try AgentsCommand.parse([])
  }

  func testReadParsesExplicitPaneAndResultOptions() throws {
    let command = try AgentsReadCommand.parse(["p7", "--max-bytes", "1024", "--result-only"])

    XCTAssertEqual(command.pane, "p7")
    XCTAssertEqual(command.maxBytes, 1024)
    XCTAssertTrue(command.resultOnly)
  }

  func testReadRequiresPaneHandleOrUUID() {
    XCTAssertThrowsError(try AgentsReadCommand.parse(["main"]))
  }

  func testReadRejectsResultOnlyJSONCombination() throws {
    let command = try AgentsReadCommand.parse(["p7", "--result-only", "--json"])

    XCTAssertThrowsError(try command.validateOutputMode())
  }

  func testSignalParsesEventAndMetadata() throws {
    let command = try AgentsSignalCommand.parse([
      "turn-ended",
      "--origin", "manual-review",
      "--session", "session-1",
      "--detail", "Review complete",
      "--json",
    ])

    XCTAssertEqual(command.event, .turnEnded)
    XCTAssertNil(command.progress)
    XCTAssertEqual(command.origin, "manual-review")
    XCTAssertEqual(command.sessionID, "session-1")
    XCTAssertEqual(command.detail, "Review complete")
    XCTAssertTrue(command.options.json)
  }

  func testSignalParsesIndeterminateAndNumericProgress() throws {
    let indeterminate = try AgentsSignalCommand.parse(["progress"])
    let numeric = try AgentsSignalCommand.parse(["progress", "--progress", "75"])

    XCTAssertEqual(indeterminate.event, .progress)
    XCTAssertNil(indeterminate.progress)
    XCTAssertEqual(numeric.progress, 75)
  }

  func testSignalHelpAndSchemaUseSharedDetailLimit() throws {
    XCTAssertTrue(
      AgentsSignalCommand.helpMessage().contains(
        "maximum \(AgentSignalInput.maximumDetailBytes) UTF-8 bytes"
      )
    )

    let root = try XCTUnwrap(
      JSONSerialization.jsonObject(with: ProwlCLIContractBundle.schemaData) as? [String: Any]
    )
    let definitions = try XCTUnwrap(root["$defs"] as? [String: Any])
    let agentSignalData = try XCTUnwrap(definitions["agentSignalData"] as? [String: Any])
    let dataProperties = try XCTUnwrap(agentSignalData["properties"] as? [String: Any])
    let signal = try XCTUnwrap(dataProperties["signal"] as? [String: Any])
    let signalProperties = try XCTUnwrap(signal["properties"] as? [String: Any])
    let detail = try XCTUnwrap(signalProperties["detail"] as? [String: Any])

    XCTAssertEqual(detail["maxLength"] as? Int, AgentSignalInput.maximumDetailBytes)
  }

  func testSignalRejectsInvalidEventProgressAndBoundedText() {
    XCTAssertThrowsError(try AgentsSignalCommand.parse(["complete"]))
    XCTAssertThrowsError(try AgentsSignalCommand.parse(["turn-ended", "--progress", "1"]))
    XCTAssertThrowsError(try AgentsSignalCommand.parse(["progress", "--progress", "101"]))
    XCTAssertNoThrow(
      try AgentsSignalCommand.parse(["needs-input", "--detail", String(repeating: "x", count: 32_768)])
    )
    XCTAssertNoThrow(
      try AgentsSignalCommand.parse(["needs-input", "--detail", String(repeating: "界", count: 10_922)])
    )
    XCTAssertThrowsError(
      try AgentsSignalCommand.parse(["needs-input", "--detail", String(repeating: "x", count: 32_769)])
    )
    XCTAssertThrowsError(
      try AgentsSignalCommand.parse(["needs-input", "--detail", String(repeating: "界", count: 10_923)])
    )
  }

  func testRelayedRuntimesReadNativeEventPayloadsFromStdin() throws {
    let cases: [(String, String, AgentNativeHookRuntime, AgentSignalEvent)] = [
      ("pi", "agent_settled", .pi, .turnEnded),
      ("omp", "session_switch", .omp, .sessionStart),
      ("opencode", "permission.asked", .opencode, .needsInput),
    ]
    for (runtimeName, nativeEvent, runtime, event) in cases {
      let command = try AgentsHookCommand.parse([runtimeName, nativeEvent])
      let input = try command.makeInput(
        environment: [AgentNativeHookInput.tokenEnvironmentKey: "token-1"],
        stdin: Data(
          #"{"hook_event_name":"\#(nativeEvent)","session_id":"s-1","cwd":"/tmp/project","reason":"edit"}"#.utf8
        )
      )
      XCTAssertEqual(input.runtime, runtime)
      XCTAssertEqual(input.signal.event, event)
      XCTAssertEqual(input.signal.nativeEvent, nativeEvent)
      XCTAssertEqual(input.signal.sessionID, "s-1")
      XCTAssertThrowsError(
        try AgentsHookCommand.parse([runtimeName, nativeEvent, "{}"]).makeInput(
          environment: [AgentNativeHookInput.tokenEnvironmentKey: "token-1"],
          stdin: Data()
        )
      )
    }
  }

  func testNativeHookCommandIsHiddenAndBuildsBoundedRuntimeInput() throws {
    XCTAssertFalse(AgentsCommand.helpMessage().contains("_hook"))
    let command = try AgentsHookCommand.parse([
      "codex",
      "agent-turn-complete",
      #"{"type":"agent-turn-complete","thread-id":"thread-1","cwd":"/tmp/project","last-assistant-message":"excluded"}"#,
    ])
    let input = try command.makeInput(
      environment: [AgentNativeHookInput.tokenEnvironmentKey: "token-1"],
      stdin: Data()
    )

    XCTAssertEqual(input.runtime, .codex)
    XCTAssertEqual(input.token, "token-1")
    XCTAssertEqual(input.signal.event, .turnEnded)
    XCTAssertEqual(input.signal.sessionID, "thread-1")
    XCTAssertNil(input.signal.detail)
  }

  func testNativeHookCommandRejectsMissingTokenWrongTransportAndOversizedPayload() throws {
    let claude = try AgentsHookCommand.parse(["claude", "Stop"])
    let payload = Data(
      #"{"hook_event_name":"Stop","session_id":"session-1","cwd":"/tmp/project"}"#.utf8
    )
    XCTAssertThrowsError(try claude.makeInput(environment: [:], stdin: payload))

    let codex = try AgentsHookCommand.parse(["codex", "agent-turn-complete"])
    XCTAssertThrowsError(
      try codex.makeInput(
        environment: [AgentNativeHookInput.tokenEnvironmentKey: "token"],
        stdin: payload
      )
    )
    XCTAssertThrowsError(
      try claude.makeInput(
        environment: [AgentNativeHookInput.tokenEnvironmentKey: "token"],
        stdin: Data(repeating: 0, count: AgentNativeHookDecoder.maximumPayloadBytes + 1)
      )
    )
  }

  func testDispatchCompleteParsesRequiredOutcomeAndSummaryFromImplicitContext() throws {
    let command = try AgentsDispatchCompleteCommand.parse([
      "--outcome", "succeeded",
      "--summary", "Implemented and verified.",
      "--json",
    ])
    let input = try command.makeInput(environment: [DispatchCompleteInput.environmentKey: "dispatch-1"])

    XCTAssertEqual(input.dispatchID, "dispatch-1")
    XCTAssertEqual(input.outcome, .succeeded)
    XCTAssertEqual(input.summary, "Implemented and verified.")
    XCTAssertTrue(command.options.json)
  }

  func testDispatchCompleteWithoutLaunchContextSendsNoDispatchID() throws {
    let command = try AgentsDispatchCompleteCommand.parse([
      "--outcome", "failed", "--summary", "SDK unavailable",
    ])
    let input = try command.makeInput(environment: [:])

    XCTAssertNil(input.dispatchID)
    XCTAssertEqual(input.outcome, .failed)
    XCTAssertEqual(input.summary, "SDK unavailable")
  }

  func testDispatchCompleteRejectsInvalidOutcomeAndBoundedSummary() throws {
    XCTAssertThrowsError(
      try AgentsDispatchCompleteCommand.parse(["--outcome", "cancelled", "--summary", "Nope"])
    )
    XCTAssertNoThrow(
      try AgentsDispatchCompleteCommand.parse([
        "--outcome", "failed", "--summary", String(repeating: "x", count: 32_768),
      ])
    )
    XCTAssertThrowsError(
      try AgentsDispatchCompleteCommand.parse([
        "--outcome", "failed", "--summary", String(repeating: "界", count: 10_923),
      ])
    )
  }

  func testDispatchParsesPaneAndReadsMultilinePromptFromPipedStdin() throws {
    let command = try AgentsDispatchCommand.parse(["p7", "--prompt", "-", "--json"])
    let input = try command.makeInput(
      stdinIsTerminal: false,
      readStdin: { Data("Round two.\r\nRe-review the diff.\n\n".utf8) }
    )

    XCTAssertEqual(input.pane, "p7")
    XCTAssertEqual(input.prompt, "Round two.\nRe-review the diff.")
    XCTAssertTrue(command.options.json)
    XCTAssertNil(input.validationErrorMessage)
    XCTAssertEqual(
      try AgentsDispatchCommand.parse(["6E1A2A10-D99F-4E3F-920C-D93AA3C05764", "--prompt", "-"]).pane,
      "6E1A2A10-D99F-4E3F-920C-D93AA3C05764"
    )
  }

  func testDispatchOnDraftDefaultsToRefuseAndAcceptsReplace() throws {
    let refuse = try AgentsDispatchCommand.parse(["p7", "--prompt", "-"])
    XCTAssertEqual(refuse.onDraft, .refuse)
    XCTAssertNil(try refuse.makeInput(stdinIsTerminal: false, readStdin: { Data("hello".utf8) }).onDraft)

    let replace = try AgentsDispatchCommand.parse(["p7", "--prompt", "-", "--on-draft", "replace"])
    XCTAssertEqual(replace.onDraft, .replace)
    XCTAssertEqual(try replace.makeInput(stdinIsTerminal: false, readStdin: { Data("hello".utf8) }).onDraft, .replace)
    let discard = try AgentsDispatchCommand.parse(["p7", "--prompt", "-", "--on-draft", "discard"])
    XCTAssertEqual(try discard.makeInput(stdinIsTerminal: false, readStdin: { Data("hello".utf8) }).onDraft, .discard)
    XCTAssertThrowsError(try AgentsDispatchCommand.parse(["p7", "--prompt", "-", "--on-draft", "append"]))
  }

  func testDispatchRequiresExplicitPaneStdinPromptAndBoundedControlFreeText() throws {
    XCTAssertThrowsError(try AgentsDispatchCommand.parse(["main", "--prompt", "-"]))
    XCTAssertThrowsError(try AgentsDispatchCommand.parse(["p7"]))
    XCTAssertThrowsError(try AgentsDispatchCommand.parse(["p7", "--prompt", "Inline text"]))

    let command = try AgentsDispatchCommand.parse(["p7", "--prompt", "-"])
    XCTAssertThrowsError(try command.makeInput(stdinIsTerminal: true, readStdin: { Data() })) {
      XCTAssertEqual(($0 as? ExitError)?.code, CLIErrorCode.invalidArgument)
    }
    XCTAssertThrowsError(try command.makeInput(stdinIsTerminal: false, readStdin: { Data("\n\n".utf8) })) {
      XCTAssertEqual(($0 as? ExitError)?.code, CLIErrorCode.emptyInput)
    }
    XCTAssertThrowsError(try command.makeInput(stdinIsTerminal: false, readStdin: { Data("bell\u{07}".utf8) })) {
      XCTAssertEqual(($0 as? ExitError)?.code, CLIErrorCode.invalidArgument)
    }
    XCTAssertThrowsError(
      try command.makeInput(
        stdinIsTerminal: false,
        readStdin: { Data(repeating: UInt8(ascii: "x"), count: DispatchInput.maximumPromptUTF8ByteCount + 1) }
      )
    ) {
      XCTAssertEqual(($0 as? ExitError)?.code, CLIErrorCode.invalidArgument)
    }
  }

  func testDispatchAbandonParsesIDAndReasonAndRejectsBoundViolations() throws {
    let command = try AgentsDispatchAbandonCommand.parse([
      "--dispatch", "dispatch-1", "--reason", "Worker returned to a shell.", "--json",
    ])

    XCTAssertEqual(command.dispatchID, "dispatch-1")
    XCTAssertEqual(command.reason, "Worker returned to a shell.")
    XCTAssertThrowsError(
      try AgentsDispatchAbandonCommand.parse([
        "--dispatch", "dispatch-1", "--reason", String(repeating: "\n", count: 1),
      ])
    )
  }

  func testWaitParsesDispatchModeWithExactScreenLineCount() throws {
    let command = try AgentsWaitCommand.parse([
      "--dispatch", "dispatch-1", "--timeout", "45", "--include-screen", "80", "--json",
    ])
    let input = try command.makeInput()

    XCTAssertEqual(input.mode, .dispatch)
    XCTAssertEqual(input.dispatchID, "dispatch-1")
    XCTAssertNil(input.pane)
    XCTAssertNil(input.condition)
    XCTAssertEqual(input.timeoutSeconds, 45)
    XCTAssertEqual(input.includeScreenLines, 80)
  }

  func testWaitParsesConditionModeAndExplicitAutoConfidence() throws {
    let command = try AgentsWaitCommand.parse([
      "p7", "--until", "changed", "--min-confidence", "auto",
    ])
    let input = try command.makeInput()

    XCTAssertEqual(input.mode, .condition)
    XCTAssertEqual(input.pane, "p7")
    XCTAssertEqual(input.condition, .changed)
    XCTAssertEqual(input.minimumConfidence, .auto)
    XCTAssertEqual(input.timeoutSeconds, 600)
  }

  func testWaitRejectsModeConflictsMissingConditionAndBounds() throws {
    XCTAssertThrowsError(try AgentsWaitCommand.parse(["p7", "--until", "idle", "--dispatch", "dispatch-1"]))
    XCTAssertThrowsError(try AgentsWaitCommand.parse(["--dispatch", "dispatch-1", "--until", "idle"]))
    XCTAssertThrowsError(try AgentsWaitCommand.parse(["p7"]))
    XCTAssertThrowsError(try AgentsWaitCommand.parse(["p7", "--until", "idle", "--timeout", "0"]))
    XCTAssertThrowsError(try AgentsWaitCommand.parse(["p7", "--until", "idle", "--timeout", "601"]))
    XCTAssertThrowsError(try AgentsWaitCommand.parse(["p7", "--until", "idle", "--include-screen", "0"]))
    XCTAssertThrowsError(try AgentsWaitCommand.parse(["p7", "--until", "idle", "--include-screen", "201"]))
    XCTAssertThrowsError(try AgentsWaitCommand.parse(["--dispatch", "dispatch-1", "--min-confidence", "exact"]))
  }
}
