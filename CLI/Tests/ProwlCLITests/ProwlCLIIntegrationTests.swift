import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

final class ProwlCLIIntegrationTests: XCTestCase {
  /// The `CLI` package folder: this file is in `CLI/Tests/ProwlCLITests`.
  private var packageRoot: URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  /// The server normally unlinks its socket in `defer`. A killed worker cannot.
  /// Sweep once per suite and leave other workers' live sockets alone.
  override class func setUp() {
    super.setUp()
    for name in (try? FileManager.default.contentsOfDirectory(atPath: socketDirectory)) ?? []
    where name.hasPrefix(socketPrefix) && name.hasSuffix(".sock") {
      guard let owner = pid_t(name.dropFirst(socketPrefix.count).prefix(while: { $0 != "-" })),
        owner > 0, kill(owner, 0) == -1, errno == ESRCH
      else { continue }
      let path = (socketDirectory as NSString).appendingPathComponent(name)
      var info = stat()
      guard lstat(path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFSOCK else { continue }
      unlink(path)
    }
  }

  func testHelpAndVersionSmoke() throws {
    let version = try runProwl(args: ["--version"])
    XCTAssertEqual(version.exitCode, 0)
    XCTAssertTrue(version.stdout.contains(ProwlVersion.current))

    let help = try runProwl(args: ["--help"])
    XCTAssertEqual(help.exitCode, 0)
    XCTAssertTrue(help.stdout.contains("USAGE:"))
    XCTAssertTrue(help.stdout.contains("create"))
    XCTAssertTrue(help.stdout.contains("close"))
    XCTAssertTrue(help.stdout.contains("skills"))
    XCTAssertTrue(help.stdout.contains("canvas"))
    XCTAssertTrue(help.stdout.contains("mission "), "The Missions experiment must be discoverable")
    XCTAssertTrue(help.stdout.contains("handoff"), "Retired handoff must remain discoverable for one release")
    XCTAssertTrue(
      help.stdout.contains("prowl skills install"),
      "Root help should tell users and agents how to link the bundled skills"
    )
  }

  func testAWrongSubcommandNamesTheRightOnes() throws {
    let result = try runProwl(args: ["mission", "show", "--json"])
    XCTAssertEqual(result.exitCode, 64)
    XCTAssertEqual(result.stdout, "")
    XCTAssertEqual(
      result.stderr,
      """
      Error: Unknown subcommand 'show' of 'prowl mission'. Did you mean: prowl mission status, prowl mission log, prowl mission timeline?
        See 'prowl mission --help' for more information.

      """)
    // A different error keeps the text of the parser.
    let option = try runProwl(args: ["mission", "status", "--bogus"])
    XCTAssertEqual(option.exitCode, 64)
    XCTAssertTrue(option.stderr.hasPrefix("Error: Unknown option '--bogus'"), option.stderr)
  }

  func testRetiredHandoffNeverContactsTheAppAndGuidesToWorkflow() throws {
    let result = try runProwl(
      args: ["handoff", "to", "claude", "--no-launch", "--json"],
      environment: [ProwlSocket.environmentKey: temporarySocketPath(suffix: "handoff-retired")]
    )

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "handoff")
    XCTAssertEqual(payload["schema_version"] as? String, "prowl.cli.handoff.v1")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.handoffRetired)
    let message = try XCTUnwrap(error["message"] as? String)
    XCTAssertTrue(message.contains("prowl workflow run prowl.handoff --role receiver=<Profile>"))
    XCTAssertTrue(message.contains("prowl workflow run prowl.handoff --input next=save"))
  }

  func testRetiredHandoffTextModeAndHelpReturnTheSameStub() throws {
    let socket = temporarySocketPath(suffix: "handoff-retired-text")
    for args in [["handoff", "save", "--brief", "-"], ["handoff", "--help"]] {
      let result = try runProwl(args: args, environment: [ProwlSocket.environmentKey: socket])
      XCTAssertNotEqual(result.exitCode, 0, "\(args)")
      XCTAssertTrue(result.stderr.contains(CLIErrorCode.handoffRetired), "\(args): \(result.stderr)")
      XCTAssertTrue(result.stderr.contains("prowl workflow run prowl.handoff"), "\(args): \(result.stderr)")
      XCTAssertTrue(result.stdout.isEmpty, "\(args): \(result.stdout)")
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: socket))
  }

  func testNativeHookBridgeIsHiddenSilentAndFailOpenWithoutListener() throws {
    let help = try runProwl(args: ["agents", "--help"])
    XCTAssertEqual(help.exitCode, 0)
    XCTAssertFalse(help.stdout.contains("_hook"))

    let payload = Data(
      #"{"hook_event_name":"Stop","session_id":"session-1","cwd":"/tmp/project"}"#.utf8
    )
    let result = try runProwl(
      args: ["agents", "_hook", "claude", "Stop"],
      environment: [
        AgentNativeHookInput.tokenEnvironmentKey: "token-1",
        ProwlSocket.environmentKey: temporarySocketPath(suffix: "missing-hook-listener"),
      ],
      stdinData: payload
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertEqual(result.stdout, "")
    XCTAssertEqual(result.stderr, "")
  }

  func testNativeHookBridgeEnforcesATotalDeadlineAgainstDripResponse() throws {
    let socketPath = temporarySocketPath(suffix: "hook-drip-deadline")
    let server = try MockSocketServer(
      socketPath: socketPath,
      responseData: Data("abcde".utf8),
      responseByteDelayMicroseconds: 2_000_000
    )
    try server.start()
    defer { server.stop() }
    let payload = Data(
      #"{"hook_event_name":"Stop","session_id":"session-1","cwd":"/tmp/project"}"#.utf8
    )
    let clock = ContinuousClock()
    let start = clock.now

    let result = try runProwl(
      args: ["agents", "_hook", "claude", "Stop"],
      environment: [
        AgentNativeHookInput.tokenEnvironmentKey: "token-1",
        ProwlSocket.environmentKey: socketPath,
      ],
      stdinData: payload
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertEqual(result.stdout, "")
    XCTAssertEqual(result.stderr, "")
    // The drip takes 10 s, the hook deadline 250 ms. The bound includes the CLI's launch,
    // which a loaded host can slow down by seconds.
    XCTAssertLessThan(start.duration(to: clock.now), .seconds(5))
  }

  func testNativeHookBridgeSurvivesClosedPeerWithDefaultSIGPIPEDisposition() throws {
    let socketPath = temporarySocketPath(suffix: "hook-sigpipe")
    let server = try MockSocketServer(
      socketPath: socketPath,
      responseData: Data(),
      closesAfterRequestLength: true
    )
    try server.start()
    defer { server.stop() }
    let payload = try JSONSerialization.data(
      withJSONObject: [
        "hook_event_name": "Stop",
        "session_id": "session-1",
        "cwd": "/tmp/project",
        "reason": String(repeating: "x", count: AgentSignalInput.maximumDetailBytes),
      ]
    )

    let result = try runProwlWithDefaultSIGPIPE(
      args: ["agents", "_hook", "claude", "Stop"],
      environment: [
        AgentNativeHookInput.tokenEnvironmentKey: "token-1",
        ProwlSocket.environmentKey: socketPath,
      ],
      stdinData: payload
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertEqual(result.stdout, "")
    XCTAssertEqual(result.stderr, "")
  }

  func testCodexHookForwardsExactPayloadOnTransportLossAndScrubsInternalEnvironment() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "prowl-hook-forward-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(
      at: root,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700],
      ofItemAtPath: root.path
    )
    defer { try? FileManager.default.removeItem(at: root) }
    let script = root.appendingPathComponent("notifier.py")
    let output = root.appendingPathComponent("result.json")
    try """
    import json, os, sys
    with open(os.environ["PROWL_FORWARD_TEST_OUTPUT"], "w") as handle:
        json.dump({
            "argv": sys.argv[1:],
            "token": os.environ.get("PROWL_AGENT_HOOK_TOKEN"),
            "record": os.environ.get("PROWL_AGENT_HOOK_FORWARD_RECORD")
        }, handle, ensure_ascii=False)
    raise SystemExit(7)
    """.write(to: script, atomically: true, encoding: .utf8)
    let record = root.appendingPathComponent("record.json")
    let notifierArgv = ["/usr/bin/python3", script.path, "space value", "", "秘密-like"]
    try JSONSerialization.data(withJSONObject: notifierArgv).write(to: record, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path)
    let payload =
      #"{"type":"agent-turn-complete","thread-id":"thread-1","turn-id":"turn-1","cwd":"/tmp/project","last-assistant-message":"excluded"}"#

    let result = try runProwl(
      args: ["agents", "_hook", "codex", "agent-turn-complete", payload],
      environment: [
        AgentNativeHookInput.tokenEnvironmentKey: "invalid-but-forwarding-independent",
        AgentNativeHookInput.forwardRecordEnvironmentKey: record.path,
        ProwlSocket.environmentKey: temporarySocketPath(suffix: "missing-forward-listener"),
        "PROWL_FORWARD_TEST_OUTPUT": output.path,
      ]
    )

    XCTAssertEqual(result.exitCode, 7)
    XCTAssertEqual(result.stdout, "")
    XCTAssertEqual(result.stderr, "")
    let forwarded = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? [String: Any]
    )
    XCTAssertEqual(forwarded["argv"] as? [String], ["space value", "", "秘密-like", payload])
    XCTAssertTrue(forwarded["token"] is NSNull)
    XCTAssertTrue(forwarded["record"] is NSNull)
  }

  func testLegacyLifecycleHelpIsMarkedDeprecated() throws {
    let tabHelp = try runProwl(args: ["tab", "--help"])
    XCTAssertEqual(tabHelp.exitCode, 0)
    XCTAssertTrue(tabHelp.stdout.contains("[Deprecated]"))

    let paneHelp = try runProwl(args: ["pane", "--help"])
    XCTAssertEqual(paneHelp.exitCode, 0)
    XCTAssertTrue(paneHelp.stdout.contains("[Deprecated]"))
  }

  func testListReturnsAppNotRunningWhenSocketUnavailable() throws {
    let socketPath = temporarySocketPath(suffix: "app-not-running")
    let result = try runProwl(
      args: ["list", "--json"],
      environment: [ProwlSocket.environmentKey: socketPath]
    )

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.appNotRunning)
  }

  func testListReportsSocketPermissionDeniedWhenSocketCannotBeOpened() throws {
    let socketPath = temporarySocketPath(suffix: "permission-denied")
    let socket = PermissionDeniedSocket(socketPath: socketPath)
    try socket.start()
    defer { socket.stop() }

    let result = try runProwl(
      args: ["list", "--json"],
      environment: [ProwlSocket.environmentKey: socketPath]
    )

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.socketPermissionDenied)
    let message = try XCTUnwrap(error["message"] as? String)
    XCTAssertTrue(message.contains("EACCES"), "Message should include errno name: \(message)")
    XCTAssertTrue(
      message.localizedCaseInsensitiveContains("sandbox"), "Message should guide agent recovery: \(message)")
  }

  func testListReportsTransportFailedWhenSocketPathIsNotASocket() throws {
    let socketPath = temporarySocketPath(suffix: "not-a-socket")
    XCTAssertTrue(FileManager.default.createFile(atPath: socketPath, contents: Data()))
    defer { unlink(socketPath) }

    let result = try runProwl(
      args: ["list", "--json"],
      environment: [ProwlSocket.environmentKey: socketPath]
    )

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.transportFailed)
    let message = try XCTUnwrap(error["message"] as? String)
    XCTAssertTrue(message.contains("ENOTSOCK"), "Message should include errno name: \(message)")
  }

  func testListReportsTransportFailedWhenSocketPathIsTooLong() throws {
    let socketPath = (Self.socketDirectory as NSString)
      .appendingPathComponent("prowl-cli-\(String(repeating: "x", count: 120)).sock")

    let result = try runProwl(
      args: ["list", "--json"],
      environment: [ProwlSocket.environmentKey: socketPath]
    )

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.transportFailed)
    let message = try XCTUnwrap(error["message"] as? String)
    XCTAssertTrue(
      message.localizedCaseInsensitiveContains("too long"), "Message should identify path length: \(message)")
  }

  func testAgentsCommandRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "agents")
    let response = try CommandResponse(
      ok: true,
      command: "agents",
      schemaVersion: "prowl.cli.agents.v1",
      data: RawJSON(encoding: AgentsResponseData(count: 0, agents: []))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["agents", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .agents = envelope.command {
      // expected
    } else {
      XCTFail("Expected agents command envelope")
    }

    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, true)
    XCTAssertEqual(payload["command"] as? String, "agents")
  }

  func testAgentsSignalRoundTripsOverSocketInTextMode() throws {
    let socketPath = temporarySocketPath(suffix: "agents-signal-text")
    let paneID = "6E1A2A10-D99F-4E3F-920C-D93AA3C05764"
    let response = try CommandResponse(
      ok: true,
      command: "agents.signal",
      schemaVersion: "prowl.cli.agents.signal.v1",
      data: RawJSON(
        encoding: AgentSignalCommandPayload(
          pane: AgentSignalPanePayload(id: paneID, worktreeID: "/Projects/App"),
          signal: AgentSignalPayload(
            event: .turnEnded,
            progress: nil,
            source: "cooperative_cli",
            confidence: "exact",
            binding: .current,
            timestamp: "2026-08-22T12:00:00.000Z",
            sessionID: "session-1",
            detail: "Review complete",
            claimedOrigin: "manual-review"
          )
        ))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: [
        "agents", "signal", "turn-ended",
        "--origin", "manual-review",
        "--session", "session-1",
        "--detail", "Review complete",
        "--no-color",
      ]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertEqual(result.stdout, "Signaled turn-ended for pane \(paneID).\n")
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .agentsSignal(let input) = envelope.command else {
      return XCTFail("Expected agents.signal command envelope")
    }
    XCTAssertEqual(input.event, .turnEnded)
    XCTAssertEqual(input.origin, "manual-review")
    XCTAssertEqual(input.sessionID, "session-1")
    XCTAssertEqual(input.detail, "Review complete")
  }

  func testAgentsSignalPreservesSchemaValidatedJSONResponse() throws {
    let socketPath = temporarySocketPath(suffix: "agents-signal-json")
    let response = try CommandResponse(
      ok: true,
      command: "agents.signal",
      schemaVersion: "prowl.cli.agents.signal.v1",
      data: RawJSON(
        encoding: AgentSignalCommandPayload(
          pane: AgentSignalPanePayload(
            id: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764",
            worktreeID: "/Projects/App"
          ),
          signal: AgentSignalPayload(
            event: .progress,
            progress: 75,
            source: "cooperative_cli",
            confidence: "exact",
            binding: .current,
            timestamp: "2026-08-22T12:00:00.000Z",
            sessionID: nil,
            detail: nil,
            claimedOrigin: nil
          )
        ))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["agents", "signal", "progress", "--progress", "75", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let request = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .agentsSignal(let input) = request.command else {
      return XCTFail("Expected agents.signal command envelope")
    }
    XCTAssertEqual(input.progress, 75)
    let rendered = try jsonObject(from: result.stdout)
    XCTAssertEqual(rendered["command"] as? String, "agents.signal")
    XCTAssertEqual(rendered["schema_version"] as? String, "prowl.cli.agents.signal.v1")
  }

  func testGateRetryNamesTheAttemptOverTheSocket() throws {
    var task = TaskReadPayload(
      id: "t1", assignment: 2, giver: "pane:a", target: makeTabTarget(), prompt: "Review", state: .completed)
    task.submission = 3
    task.awaitingDecision = false
    task.gate = TaskGatePayload(workflow: "pair", attempt: 5, state: .queued, run: nil)
    let response = try CommandResponse(
      ok: true, command: "task.gate", schemaVersion: "prowl.cli.task.gate.v1", data: RawJSON(encoding: task))
    let (request, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "gate"), response: response,
      args: ["task", "gate", "t1", "--retry", "--assignment", "2", "--submission", "3", "--attempt", "4"])
    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: request)
    guard case .task(let input) = envelope.command else { return XCTFail("Expected task.gate") }
    XCTAssertEqual(input.action, .gate)
    XCTAssertEqual(input.gate, .retry)
    XCTAssertEqual(input.assignment, 2)
    XCTAssertEqual(input.submission, 3)
    XCTAssertEqual(input.attempt, 4)
    XCTAssertTrue(result.stdout.contains("Gate pair, attempt 5: queued."), result.stdout)
  }

  func testGateAcceptanceReportsVersionsBeforeTheWorkerSummary() throws {
    var task = TaskReadPayload(
      id: "t1", assignment: 2, giver: "pane:a", target: makeTabTarget(), prompt: "Review", state: .completed)
    task.submission = 3
    task.summary = "Original report"
    let end = TaskFacts(head: "B", changedFiles: 0)
    task.gate = TaskGatePayload(workflow: "prowl.review-loop", attempt: 5, state: .completed, run: nil)
    task.gate?.review = .init(
      verdict: .clean, summary: "Checked A", problem: nil, review: .init(head: "A", changedFiles: 0), end: end)
    task.gate?.acceptance = .init(actor: "agent-1", member: "lead", reason: "Inspected B", facts: end)
    let response = try CommandResponse(
      ok: true, command: "task.accept", schemaVersion: "prowl.cli.task.accept.v1", data: RawJSON(encoding: task))
    let (request, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "gate-accept"), response: response,
      args: ["task", "accept", "t1", "--assignment", "2", "--submission", "3", "--attempt", "5",
             "--reason", "-"], stdin: .data(Data("Inspected B\n".utf8)))
    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: request)
    guard case .task(let input) = envelope.command else { return XCTFail("Expected task.accept") }
    XCTAssertEqual(input.action, .accept)
    XCTAssertEqual(input.reason, "Inspected B")
    XCTAssertEqual(input.attempt, 5)
    XCTAssertTrue(result.stdout.contains("clean, coverage not verified"), result.stdout)
    XCTAssertTrue(result.stdout.contains("Accepted by lead at B. Reason: Inspected B"))
    let review = try XCTUnwrap(result.stdout.range(of: "Checked A"))
    let report = try XCTUnwrap(result.stdout.range(of: "Original report"))
    XCTAssertLessThan(review.lowerBound, report.lowerBound)
  }

  func testDispatchRoundTripsOverSocketWithStdinPrompt() throws {
    let socketPath = temporarySocketPath(suffix: "dispatch")
    let response = try CommandResponse(
      ok: true,
      command: "agents.dispatch",
      schemaVersion: "prowl.cli.agents.dispatch.v1",
      data: RawJSON(
        encoding: AgentDispatchCommandPayload(
          target: makeTabTarget(),
          dispatch: DispatchPendingRecord(id: "dispatch-2", createdAt: "2026-08-29T04:00:00.000Z")
        )
      )
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["agents", "dispatch", "p7", "--prompt", "-", "--json"],
      stdinData: Data("Round two.\nRe-review the diff against main.\n".utf8)
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .agentsDispatch(let input) = envelope.command else {
      return XCTFail("Expected agents.dispatch command envelope")
    }
    XCTAssertEqual(input.pane, "p7")
    XCTAssertEqual(input.prompt, "Round two.\nRe-review the diff against main.")
    let rendered = try jsonObject(from: result.stdout)
    let data = try XCTUnwrap(rendered["data"] as? [String: Any])
    let dispatch = try XCTUnwrap(data["dispatch"] as? [String: Any])
    XCTAssertEqual(dispatch["id"] as? String, "dispatch-2")
    XCTAssertEqual(dispatch["state"] as? String, "pending")
  }

  func testDispatchRefusalRendersGovernedDetails() throws {
    let socketPath = temporarySocketPath(suffix: "dispatch-pending")
    let response = CommandResponse(
      ok: false,
      command: "agents.dispatch",
      schemaVersion: "prowl.cli.agents.dispatch.v1",
      error: CommandError(
        code: CLIErrorCode.dispatchPending,
        message: "Pending.",
        details: try RawJSON(
          encoding: AgentDispatchErrorDetails(
            target: makeTabTarget(),
            record: .pending(DispatchPendingRecord(id: "dispatch-1", createdAt: "2026-08-29T04:00:00.000Z"))
          ))
      )
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["agents", "dispatch", "p7", "--prompt", "-"],
      stdinData: Data("Round two.\n".utf8)
    )

    XCTAssertNotEqual(result.exitCode, 0)
    XCTAssertTrue(result.stderr.contains("error [DISPATCH_PENDING]: Pending."))
    XCTAssertTrue(result.stderr.contains("dispatch: dispatch-1 (pending)"))
  }

  func testDispatchCompleteRoundTripsOverSocketWithoutLaunchContext() throws {
    let socketPath = temporarySocketPath(suffix: "dispatch-complete-no-env")
    let response = try CommandResponse(
      ok: true,
      command: "agents.dispatch-complete",
      schemaVersion: "prowl.cli.agents.dispatch-complete.v1",
      data: RawJSON(
        encoding: DispatchCompleteCommandPayload(
          target: makeTabTarget(),
          receipt: DispatchCompletedRecord(
            id: "dispatch-complete-2",
            outcome: .failed,
            summary: "Blocked",
            createdAt: "2026-08-29T04:00:00.000Z",
            completedAt: "2026-08-29T04:01:00.000Z"
          ),
          replayed: false
        )
      )
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["agents", "dispatch-complete", "--outcome", "failed", "--summary", "Blocked", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .agentsDispatchComplete(let input) = envelope.command else {
      return XCTFail("Expected agents.dispatch-complete command envelope")
    }
    XCTAssertNil(input.dispatchID)
    XCTAssertEqual(input.outcome, .failed)
  }

  func testDispatchCompleteRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "dispatch-complete")
    let response = try CommandResponse(
      ok: true,
      command: "agents.dispatch-complete",
      schemaVersion: "prowl.cli.agents.dispatch-complete.v1",
      data: RawJSON(
        encoding: DispatchCompleteCommandPayload(
          target: makeTabTarget(),
          receipt: DispatchCompletedRecord(
            id: "dispatch-complete-1",
            outcome: .succeeded,
            summary: "Review complete",
            createdAt: "2026-08-23T04:00:00.000Z",
            completedAt: "2026-08-23T04:01:00.000Z"
          ),
          replayed: false
        )
      )
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: [
        "agents", "dispatch-complete", "--outcome", "succeeded", "--summary",
        "Review complete", "--json",
      ],
      environment: [DispatchCompleteInput.environmentKey: "dispatch-complete-1"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .agentsDispatchComplete(let input) = envelope.command else {
      return XCTFail("Expected agents.dispatch-complete command envelope")
    }
    XCTAssertEqual(input.dispatchID, "dispatch-complete-1")
    XCTAssertEqual(input.outcome, .succeeded)
    XCTAssertEqual(input.summary, "Review complete")
  }

  func testDispatchAbandonRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "dispatch-abandon")
    let response = try CommandResponse(
      ok: true,
      command: "agents.dispatch-abandon",
      schemaVersion: "prowl.cli.agents.dispatch-abandon.v1",
      data: RawJSON(
        encoding: DispatchAbandonCommandPayload(
          target: makeTabTarget(),
          record: DispatchAbandonedRecord(
            id: "dispatch-abandon-1",
            createdAt: "2026-08-23T04:00:00.000Z",
            abandonedAt: "2026-08-23T04:01:00.000Z",
            reason: "Superseded"
          ),
          replayed: false
        )
      )
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: [
        "agents", "dispatch-abandon", "--dispatch", "dispatch-abandon-1", "--reason",
        "Superseded", "--json",
      ]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .agentsDispatchAbandon(let input) = envelope.command else {
      return XCTFail("Expected agents.dispatch-abandon command envelope")
    }
    XCTAssertEqual(input.dispatchID, "dispatch-abandon-1")
    XCTAssertEqual(input.reason, "Superseded")
  }

  func testInterruptedDispatchWaitReturnsTheStoredErrorOverSocket() throws {
    let details = AgentDispatchWaitErrorDetails(
      waitedMilliseconds: 0,
      target: makeTabTarget(),
      record: .interrupted(DispatchInterruptedRecord(
        id: "d1", createdAt: "2026-08-23T04:00:00.000Z", interruptedAt: "2026-08-23T04:01:00.000Z")),
      cause: .agentGone, agentID: "agent-1"
    )
    let response = try CommandResponse(
      ok: false,
      command: "agents.wait",
      schemaVersion: "prowl.cli.agents.wait.v1",
      error: CommandError(
        code: CLIErrorCode.dispatchInterrupted,
        message: "Prowl restarted.",
        details: RawJSON(encoding: AgentWaitErrorDetails.dispatch(details))
      )
    )
    let (_, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "interrupted"),
      response: response,
      args: ["agents", "wait", "--dispatch", "d1", "--json"]
    )
    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, "DISPATCH_INTERRUPTED")
    let returned = try XCTUnwrap(error["details"] as? [String: Any])
    let record = try XCTUnwrap(returned["record"] as? [String: Any])
    XCTAssertEqual(record["state"] as? String, "interrupted")
    XCTAssertEqual(returned["cause"] as? String, "app.agent-gone")
    XCTAssertEqual(returned["agent_id"] as? String, "agent-1")
  }

  func testDispatchWaitRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "dispatch-wait")
    let response = try CommandResponse(
      ok: true,
      command: "agents.wait",
      schemaVersion: "prowl.cli.agents.wait.v1",
      data: RawJSON(
        encoding: AgentWaitCommandPayload.dispatch(
          AgentDispatchWaitPayload(
            waitedMilliseconds: 125,
            target: makeTabTarget(),
            receipt: DispatchCompletedRecord(
              id: "dispatch-wait-1",
              outcome: .succeeded,
              summary: "Done",
              createdAt: "2026-08-23T04:00:00.000Z",
              completedAt: "2026-08-23T04:01:00.000Z"
            ),
            signals: AgentSignalsPayload(channels: [], last: nil, lastBinding: nil)
          )
        )
      )
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["agents", "wait", "--dispatch", "dispatch-wait-1", "--timeout", "10", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .agentsWait(let input) = envelope.command else {
      return XCTFail("Expected agents.wait command envelope")
    }
    XCTAssertEqual(input.mode, .dispatch)
    XCTAssertEqual(input.dispatchID, "dispatch-wait-1")
  }

  func testConditionWaitRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "condition-wait")
    let response = try CommandResponse(
      ok: true,
      command: "agents.wait",
      schemaVersion: "prowl.cli.agents.wait.v1",
      data: RawJSON(
        encoding: AgentWaitCommandPayload.condition(
          AgentConditionWaitPayload(
            condition: .blocked,
            waitedMilliseconds: 200,
            target: makeTabTarget(),
            observation: AgentWaitObservation(
              status: .blocked,
              rawState: "blocked",
              source: "cooperative_cli",
              confidence: "exact",
              timestamp: "2026-08-23T04:01:00.000Z",
              revision: 2
            ),
            signals: AgentSignalsPayload(channels: [], last: nil, lastBinding: nil)
          )
        )
      )
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: [
        "agents", "wait", "pane-123", "--until", "blocked", "--min-confidence", "exact",
        "--timeout", "10", "--json",
      ]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .agentsWait(let input) = envelope.command else {
      return XCTFail("Expected agents.wait command envelope")
    }
    XCTAssertEqual(input.mode, .condition)
    XCTAssertEqual(input.pane, "pane-123")
    XCTAssertEqual(input.condition, .blocked)
    XCTAssertEqual(input.minimumConfidence, .exact)
  }

  func testAgentsPayloadDetectionReasonRemainsBackwardCompatible() throws {
    let modernData = try JSONEncoder().encode(
      AgentsResponseData(
        count: 1,
        agents: [
          makeAgentResponse(
            id: "modern-pane",
            name: "codex",
            status: "blocked",
            projectName: "Prowl",
            branch: "main",
            tabTitle: "Modern",
            detectionReason: "codex.directoryTrust"
          )
        ]
      )
    )
    let modernPayload = try JSONDecoder().decode(AgentsCommandPayload.self, from: modernData)
    XCTAssertEqual(modernPayload.agents.first?.detectionReason, "codex.directoryTrust")

    let legacyData = try JSONEncoder().encode(
      AgentsResponseData(
        count: 1,
        agents: [
          makeAgentResponse(
            id: "legacy-pane",
            name: "claude",
            status: "idle",
            projectName: "Prowl",
            branch: "main",
            tabTitle: "Legacy"
          )
        ]
      )
    )
    let legacyPayload = try JSONDecoder().decode(AgentsCommandPayload.self, from: legacyData)
    XCTAssertNil(legacyPayload.agents.first?.detectionReason)
  }

  func testJSONModePreservesEscapedControlCharactersFromAppResponse() throws {
    let socketPath = temporarySocketPath(suffix: "json-control")
    let responseJSON = [
      #"{"ok":true,"command":"read","schema_version":"prowl.cli.read.v1","data":{"#,
      #""target":{"#,
      #""worktree":{"id":"wt-1","name":"main","path":"/Projects/App","root_path":"/Projects/App","kind":"git"},"#,
      #""tab":{"id":"tab-1","title":"Tab\u0007Title","selected":true},"#,
      #""pane":{"id":"pane-1","title":"zsh\u001b[31m","cwd":"/Projects/App","focused":true}"#,
      #"},"#,
      #""mode":"last","last":80,"source":"scrollback","truncated":false,"#,
      #""line_count":1,"text":"alpha\u001b[31mbeta\u0000end"}}"#,
    ].joined()
    let responseData = try XCTUnwrap(responseJSON.data(using: .utf8))

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      responseData: responseData,
      args: ["read", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertEqual(result.stdout, "\(responseJSON)\n")
    assertNoRawJSONControlCharacters(in: result.stdout)

    let payload = try jsonObject(from: result.stdout)
    let data = try XCTUnwrap(payload["data"] as? [String: Any])
    XCTAssertEqual(data["text"] as? String, "alpha\u{1B}[31mbeta\u{0}end")

    let target = try XCTUnwrap(data["target"] as? [String: Any])
    let tab = try XCTUnwrap(target["tab"] as? [String: Any])
    let pane = try XCTUnwrap(target["pane"] as? [String: Any])
    XCTAssertEqual(tab["title"] as? String, "Tab\u{7}Title")
    XCTAssertEqual(pane["title"] as? String, "zsh\u{1B}[31m")
  }

  func testOpenCommandRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "open")
    let response = try CommandResponse(
      ok: true,
      command: "open",
      schemaVersion: "prowl.cli.open.v1",
      data: RawJSON(
        encoding: OpenResponseData(
          invocation: "open-subcommand",
          requestedPath: packageRoot.path,
          resolvedPath: packageRoot.path,
          resolution: "exact-root",
          appLaunched: false,
          broughtToFront: true
        ))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["open", ".", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .open(let input) = envelope.command {
      let openedPath = try XCTUnwrap(input.path)
      XCTAssertEqual(input.invocation, "open-subcommand")
      XCTAssertEqual(
        URL(fileURLWithPath: openedPath).resolvingSymlinksInPath().path,
        packageRoot.resolvingSymlinksInPath().path
      )
    } else {
      XCTFail("Expected open command envelope")
    }

    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, true)
    XCTAssertEqual(payload["command"] as? String, "open")
  }

  func testOpenCommandTextSuccessIsSilent() throws {
    let socketPath = temporarySocketPath(suffix: "open-text")
    let response = try CommandResponse(
      ok: true,
      command: "open",
      schemaVersion: "prowl.cli.open.v1",
      data: RawJSON(
        encoding: OpenResponseData(
          invocation: "implicit-open",
          requestedPath: packageRoot.path,
          resolvedPath: packageRoot.path,
          resolution: "exact-root",
          appLaunched: false,
          broughtToFront: true
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["."]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertEqual(result.stdout, "")
    XCTAssertEqual(result.stderr, "")
  }

  func testFocusCommandRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "focus")
    let response = CommandResponse(
      ok: true,
      command: "focus",
      schemaVersion: "prowl.cli.focus.v1"
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["focus", "--pane", "pane-123", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .focus(let input) = envelope.command {
      XCTAssertEqual(input.selector, .pane("pane-123"))
    } else {
      XCTFail("Expected focus command envelope")
    }

    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, true)
    XCTAssertEqual(payload["command"] as? String, "focus")
  }

  func testFocusCommandWithoutSelectorSendsCurrentTarget() throws {
    let socketPath = temporarySocketPath(suffix: "focus-current")
    let response = CommandResponse(
      ok: true,
      command: "focus",
      schemaVersion: "prowl.cli.focus.v1"
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["focus", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .focus(let input) = envelope.command {
      XCTAssertEqual(input.selector, .none)
    } else {
      XCTFail("Expected focus command envelope")
    }
  }

  func testReadPositionalPrefixedPaneHandleRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "read-pane-handle")
    let response = CommandResponse(
      ok: true,
      command: "read",
      schemaVersion: "prowl.cli.read.v1"
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["read", "p12", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .read(let input) = envelope.command {
      XCTAssertEqual(input.selector, .auto("p12"))
    } else {
      XCTFail("Expected read command envelope")
    }
  }

  func testCreateTabCommandRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "create-tab")
    let response = try CommandResponse(
      ok: true,
      command: "create",
      schemaVersion: "prowl.cli.create.v1",
      data: RawJSON(encoding: makeLifecyclePayload(resource: .tab))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["create", "tab", "App", "--path", "/Projects/App", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .create(let input) = envelope.command {
      XCTAssertEqual(input.resource, .tab)
      XCTAssertEqual(input.selector, .worktree("App"))
      XCTAssertEqual(input.path, "/Projects/App")
    } else {
      XCTFail("Expected create command envelope")
    }
  }

  /// An absolute `--path` goes to the app as typed (no trailing slash): in a remote folder it
  /// is a path on the host, which this Mac must not resolve (docs-ai 084 C3c).
  func testCreateTabSendsAnAbsolutePathAsTyped() throws {
    let socketPath = temporarySocketPath(suffix: "create-tab-host-path")
    let response = try CommandResponse(
      ok: true,
      command: "create",
      schemaVersion: "prowl.cli.create.v1",
      data: RawJSON(encoding: makeLifecyclePayload(resource: .tab))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["create", "tab", "mini:/private/tmp/app", "--path", "/private/tmp/app/./sub/", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .create(let input) = envelope.command {
      XCTAssertEqual(input.path, "/private/tmp/app/./sub")
    } else {
      XCTFail("Expected create command envelope")
    }
  }

  /// The app finds the worktree from the caller's pane, so the CLI sends no selector.
  func testCreateTabWithoutAWorktreeSendsNoSelector() throws {
    let envelope = try createTabEnvelope(arguments: ["--path", "."])
    guard case .create(let input) = envelope.command else { return XCTFail("Expected create command envelope") }
    XCTAssertEqual(input.selector, .none)
    XCTAssertEqual(input.path, FileManager.default.currentDirectoryPath)
  }

  func testCreateTabResolvesADotWorktreeAgainstTheCurrentDirectory() throws {
    let directory = FileManager.default.currentDirectoryPath
    let parent = URL(fileURLWithPath: directory).deletingLastPathComponent().path
    for (argument, expected) in [".": directory, "./": directory, "..": parent, "feature/x": "feature/x"] {
      let envelope = try createTabEnvelope(arguments: [argument])
      guard case .create(let input) = envelope.command else { return XCTFail("Expected create command envelope") }
      XCTAssertEqual(input.selector, .worktree(expected), argument)
    }
  }

  private func createTabEnvelope(arguments: [String]) throws -> CommandEnvelope {
    let response = try CommandResponse(
      ok: true,
      command: "create",
      schemaVersion: "prowl.cli.create.v1",
      data: RawJSON(encoding: makeLifecyclePayload(resource: .tab))
    )
    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "create-tab-dir"),
      response: response,
      args: ["create", "tab"] + arguments + ["--json"]
    )
    XCTAssertEqual(result.exitCode, 0)
    return try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
  }

  func testCreatePaneCommandRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "create-pane")
    let response = try CommandResponse(
      ok: true,
      command: "create",
      schemaVersion: "prowl.cli.create.v1",
      data: RawJSON(
        encoding: makeLifecyclePayload(
          resource: .pane,
          anchor: makeTabTarget(paneID: "anchor-pane"),
          direction: .upward
        )
      )
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["create", "pane", "p12", "--direction", "up", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .create(let input) = envelope.command {
      XCTAssertEqual(input.resource, .pane)
      XCTAssertEqual(input.selector, .pane("p12"))
      XCTAssertEqual(input.direction, .upward)
      XCTAssertNil(input.path)
    } else {
      XCTFail("Expected create command envelope")
    }
  }

  func testCreateTabProfileRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "create-tab-profile")
    let launch = LifecycleCommandLaunch(
      profileID: UUID().uuidString,
      profileName: "Reviewer",
      agent: "claude"
    )
    let response = try CommandResponse(
      ok: true,
      command: "create",
      schemaVersion: "prowl.cli.create.v1",
      data: RawJSON(encoding: makeLifecyclePayload(resource: .tab, launch: launch))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["create", "tab", "App", "--profile", launch.profileID, "--background", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .create(let input) = envelope.command {
      XCTAssertEqual(input.launch, CreateLaunchInput(profile: launch.profileID))
      XCTAssertTrue(input.background)
    } else {
      XCTFail("Expected create command envelope")
    }
  }

  func testCreateWarningStaysInJSONAndRendersExactlyOnceToTextStderr() throws {
    let launch = LifecycleCommandLaunch(
      profileID: UUID().uuidString,
      profileName: "Codex",
      agent: "codex"
    )
    let warning = LifecycleCommandWarning(
      code: .managedHookDegraded,
      runtime: "codex",
      message: "Notifier resolver unavailable."
    )
    let response = try CommandResponse(
      ok: true,
      command: "create",
      schemaVersion: "prowl.cli.create.v1",
      data: RawJSON(
        encoding: makeLifecyclePayload(resource: .tab, launch: launch, warnings: [warning])
      )
    )

    let textSocket = temporarySocketPath(suffix: "create-warning-text")
    let (_, text) = try runWithMockServer(
      socketPath: textSocket,
      response: response,
      args: ["create", "tab", "App", "--profile", launch.profileID]
    )
    XCTAssertEqual(text.exitCode, 0)
    XCTAssertEqual(
      text.stderr,
      "warning: [managed_hook_degraded] codex: Notifier resolver unavailable.\n"
    )
    XCTAssertFalse(text.stdout.contains("managed_hook_degraded"))

    let jsonSocket = temporarySocketPath(suffix: "create-warning-json")
    let (_, json) = try runWithMockServer(
      socketPath: jsonSocket,
      response: response,
      args: ["create", "tab", "App", "--profile", launch.profileID, "--json"]
    )
    XCTAssertEqual(json.exitCode, 0)
    XCTAssertEqual(json.stderr, "")
    XCTAssertTrue(json.stdout.contains("managed_hook_degraded"))
  }

  func testCloseShowsItsWarningAndTheProtectedPanes() throws {
    let closed = try CommandResponse(
      ok: true, command: "close", schemaVersion: "prowl.cli.close.v1",
      data: RawJSON(
        encoding: makeLifecyclePayload(
          resource: .pane, warnings: [.init(code: .unseenResult, message: "Nobody viewed the result.")])))
    let (_, success) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "close-warning"), response: closed, args: ["close", "p1", "--no-color"])
    XCTAssertEqual(success.exitCode, 0)
    XCTAssertEqual(success.stderr, "warning: [unseen_result] Nobody viewed the result.\n")

    let refused = CommandResponse(
      ok: false, command: "close", schemaVersion: "prowl.cli.close.v1",
      error: CommandError(
        code: CLIErrorCode.closeProtected, message: "Prowl did not close the pane.",
        details: try RawJSON(
          encoding: CloseProtectedDetails(
            panes: [.init(id: "P1", tabID: "T1", reasons: [.agentActive])],
            workflowSteps: [.init(runID: "R1", step: "review", role: "reviewer", paneID: "P2")]))))
    let (_, failure) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "close-protected"), response: refused, args: ["close", "p1", "--no-color"])
    XCTAssertNotEqual(failure.exitCode, 0)
    XCTAssertTrue(failure.stderr.contains("error [CLOSE_PROTECTED]:"), failure.stderr)
    XCTAssertTrue(failure.stderr.contains("  pane P1: agent_active"), failure.stderr)
    XCTAssertTrue(failure.stderr.contains("  pane P2: workflow run R1, step review, role reviewer"), failure.stderr)
  }

  func testCreateProfileFailsClosedWhenTheAppOmitsLaunchMetadata() throws {
    let socketPath = temporarySocketPath(suffix: "create-profile-version-skew")
    let response = try CommandResponse(
      ok: true,
      command: "create",
      schemaVersion: "prowl.cli.create.v1",
      data: RawJSON(encoding: makeLifecyclePayload(resource: .tab))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["create", "tab", "App", "--profile", "Reviewer", "--json"]
    )

    XCTAssertNotEqual(result.exitCode, 0)
    let output = try jsonObject(from: result.stdout)
    let error = try XCTUnwrap(output["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.createFailed)
    XCTAssertTrue((error["message"] as? String)?.contains("ordinary shell may have been created") == true)
    XCTAssertTrue((error["message"] as? String)?.contains("prowl list") == true)
  }

  func testPromptedCreateFailsClosedWhenTheAppOmitsDispatchMetadata() throws {
    let socketPath = temporarySocketPath(suffix: "create-prompt-dispatch-version-skew")
    let response = try CommandResponse(
      ok: true,
      command: "create",
      schemaVersion: "prowl.cli.create.v1",
      data: RawJSON(
        encoding: makeLifecyclePayload(
          resource: .tab,
          launch: LifecycleCommandLaunch(
            profileID: UUID().uuidString,
            profileName: "Reviewer",
            agent: "claude"
          )
        )
      )
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["create", "tab", "App", "--profile", "Reviewer", "--prompt", "-", "--json"],
      stdinData: Data("Review this change.\n".utf8)
    )

    XCTAssertNotEqual(result.exitCode, 0)
    let output = try jsonObject(from: result.stdout)
    let error = try XCTUnwrap(output["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.createFailed)
    XCTAssertTrue((error["message"] as? String)?.contains("dispatch receipt") == true)
  }

  func testCreatePaneProfilePromptRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "create-pane-profile")
    let launch = LifecycleCommandLaunch(
      profileID: UUID().uuidString,
      profileName: "Reviewer",
      agent: "claude"
    )
    let response = try CommandResponse(
      ok: true,
      command: "create",
      schemaVersion: "prowl.cli.create.v1",
      data: RawJSON(
        encoding: makeLifecyclePayload(
          resource: .pane,
          anchor: makeTabTarget(paneID: "anchor-pane"),
          direction: .right,
          launch: launch,
          dispatch: DispatchPendingRecord(
            id: "dispatch-create-pane",
            createdAt: "2026-08-23T04:00:00.000Z"
          )
        )
      )
    )
    let prompt = "Review the current diff and report only actionable findings.\n"

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: [
        "create", "pane", "p12", "--direction", "right", "--profile", "Reviewer",
        "--prompt", "-", "--background", "--json",
      ],
      stdinData: Data(prompt.utf8)
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .create(let input) = envelope.command {
      XCTAssertEqual(input.launch, CreateLaunchInput(profile: "Reviewer", prompt: prompt))
      XCTAssertTrue(input.background)
    } else {
      XCTFail("Expected create command envelope")
    }
    let output = try jsonObject(from: result.stdout)
    let data = try XCTUnwrap(output["data"] as? [String: Any])
    let outputLaunch = try XCTUnwrap(data["launch"] as? [String: Any])
    XCTAssertEqual(outputLaunch["profile_name"] as? String, "Reviewer")
    XCTAssertEqual(outputLaunch["agent"] as? String, "claude")
    let dispatch = try XCTUnwrap(data["dispatch"] as? [String: Any])
    XCTAssertEqual(dispatch["id"] as? String, "dispatch-create-pane")
    XCTAssertEqual(dispatch["state"] as? String, "pending")
  }

  func testProfilesListRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "profiles-list")
    let profile = ProfilesCommandProfile(
      id: UUID().uuidString,
      name: "Reviewer",
      enabled: true,
      runtime: "claude",
      availability: ProfilesCommandAvailability(status: .available)
    )
    let response = try CommandResponse(
      ok: true,
      command: "profiles",
      schemaVersion: "prowl.cli.profiles.v1",
      data: RawJSON(encoding: ProfilesCommandPayload(count: 1, profiles: [profile]))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["profiles", "list", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .profiles = envelope.command {
      // Expected read-only profile snapshot command.
    } else {
      XCTFail("Expected profiles command envelope")
    }
    let output = try jsonObject(from: result.stdout)
    XCTAssertEqual(output["schema_version"] as? String, "prowl.cli.profiles.v1")
  }

  func testProfilesListRendersAvailability() throws {
    let socketPath = temporarySocketPath(suffix: "profiles-list-human")
    let profile = ProfilesCommandProfile(
      id: UUID().uuidString,
      name: "Reviewer",
      enabled: false,
      runtime: "claude",
      availability: ProfilesCommandAvailability(
        status: .unknown,
        reason: "Availability check has not completed"
      )
    )
    let response = try CommandResponse(
      ok: true,
      command: "profiles",
      schemaVersion: "prowl.cli.profiles.v1",
      data: RawJSON(encoding: ProfilesCommandPayload(count: 1, profiles: [profile]))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["profiles", "list", "--no-color"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertTrue(result.stdout.contains("Reviewer  claude  disabled  unknown"), result.stdout)
    XCTAssertTrue(result.stdout.contains("Availability check has not completed"), result.stdout)
  }

  func testProfilesRuntimesRoundTripsOverSocket() throws {
    let runtime = ProfilesCommandRuntime(
      runtime: "claude",
      name: "Claude Code",
      availability: ProfilesCommandAvailability(status: .available),
      supportsModel: true,
      supportsReasoningEffort: true,
      executionModes: ["standard", "unrestricted"],
      models: [ProfilesCommandModel(id: "opus", reasoningEfforts: ["high"])],
      reasoningEfforts: ["low", "high"]
    )
    let response = try CommandResponse(
      ok: true,
      command: "profiles.runtimes",
      schemaVersion: "prowl.cli.profiles.runtimes.v1",
      data: RawJSON(encoding: ProfilesRuntimesCommandPayload(count: 1, runtimes: [runtime]))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "profiles-runtimes"),
      response: response,
      args: ["profiles", "runtimes", "--no-color"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .profilesRuntimes = envelope.command else {
      return XCTFail("Expected profiles.runtimes command envelope")
    }
    XCTAssertTrue(
      result.stdout.contains("Claude Code  claude  available  model, effort, modes: standard unrestricted"),
      result.stdout)
  }

  func testProfilesAddRoundTripsOverSocket() throws {
    let id = UUID().uuidString
    let profile = ProfilesCommandProfile(
      id: id,
      name: "Reviewer",
      enabled: true,
      runtime: "claude",
      availability: ProfilesCommandAvailability(status: .available),
      model: "opus",
      revision: "cmV2",
      executionMode: "standard",
      effectiveExecutionMode: .standard,
      hasAdvanced: false
    )
    let response = try CommandResponse(
      ok: true,
      command: "profiles.add",
      schemaVersion: "prowl.cli.profiles.add.v1",
      data: RawJSON(encoding: ProfilesWriteCommandPayload(profile: profile, created: true))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "profiles-add"),
      response: response,
      args: ["profiles", "add", "--runtime", "claude", "--name", "Reviewer", "--model", "opus", "--id", id, "--no-color"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .profilesAdd(let input) = envelope.command else {
      return XCTFail("Expected profiles.add command envelope")
    }
    XCTAssertEqual(input, ProfilesAddInput(id: id, name: "Reviewer", runtime: "claude", model: "opus"))
    XCTAssertTrue(result.stdout.contains("added: Reviewer  claude  \(id)"), result.stdout)
    XCTAssertTrue(result.stdout.contains("revision: cmV2"), result.stdout)
  }

  func testProfilesUpdateReportsTheUnrestrictedConfirmation() throws {
    let id = UUID().uuidString
    let response = try CommandResponse(
      ok: false,
      command: "profiles.update",
      schemaVersion: "prowl.cli.profiles.update.v1",
      error: CommandError(
        code: CLIErrorCode.unrestrictedNeedsConfirmation,
        message: "This Agent Profile runs unrestricted. Repeat the request with the confirmation.",
        details: RawJSON(
          encoding: ProfilesUnrestrictedDetails(effectiveExecutionMode: .unrestricted, cause: .executionMode))
      )
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "profiles-update"),
      response: response,
      args: ["profiles", "update", id, "--base-revision", "cmV2", "--execution-mode", "unrestricted", "--json"]
    )

    XCTAssertNotEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .profilesUpdate(let input) = envelope.command else {
      return XCTFail("Expected profiles.update command envelope")
    }
    XCTAssertEqual(input, ProfilesUpdateInput(id: id, baseRevision: "cmV2", executionMode: "unrestricted"))
    let output = try jsonObject(from: result.stdout)
    let error = try XCTUnwrap(output["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, "UNRESTRICTED_NEEDS_CONFIRMATION")
    XCTAssertEqual((error["details"] as? [String: Any])?["cause"] as? String, "execution_mode")
  }

  // MARK: - mission

  func testMissionForceCloseIsNotACommand() throws {
    let result = try runProwl(
      args: ["mission", "close", "m1", "--force"],
      environment: [ProwlSocket.environmentKey: temporarySocketPath(suffix: "mission-close")])
    XCTAssertEqual(result.exitCode, 64)
    XCTAssertTrue(result.stderr.contains("--force"), result.stderr)
  }

  func testMissionStatusRoundTripsOverSocket() throws {
    let mission = MissionStatus(
      id: "m1", name: "Login", state: .running, created: "2026-12-28T00:00:00.000Z",
      worktree: .init(id: "/w/", path: "/w/", root: "/r/", branch: "login"), parent: .init(agentID: nil),
      seats: [.init(name: "lead", profileID: "p")],
      members: [.init(name: "lead", seat: "lead", lead: true, state: .live, agentID: "a", paneID: "x")])
    let response = try CommandResponse(
      ok: true, command: "mission.status", schemaVersion: "prowl.cli.mission.status.v1",
      data: RawJSON(encoding: MissionStatusPayload(missions: [mission])))
    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "mission-status"), response: response,
      args: ["mission", "status", "m1", "--no-color"])
    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .mission(.status("m1")) = envelope.command else { return XCTFail("Expected mission.status") }
    XCTAssertTrue(result.stdout.contains("lead: live, agent a, pane x"), result.stdout)
  }

  func testMissionTimelineRoundTripsOverSocket() throws {
    var event = MissionTimelinePayload.Event(
      sequence: 12, time: "2027-01-02T10:08:08.390Z", kind: "mission.registered", actor: "pane:p123")
    event.actorAgent = .init(agentID: "a123", paneID: "p123", name: "Writer")
    event.missionID = "m123"
    event.missionName = "Fix the build"
    event.text = "Run\nthe tests."
    let response = try CommandResponse(
      ok: true, command: "mission.timeline", schemaVersion: "prowl.cli.mission.timeline.v1",
      data: RawJSON(encoding: MissionTimelinePayload(coordinatorID: "c123", events: [event], next: nil)))
    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "mission-timeline"), response: response,
      args: ["mission", "timeline", "--coordinator", "c123", "--after", "5", "--limit", "1", "--no-color"])
    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .mission(.timeline(let input)) = envelope.command else { return XCTFail("Expected mission.timeline") }
    XCTAssertEqual(input, MissionTimelineInput(coordinatorID: "c123", after: 5, limit: 1))
    XCTAssertTrue(result.stdout.contains("m123  Fix the build  by pane:p123 (Writer, agent a123)\n  Run\n  the tests."))
    XCTAssertFalse(result.stdout.contains("More events"))
  }

  func testMissionLogReportsThatMissionsAreOff() throws {
    let response = CommandResponse(
      ok: false, command: "mission.log", schemaVersion: "prowl.cli.mission.log.v1",
      error: CommandError(code: CLIErrorCode.missionsDisabled, message: "Set PROWL_MISSIONS=1."))
    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "mission-log"), response: response,
      args: ["mission", "log", "m1", "--json"])
    XCTAssertNotEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .mission(.log(let input)) = envelope.command else { return XCTFail("Expected mission.log") }
    XCTAssertEqual(input, MissionLogInput(id: "m1"))
    XCTAssertTrue(result.stdout.contains("MISSIONS_DISABLED"), result.stdout)
  }

  // MARK: - projects and folders

  func testProjectsSuggestRoundTripsOverSocket() throws {
    let response = try CommandResponse(
      ok: true,
      command: "projects.suggest",
      schemaVersion: "prowl.cli.projects.suggest.v1",
      data: RawJSON(
        encoding: ProjectsSuggestCommandPayload(
          count: 1,
          suggestions: [
            ProjectsSuggestion(
              path: "/Users/me/Projects/app", name: "app", parentPath: "/Users/me/Projects",
              modifiedAt: "2026-12-05T08:00:00Z")
          ]
        ))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "projects-suggest"),
      response: response,
      args: ["projects", "suggest", "--no-color"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .projectsSuggest = envelope.command else {
      return XCTFail("Expected projects.suggest command envelope")
    }
    XCTAssertTrue(
      result.stdout.contains("app  /Users/me/Projects/app  2026-12-05T08:00:00Z"), result.stdout)
  }

  func testFoldersListSendsARelativePathAsAnAbsolutePath() throws {
    let cwd = packageRoot.resolvingSymlinksInPath().path
    let response = try CommandResponse(
      ok: true,
      command: "folders.list",
      schemaVersion: "prowl.cli.folders.list.v1",
      data: RawJSON(
        encoding: FoldersListCommandPayload(
          path: "/Users/me",
          home: "/Users/me",
          parentPath: "/Users",
          entries: [
            FoldersListEntry(
              name: "Documents", path: "/Users/me/Documents", isRepository: false, isAccessible: false,
              isHidden: false, alreadyAdded: false, needsMac: true),
            FoldersListEntry(
              name: "app", path: "/Users/me/app", isRepository: true, isAccessible: true,
              isHidden: false, alreadyAdded: true, needsMac: false),
          ],
          omittedCount: 0
        ))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "folders-list"),
      response: response,
      args: ["folders", "list", "Sources/", "--no-color"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .foldersList(let input) = envelope.command else {
      return XCTFail("Expected folders.list command envelope")
    }
    XCTAssertEqual(input, FoldersListInput(path: "\(cwd)/Sources"))
    XCTAssertTrue(result.stdout.contains("  Documents/  protected, not read"), result.stdout)
    XCTAssertTrue(result.stdout.contains("  app/  repository, added"), result.stdout)
  }

  func testProjectsResolveReportsAFolderThatNeedsTheMac() throws {
    let response = try CommandResponse(
      ok: false,
      command: "projects.resolve",
      schemaVersion: "prowl.cli.projects.resolve.v1",
      error: CommandError(
        code: CLIErrorCode.folderNeedsMac,
        message: "/Users/me/Documents is in a location that macOS protects. Add the folder in Prowl on the Mac once.",
        details: RawJSON(encoding: ProjectsFolderNeedsMacDetails(path: "/Users/me/Documents", reason: .denied))
      )
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "projects-resolve"),
      response: response,
      args: ["projects", "resolve", "/Users/me/Documents/app", "--json"]
    )

    XCTAssertNotEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .projectsResolve(let input) = envelope.command else {
      return XCTFail("Expected projects.resolve command envelope")
    }
    XCTAssertEqual(input, ProjectsResolveInput(path: "/Users/me/Documents/app"))
    let output = try jsonObject(from: result.stdout)
    let error = try XCTUnwrap(output["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, "FOLDER_NEEDS_MAC")
    XCTAssertEqual((error["details"] as? [String: Any])?["path"] as? String, "/Users/me/Documents")
  }

  func testProjectsAddRoundTripsOverSocket() throws {
    let response = try CommandResponse(
      ok: true,
      command: "projects.add",
      schemaVersion: "prowl.cli.projects.add.v1",
      data: RawJSON(
        encoding: ProjectsCommandProject(
          requestedPath: "/Users/me/Projects/app/Sources",
          root: "/Users/me/Projects/app",
          name: "app",
          kind: "git",
          alreadyAdded: false,
          worktreeID: "/Users/me/Projects/app"
        ))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "projects-add"),
      response: response,
      args: [
        "projects", "add", "/Users/me/Projects/app/Sources", "--expected-root", "/Users/me/Projects/app",
        "--no-color",
      ]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .projectsAdd(let input) = envelope.command else {
      return XCTFail("Expected projects.add command envelope")
    }
    XCTAssertEqual(
      input, ProjectsAddInput(path: "/Users/me/Projects/app/Sources", expectedRoot: "/Users/me/Projects/app"))
    XCTAssertTrue(result.stdout.contains("added: app  git  /Users/me/Projects/app"), result.stdout)
    XCTAssertTrue(result.stdout.contains("worktree: /Users/me/Projects/app"), result.stdout)
  }

  // MARK: - worktree

  func testWorktreeCreateRoundTripsOverSocket() throws {
    let response = try CommandResponse(
      ok: true,
      command: "worktree.create",
      schemaVersion: "prowl.cli.worktree.create.v1",
      data: RawJSON(
        encoding: WorktreeCreateCommandPayload(
          worktree: ListCommandWorktree(
            id: "/Users/me/Projects/app-worktrees/feature/x/",
            name: "feature/x",
            path: "/Users/me/Projects/app-worktrees/feature/x/",
            rootPath: "/Users/me/Projects/app/",
            kind: .git
          ),
          baseRef: "origin/main",
          warnings: [WorktreeCommandWarning(code: .fetchFailed, message: "git fetch failed: network unreachable")]
        ))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "worktree-create"),
      response: response,
      args: [
        "worktree", "create", "/Users/me/Projects/app", "--branch", "feature/x", "--base", "origin/main", "--fetch",
        "--no-color",
      ]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .worktreeCreate(let input) = envelope.command else {
      return XCTFail("Expected worktree.create command envelope")
    }
    XCTAssertEqual(
      input,
      WorktreeCreateInput(
        repository: "/Users/me/Projects/app", branch: "feature/x", base: "origin/main", fetch: true))
    XCTAssertTrue(
      result.stdout.contains("created: app:feature/x  /Users/me/Projects/app-worktrees/feature/x/"), result.stdout)
    XCTAssertTrue(result.stdout.contains("id: /Users/me/Projects/app-worktrees/feature/x/"), result.stdout)
    XCTAssertTrue(result.stdout.contains("base: origin/main"), result.stdout)
    XCTAssertTrue(
      result.stderr.contains("warning: [fetch_failed] git fetch failed: network unreachable"), result.stderr)
  }

  func testWorktreeCreateJSONKeepsTheResponseOfTheApp() throws {
    let response = try CommandResponse(
      ok: true,
      command: "worktree.create",
      schemaVersion: "prowl.cli.worktree.create.v1",
      data: RawJSON(
        encoding: WorktreeCreateCommandPayload(
          worktree: ListCommandWorktree(
            id: "/Users/me/Projects/app-worktrees/swift-otter/",
            name: "swift-otter",
            path: "/Users/me/Projects/app-worktrees/swift-otter/",
            rootPath: "/Users/me/Projects/app/",
            kind: .git
          )))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "worktree-create-json"),
      response: response,
      args: ["worktree", "create", "app", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .worktreeCreate(let input) = envelope.command else {
      return XCTFail("Expected worktree.create command envelope")
    }
    XCTAssertEqual(input, WorktreeCreateInput(repository: "app"))
    let decoded = try JSONDecoder().decode(CommandResponse.self, from: Data(result.stdout.utf8))
    let payload = try XCTUnwrap(decoded.data).decode(as: WorktreeCreateCommandPayload.self)
    XCTAssertEqual(payload.worktree.id, "/Users/me/Projects/app-worktrees/swift-otter/")
    XCTAssertNil(payload.baseRef)
    XCTAssertNil(payload.warnings)
    XCTAssertEqual(result.stderr, "")
  }

  func testWorktreeCreateErrorsKeepTheirCodeAndShowTheirDetails() throws {
    let failed = CommandResponse(
      ok: false,
      command: "worktree.create",
      schemaVersion: "prowl.cli.worktree.create.v1",
      error: CommandError(
        code: CLIErrorCode.worktreeCreateFailed,
        message: "git could not create the worktree.",
        details: try RawJSON(
          encoding: WorktreeOutputTailDetails(
            outputTail: ["Preparing worktree", "fatal: could not create leading directories"], keptBranch: "topic"))
      )
    )
    let (_, failedResult) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "worktree-create-failed"),
      response: failed,
      args: ["worktree", "create", "app", "--no-color"]
    )
    XCTAssertNotEqual(failedResult.exitCode, 0)
    XCTAssertTrue(
      failedResult.stderr.contains("error [WORKTREE_CREATE_FAILED]: git could not create the worktree."),
      failedResult.stderr)
    XCTAssertTrue(failedResult.stderr.contains("  fatal: could not create leading directories"), failedResult.stderr)
    XCTAssertTrue(failedResult.stderr.contains("  kept branch: topic"), failedResult.stderr)

    let ambiguous = CommandResponse(
      ok: false,
      command: "worktree.create",
      schemaVersion: "prowl.cli.worktree.create.v1",
      error: CommandError(
        code: CLIErrorCode.targetNotUnique,
        message: "'main' names 2 repositories. Use one of these ids: /Users/me/a/, /Users/me/b/",
        details: try RawJSON(
          encoding: WorktreeCandidatesDetails(candidates: [
            .init(id: "/Users/me/a/", name: "a", path: "/Users/me/a/"),
            .init(id: "/Users/me/b/", name: "b", path: "/Users/me/b/"),
          ]))
      )
    )
    let (_, ambiguousResult) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "worktree-create-ambiguous"),
      response: ambiguous,
      args: ["worktree", "create", "main", "--json"]
    )
    XCTAssertNotEqual(ambiguousResult.exitCode, 0)
    let decoded = try JSONDecoder().decode(CommandResponse.self, from: Data(ambiguousResult.stdout.utf8))
    XCTAssertEqual(decoded.error?.code, CLIErrorCode.targetNotUnique)
    XCTAssertEqual(
      try decoded.error?.details?.decode(as: WorktreeCandidatesDetails.self).candidates.map(\.id),
      ["/Users/me/a/", "/Users/me/b/"])

    let created = CommandResponse(
      ok: false,
      command: "worktree.create",
      schemaVersion: "prowl.cli.worktree.create.v1",
      error: CommandError(
        code: CLIErrorCode.worktreeCreateFailed,
        message: "The worktree exists, but Prowl did not load it in time.",
        details: try RawJSON(
          encoding: WorktreeCreatedDetails(path: "/Users/me/Projects/app-worktrees/swift-otter/", name: "swift-otter"))
      )
    )
    let (_, createdResult) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "worktree-create-not-loaded"),
      response: created,
      args: ["worktree", "create", "app", "--no-color"]
    )
    XCTAssertNotEqual(createdResult.exitCode, 0)
    XCTAssertTrue(
      createdResult.stderr.contains("  worktree: swift-otter  /Users/me/Projects/app-worktrees/swift-otter/"),
      createdResult.stderr)
    XCTAssertFalse(createdResult.stderr.contains("  id: "), createdResult.stderr)

    // A remote worktree shows with its host, and with its id when the app has it.
    let remoteID = "ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/app-worktrees/topic"
    let remoteCreated = CommandResponse(
      ok: false,
      command: "worktree.create",
      schemaVersion: "prowl.cli.worktree.create.v1",
      error: CommandError(
        code: CLIErrorCode.worktreeCreateFailed,
        message: "git created the worktree at mini:/srv/app-worktrees/topic, but its first tab did not open in time.",
        details: try RawJSON(
          encoding: WorktreeCreatedDetails(
            path: "/srv/app-worktrees/topic", name: "topic", id: remoteID,
            host: ListCommandHost(profileID: "5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42", label: "mini")))
      )
    )
    let (_, remoteResult) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "worktree-create-remote-no-tab"),
      response: remoteCreated,
      args: ["worktree", "create", "mini:/srv/app", "--no-color"]
    )
    XCTAssertNotEqual(remoteResult.exitCode, 0)
    XCTAssertTrue(
      remoteResult.stderr.contains("  worktree: topic  mini:/srv/app-worktrees/topic"), remoteResult.stderr)
    XCTAssertTrue(remoteResult.stderr.contains("  id: \(remoteID)"), remoteResult.stderr)
  }

  func testWorktreeListRoundTripsOverSocket() throws {
    let host = ListCommandHost(profileID: "5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42", label: "mini")
    let response = try CommandResponse(
      ok: true,
      command: "worktree.list",
      schemaVersion: "prowl.cli.worktree.list.v1",
      data: RawJSON(
        encoding: WorktreeListCommandPayload(items: [
          WorktreeListItem(
            worktree: ListCommandWorktree(
              id: "/Users/me/Projects/app/", name: "main", path: "/Users/me/Projects/app/",
              rootPath: "/Users/me/Projects/app/", kind: .git),
            isMain: true),
          WorktreeListItem(
            worktree: ListCommandWorktree(
              id: "/Users/me/Projects/app-worktrees/feature/x/", name: "feature/x",
              path: "/Users/me/Projects/app-worktrees/feature/x/", rootPath: "/Users/me/Projects/app/", kind: .git),
            isMain: false),
          WorktreeListItem(
            worktree: ListCommandWorktree(
              id: "/Users/me/Projects/app-worktrees/old/", name: "old", path: "/Users/me/Projects/app-worktrees/old/",
              rootPath: "/Users/me/Projects/app/", kind: .git),
            isMain: false, archivedAt: "2026-12-05T08:00:00Z"),
          WorktreeListItem(
            worktree: ListCommandWorktree(
              id: "ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/lib", name: "main", path: "/srv/lib",
              rootPath: "/srv/lib", kind: .git, host: host),
            isMain: true),
        ]))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "worktree-list"),
      response: response,
      args: ["worktree", "list", "app", "--include-archived", "--no-color"]
    )

    XCTAssertEqual(result.exitCode, 0, result.stderr)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .worktreeList(let input) = envelope.command else {
      return XCTFail("Expected worktree.list command envelope")
    }
    XCTAssertEqual(input, WorktreeListInput(repository: "app", includeArchived: true))
    XCTAssertEqual(
      result.stdout,
      """
      app:main  /Users/me/Projects/app/  main
      app:feature/x  /Users/me/Projects/app-worktrees/feature/x/
      app:old  /Users/me/Projects/app-worktrees/old/  archived 2026-12-05T08:00:00Z
      lib:main  mini:/srv/lib  main

      """)
    XCTAssertEqual(result.stderr, "")
  }

  func testWorktreeListJSONKeepsTheResponseOfTheApp() throws {
    let response = try CommandResponse(
      ok: true,
      command: "worktree.list",
      schemaVersion: "prowl.cli.worktree.list.v1",
      data: RawJSON(
        encoding: WorktreeListCommandPayload(items: [
          WorktreeListItem(
            worktree: ListCommandWorktree(
              id: "/Users/me/Projects/app/", name: "main", path: "/Users/me/Projects/app/",
              rootPath: "/Users/me/Projects/app/", kind: .git),
            isMain: true)
        ]))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "worktree-list-json"),
      response: response,
      args: ["worktree", "list", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .worktreeList(let input) = envelope.command else {
      return XCTFail("Expected worktree.list command envelope")
    }
    XCTAssertEqual(input, WorktreeListInput())
    let object = try jsonObject(from: result.stdout)
    XCTAssertEqual(object["schema_version"] as? String, "prowl.cli.worktree.list.v1")
    let data = try XCTUnwrap(object["data"] as? [String: Any])
    XCTAssertEqual(data["count"] as? Int, 1)
    let items = try XCTUnwrap(data["items"] as? [[String: Any]])
    XCTAssertEqual(items.first?["is_main"] as? Bool, true)
    XCTAssertEqual(items.first?["archived"] as? Bool, false)
    XCTAssertNil(items.first?["archived_at"])
    XCTAssertEqual(result.stderr, "")
  }

  /// An empty list prints a sentence, never an empty line.
  func testAnEmptyWorktreeListPrintsASentence() throws {
    let response = try CommandResponse(
      ok: true, command: "worktree.list", schemaVersion: "prowl.cli.worktree.list.v1",
      data: RawJSON(encoding: WorktreeListCommandPayload(items: [])))

    let (_, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "worktree-list-empty"),
      response: response,
      args: ["worktree", "list", "--no-color"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertEqual(result.stdout, "No worktrees found.\n")
  }

  func testWorktreeListErrorsShowTheirCandidates() throws {
    let response = CommandResponse(
      ok: false, command: "worktree.list", schemaVersion: "prowl.cli.worktree.list.v1",
      error: CommandError(
        code: CLIErrorCode.targetNotUnique,
        message: "'main' matches 2 repositories. Use one of these ids: /a/, /b/",
        details: try RawJSON(
          encoding: WorktreeCandidatesDetails(candidates: [
            .init(id: "/a/", name: "a", path: "/a/"), .init(id: "/b/", name: "b", path: "/b/"),
          ]))))

    let (_, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "worktree-list-not-unique"),
      response: response,
      args: ["worktree", "list", "main", "--no-color"]
    )

    XCTAssertNotEqual(result.exitCode, 0)
    XCTAssertTrue(result.stderr.contains("error [TARGET_NOT_UNIQUE]:"), result.stderr)
    XCTAssertTrue(result.stderr.contains("  a  /a/"), result.stderr)
    XCTAssertTrue(result.stderr.contains("  b  /b/"), result.stderr)
  }

  func testWorktreeListRejectsABlankRepositoryBeforeTransport() throws {
    let result = try runProwl(args: ["worktree", "list", " ", "--json"])

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "worktree.list")
    XCTAssertEqual(payload["schema_version"] as? String, "prowl.cli.worktree.list.v1")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidArgument)
  }

  func testWorktreeArchiveRoundTripsOverSocket() throws {
    let response = try CommandResponse(
      ok: true,
      command: "worktree.archive",
      schemaVersion: "prowl.cli.worktree.archive.v1",
      data: RawJSON(
        encoding: WorktreeArchiveCommandPayload(
          worktree: ListCommandWorktree(
            id: "/Users/me/Projects/app-worktrees/feature/x/",
            name: "feature/x",
            path: "/Users/me/Projects/app-worktrees/feature/x/",
            rootPath: "/Users/me/Projects/app/",
            kind: .git
          ),
          warnings: [
            WorktreeCommandWarning(code: .alreadyArchived, message: "The worktree was archived before this command.")
          ]
        ))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "worktree-archive"),
      response: response,
      args: ["worktree", "archive", "/Users/me/Projects/app-worktrees/feature/x", "--force", "--no-color"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .worktreeArchive(let input) = envelope.command else {
      return XCTFail("Expected worktree.archive command envelope")
    }
    XCTAssertEqual(
      input, WorktreeArchiveInput(worktree: "/Users/me/Projects/app-worktrees/feature/x", force: true))
    XCTAssertTrue(
      result.stdout.contains("archived: app:feature/x  /Users/me/Projects/app-worktrees/feature/x/"), result.stdout)
    XCTAssertTrue(
      result.stderr.contains("warning: [already_archived] The worktree was archived before this command."),
      result.stderr)
  }

  func testWorktreeArchiveErrorsShowTheirDetails() throws {
    func run(_ error: CommandError, suffix: String, json: Bool = false) throws -> CommandResult {
      let response = CommandResponse(
        ok: false, command: "worktree.archive", schemaVersion: "prowl.cli.worktree.archive.v1", error: error)
      let (_, result) = try runWithMockServer(
        socketPath: temporarySocketPath(suffix: suffix),
        response: response,
        args: ["worktree", "archive", "topic"] + (json ? ["--json"] : ["--no-color"])
      )
      XCTAssertNotEqual(result.exitCode, 0)
      return result
    }

    let protected = try run(
      CommandError(
        code: CLIErrorCode.worktreeProtected,
        message: "The archive would close 1 pane with work that Prowl protects. Use --force to archive.",
        details: try RawJSON(
          encoding: WorktreeProtectedDetails(panes: [
            .init(
              id: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764", tabID: "2FC00CF0-3974-4E1B-BEF8-7A08A8E3B7C0",
              reasons: [.agentActive, .longRunningCommand])
          ]))),
      suffix: "worktree-archive-protected")
    XCTAssertTrue(protected.stderr.contains("error [WORKTREE_PROTECTED]:"), protected.stderr)
    XCTAssertTrue(
      protected.stderr.contains("  pane 6E1A2A10-D99F-4E3F-920C-D93AA3C05764: agent_active, long_running_command"),
      protected.stderr)

    let script = try run(
      CommandError(
        code: CLIErrorCode.archiveScriptFailed,
        message: "The archive script failed. The worktree is not archived.",
        details: try RawJSON(encoding: WorktreeOutputTailDetails(outputTail: ["step 1", "boom"]))),
      suffix: "worktree-archive-script")
    XCTAssertTrue(script.stderr.contains("error [ARCHIVE_SCRIPT_FAILED]:"), script.stderr)
    XCTAssertTrue(script.stderr.contains("  boom"), script.stderr)

    let busy = try run(
      CommandError(
        code: CLIErrorCode.worktreeBusy, message: "The worktree is being deleted.",
        details: try RawJSON(encoding: WorktreeBusyDetails(reason: .deleting))),
      suffix: "worktree-archive-busy", json: true)
    let decoded = try JSONDecoder().decode(CommandResponse.self, from: Data(busy.stdout.utf8))
    XCTAssertEqual(decoded.error?.code, CLIErrorCode.worktreeBusy)
    XCTAssertEqual(try decoded.error?.details?.decode(as: WorktreeBusyDetails.self).reason, .deleting)

    let archived = try run(
      CommandError(
        code: CLIErrorCode.worktreeArchiveFailed,
        message: "Prowl archived the worktree, but its terminals did not close in time.",
        details: try RawJSON(
          encoding: WorktreeArchivedDetails(
            id: "ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/wt", path: "/srv/wt", name: "topic",
            host: ListCommandHost(profileID: "5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42", label: "mini")))),
      suffix: "worktree-archive-not-settled")
    XCTAssertTrue(archived.stderr.contains("  worktree: topic  mini:/srv/wt"), archived.stderr)
    XCTAssertTrue(
      archived.stderr.contains("  id: ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/wt"), archived.stderr)
  }

  // MARK: - canvas

  func testCanvasLayoutRoundTripsOverSocket() throws {
    let response = try CommandResponse(
      ok: true,
      command: "canvas",
      schemaVersion: "prowl.cli.canvas.v1",
      data: RawJSON(encoding: CanvasCommandPayload(action: .layout, showing: true, layout: "tile", cardCount: 4))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "canvas-layout"),
      response: response,
      args: ["canvas", "layout", "tile", "--show", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .canvas(let input) = envelope.command else {
      return XCTFail("Expected canvas command envelope")
    }
    XCTAssertEqual(input.action, .layout)
    XCTAssertEqual(input.layout, .tile)
    XCTAssertTrue(input.show)
    let output = try jsonObject(from: result.stdout)
    XCTAssertEqual(output["schema_version"] as? String, "prowl.cli.canvas.v1")
  }

  func testCanvasStatusRendersOneLine() throws {
    let response = try CommandResponse(
      ok: true,
      command: "canvas",
      schemaVersion: "prowl.cli.canvas.v1",
      data: RawJSON(encoding: CanvasCommandPayload(action: .status, showing: false, layout: nil, cardCount: 1))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "canvas-status"),
      response: response,
      args: ["canvas", "status", "--no-color"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .canvas(let input) = envelope.command else {
      return XCTFail("Expected canvas command envelope")
    }
    XCTAssertEqual(input.action, .status)
    XCTAssertTrue(result.stdout.contains("Canvas  hidden  layout: not set  1 card"), result.stdout)
  }

  func testCanvasErrorKeepsTheCanvasSchemaVersion() throws {
    let response = CommandResponse(
      ok: false,
      command: "canvas",
      schemaVersion: "prowl.cli.canvas.v1",
      error: CommandError(code: CLIErrorCode.canvasNotShowing, message: "Canvas is not showing.")
    )

    let (_, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "canvas-error"),
      response: response,
      args: ["canvas", "fit", "--json"]
    )

    XCTAssertNotEqual(result.exitCode, 0)
    let output = try jsonObject(from: result.stdout)
    XCTAssertEqual((output["error"] as? [String: Any])?["code"] as? String, "CANVAS_NOT_SHOWING")
  }

  // MARK: - workflow

  private func withWorkflowFile(_ yaml: String, _ body: (URL, String) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: "prowl-workflow-cli-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appending(path: "flow.pwlworkflow")
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
    try Data(yaml.utf8).write(to: file.appending(path: "workflow.yaml"))
    try body(file, directory.appending(path: "missing.sock").path(percentEncoded: false))
  }

  func testWorkflowValidateIsLocalOnlyAndReportsAValidFile() throws {
    try withWorkflowFile(WorkflowFixtures.minimal(id: "demo")) { file, socketPath in
      let environment = [ProwlSocket.environmentKey: socketPath]
      let result = try runProwl(
        args: ["workflow", "validate", file.path(percentEncoded: false), "--json"], environment: environment)
      XCTAssertEqual(result.exitCode, 0, result.stderr)
      try assertResponseMatchesSchema(Data(result.stdout.utf8))
      let output = try jsonObject(from: result.stdout)
      XCTAssertEqual(output["command"] as? String, "workflow")
      XCTAssertEqual(output["schema_version"] as? String, "prowl.cli.workflow.v1")
      let data = try XCTUnwrap(output["data"] as? [String: Any])
      XCTAssertEqual(data["action"] as? String, "validate")
      XCTAssertEqual(data["valid"] as? Bool, true)
      XCTAssertEqual((data["workflow"] as? [String: Any])?["id"] as? String, "demo")
      XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath), "The command never touches the socket")

      let text = try runProwl(
        args: ["workflow", "validate", file.path(percentEncoded: false), "--no-color"], environment: environment)
      XCTAssertEqual(text.exitCode, 0, text.stderr)
      XCTAssertTrue(text.stdout.contains("OK"), text.stdout)
    }
  }

  func testWorkflowValidateFailsWithDiagnosticsForAnInvalidFile() throws {
    let yaml = WorkflowFixtures.minimal(id: "demo", extraSteps: "  - id: b\n    close: ghost")
    try withWorkflowFile(yaml) { file, socketPath in
      let environment = [ProwlSocket.environmentKey: socketPath]
      let result = try runProwl(
        args: ["workflow", "validate", file.path(percentEncoded: false), "--json"], environment: environment)
      XCTAssertEqual(result.exitCode, 1)
      try assertResponseMatchesSchema(Data(result.stdout.utf8))
      let output = try jsonObject(from: result.stdout)
      XCTAssertEqual(output["ok"] as? Bool, false)
      let error = try XCTUnwrap(output["error"] as? [String: Any])
      XCTAssertEqual(error["code"] as? String, "WORKFLOW_INVALID")
      let details = try XCTUnwrap(error["details"] as? [String: Any])
      let diagnostics = try XCTUnwrap(details["diagnostics"] as? [[String: Any]])
      XCTAssertEqual(diagnostics.map { $0["code"] as? String }, ["undefined_role"])
      XCTAssertEqual(diagnostics.first?["line"] as? Int, 12)

      let text = try runProwl(
        args: ["workflow", "validate", file.path(percentEncoded: false), "--no-color"], environment: environment)
      XCTAssertEqual(text.exitCode, 1)
      XCTAssertTrue(text.stdout.contains("error[undefined_role]"), text.stdout)
      XCTAssertTrue(text.stdout.contains("INVALID"), text.stdout)
    }
  }

  func testWorkflowSchemaPrintsTheDefinitionSchema() throws {
    let result = try runProwl(args: ["workflow", "schema", "--json"])
    XCTAssertEqual(result.exitCode, 0, result.stderr)
    try assertResponseMatchesSchema(Data(result.stdout.utf8))
    let data = try XCTUnwrap(try jsonObject(from: result.stdout)["data"] as? [String: Any])
    XCTAssertEqual(data["action"] as? String, "schema")
    let schema = try XCTUnwrap(data["schema"] as? [String: Any])
    XCTAssertEqual(schema["$id"] as? String, WorkflowJSONSchema.identifier)

    let text = try runProwl(args: ["workflow", "schema"])
    XCTAssertEqual(text.exitCode, 0, text.stderr)
    let printed = try jsonObject(from: text.stdout)
    XCTAssertEqual(printed["$id"] as? String, WorkflowJSONSchema.identifier)
  }

  func testWorkflowListRoundTripsThroughTheSocket() throws {
    let socketPath = temporarySocketPath(suffix: "workflow-list")
    let payload = WorkflowCommandPayload.list(
      WorkflowListPayload(
        worktree: WorkflowListWorktree(id: "wt", name: "main", path: "/Projects/App", rootPath: "/Projects/App"),
        sources: WorkflowListSources(bundle: nil, user: "/Users/me/.prowl/workflows", repo: "/Projects/App/.prowl/workflows"),
        workflows: [
          WorkflowListEntry(
            id: "demo", name: "Demo", description: nil, scope: .repo, path: "/Projects/App/.prowl/workflows/demo.yaml",
            enabled: true, valid: true, errors: 0, warnings: 1, shadowed: false)
        ]))
    let response = try CommandResponse(
      ok: true, command: "workflow", schemaVersion: "prowl.cli.workflow.v1", data: RawJSON(encoding: payload))

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath, response: response, args: ["workflow", "list", "main", "--json"])
    XCTAssertEqual(result.exitCode, 0, result.stderr)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .workflow(let input) = envelope.command else { return XCTFail("Expected a workflow envelope") }
    XCTAssertEqual(input.action, .list)
    XCTAssertEqual(input.target, .auto("main"))
    let output = try jsonObject(from: result.stdout)
    XCTAssertEqual(output["schema_version"] as? String, "prowl.cli.workflow.v1")

    let text = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "workflow-list-text"), response: response,
      args: ["workflow", "list", "--no-color"]).1
    XCTAssertEqual(text.exitCode, 0, text.stderr)
    XCTAssertTrue(text.stdout.contains("demo"), text.stdout)
    XCTAssertTrue(text.stdout.contains("[repo]"), text.stdout)
    XCTAssertTrue(text.stdout.contains("1 warning(s)"), text.stdout)
  }

  func testWorkflowDeliverAcceptsSixteenMiBWithJSONEscaping() throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let body = Data(repeating: 10, count: WorkflowSizeLimits.payload)
    try body.write(to: file)
    let response = CommandResponse(
      ok: false, command: "workflow", schemaVersion: "prowl.cli.workflow.v1",
      error: .init(code: "STEP_NOT_EXPECTING", message: "No assigned task."))
    let (request, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "workflow-large-deliver"), response: response,
      args: ["workflow", "deliver", "--file", file.path, "--json"])
    XCTAssertEqual(result.exitCode, 1)
    XCTAssertGreaterThan(request.count, 32 * 1024 * 1024)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: request)
    guard case .workflow(let input) = envelope.command else { return XCTFail("Expected workflow input") }
    XCTAssertEqual(input.body?.utf8.count, body.count)
  }

  func testWorkflowReadRoundTripsPagedContentWithoutAToken() throws {
    let runID = UUID().uuidString
    let payload = WorkflowCommandPayload.read(WorkflowContentPayload(
      run: runID, invocation: 3, role: "author", step: "brief", resource: "resource-1",
      body: "AA==", encoding: "base64", resources: [.init(id: "resource-1", name: "deliveries/brief.md")],
      offset: 4, nextOffset: 5, totalBytes: 8))
    let response = try CommandResponse(
      ok: true, command: "workflow", schemaVersion: "prowl.cli.workflow.v1", data: RawJSON(encoding: payload))
    let (request, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "workflow-read"), response: response,
      args: ["workflow", "read", "resource-1", "--run", runID, "--invocation", "3", "--offset", "4", "--json"])
    XCTAssertEqual(result.exitCode, 0, result.stderr)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: request)
    guard case .workflow(let input) = envelope.command else { return XCTFail("Expected workflow input") }
    XCTAssertEqual(input.action, .read)
    XCTAssertEqual(input.runID, runID)
    XCTAssertEqual(input.invocation, 3)
    XCTAssertEqual(input.contentResource, "resource-1")
    XCTAssertEqual(input.contentOffset, 4)
    XCTAssertNil(input.token)
    let output = try jsonObject(from: result.stdout)
    let content = try XCTUnwrap(output["data"] as? [String: Any])
    XCTAssertEqual(content["body"] as? String, "AA==")
    XCTAssertEqual(content["encoding"] as? String, "base64")
    XCTAssertEqual(content["next_offset"] as? Int, 5)
    XCTAssertEqual(content["total_bytes"] as? Int, 8)
  }

  func testWorkflowRunAndDeliverRoundTripThroughTheSocket() throws {
    let output = WorkflowDeliveryRecordPayload(
      name: "brief", ordinal: 1, path: "/Projects/App/.prowl/workflow-runs/R/deliveries/brief.1.md",
      latestPath: "/Projects/App/.prowl/workflow-runs/R/deliveries/brief.md", verdict: nil,
      deliveredAt: "2026-08-30T01:02:03.000Z")
    let run = WorkflowRunPayload(
      id: "0BADCAFE-0000-4000-8000-000000000042",
      workflow: WorkflowIdentity(id: "review", name: "Review"),
      scope: .repo,
      definitionPath: "/Projects/App/.prowl/workflows/review.yaml",
      source: .live,
      status: WorkflowRunStatusPayload(state: "running"),
      step: "brief",
      role: "author",
      worktree: WorkflowRunWorktreePayload(id: "wt", name: "feature", branch: "feat/x", path: "/Projects/App"),
      runDirectory: "/Projects/App/.prowl/workflow-runs/R",
      bindings: [
        "author": WorkflowBindingPayload(
          source: .current,
          pane: WorkflowPaneBindingPayload(
            id: "00000000-0000-0000-0000-000000000001", tabID: nil, handle: "p1", displayName: "Claude Code",
            agent: "claude"))
      ],
      activation: WorkflowActivationPayload(
        ordinal: 1, step: "brief", role: "author", state: "waiting", dispatchID: "d-1", delivery: "brief",
        expect: WorkflowExpectationPayload(
          format: .markdown, sections: ["## Scope"], verdicts: nil, strict: false,
          completion: ["PROWL_WORKFLOW_TOKEN=T prowl workflow deliver -"]),
        deadline: nil),
      deliveries: [:],
      startedAt: "2026-08-30T01:00:00.000Z",
      updatedAt: "2026-08-30T01:00:00.000Z",
      finishedAt: nil,
      selfInitiated: WorkflowSelfInitiatedPayload(
        line: "[Prowl] Read /Projects/App/.prowl/workflow-runs/R/prompts/brief.1.md and follow it — finish with: PROWL_WORKFLOW_TOKEN=T prowl workflow deliver -",
        promptPath: "/Projects/App/.prowl/workflow-runs/R/prompts/brief.1.md",
        completion: ["PROWL_WORKFLOW_TOKEN=T prowl workflow deliver -"]))
    let runResponse = try CommandResponse(
      ok: true, command: "workflow", schemaVersion: "prowl.cli.workflow.v1",
      data: RawJSON(encoding: WorkflowCommandPayload.run(run)))
    let (runRequest, runResult) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "workflow-run"), response: runResponse,
      args: ["workflow", "run", "review", "p3", "--role", "reviewer=Codex", "--input", "rounds=2", "--skip", "x", "--json"])
    XCTAssertEqual(runResult.exitCode, 0, runResult.stderr)
    let runEnvelope = try JSONDecoder().decode(CommandEnvelope.self, from: runRequest)
    guard case .workflow(let runInput) = runEnvelope.command else { return XCTFail("Expected a workflow envelope") }
    XCTAssertEqual(runInput.action, .run)
    XCTAssertEqual(runInput.workflow, "review")
    XCTAssertEqual(runInput.target, .auto("p3"))
    XCTAssertEqual(runInput.roleBindings, ["reviewer=Codex"])
    XCTAssertEqual(runInput.inputValues, ["rounds=2"])
    XCTAssertEqual(runInput.skippedSteps, ["x"])
    let (actionRequest, actionResult) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "workflow-test-action"), response: runResponse,
      args: ["workflow", "test-action", "review", "local:count", "p3", "--input-json", "{\"count\":3}", "--json"])
    XCTAssertEqual(actionResult.exitCode, 0, actionResult.stderr)
    let actionEnvelope = try JSONDecoder().decode(CommandEnvelope.self, from: actionRequest)
    guard case .workflow(let actionInput) = actionEnvelope.command else { return XCTFail("Expected workflow input") }
    XCTAssertEqual(actionInput.testAction, "local:count")
    XCTAssertEqual(actionInput.actionInputs, ["count": .integer(3)])
    XCTAssertEqual(actionInput.target, .auto("p3"))
    let runOutput = try jsonObject(from: runResult.stdout)
    XCTAssertEqual(((runOutput["data"] as? [String: Any])?["self_initiated"] as? [String: Any])?["prompt_path"] as? String,
      "/Projects/App/.prowl/workflow-runs/R/prompts/brief.1.md")
    let runText = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "workflow-run-text"), response: runResponse,
      args: ["workflow", "run", "review", "--no-color"]).1
    XCTAssertEqual(runText.exitCode, 0, runText.stderr)
    XCTAssertTrue(runText.stdout.contains("Run: 0BADCAFE-0000-4000-8000-000000000042"), runText.stdout)
    XCTAssertTrue(runText.stdout.contains("Follow this line yourself"), runText.stdout)

    let deliverResponse = try CommandResponse(
      ok: true, command: "workflow", schemaVersion: "prowl.cli.workflow.v1",
      data: RawJSON(
        encoding: WorkflowCommandPayload.deliver(
          WorkflowDeliverPayload(
            run: run,
            delivery: WorkflowDeliveryPayload(
              state: .provisional, ordinal: 1, step: "brief", role: "author", record: output,
              warnings: [WorkflowDeliveryWarningPayload(code: "missing_sections", message: "missing section(s) ## Claims")])
          ))))
    let (deliverRequest, deliverResult) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "workflow-deliver"), response: deliverResponse,
      args: ["workflow", "deliver", "-", "--verdict", "clean", "--json"],
      stdinData: Data("## Scope\nOnly the scope.\n".utf8),
      environment: [WorkflowSchema.tokenEnvironmentKey: "T"])
    XCTAssertEqual(deliverResult.exitCode, 0, deliverResult.stderr)
    let deliverEnvelope = try JSONDecoder().decode(CommandEnvelope.self, from: deliverRequest)
    guard case .workflow(let deliverInput) = deliverEnvelope.command else { return XCTFail("Expected a workflow envelope") }
    XCTAssertEqual(deliverInput.action, .deliver)
    XCTAssertEqual(deliverInput.body, "## Scope\nOnly the scope.\n")
    XCTAssertEqual(deliverInput.verdict, "clean")
    XCTAssertEqual(deliverInput.token, "T", "the token comes from the environment the step handed out")
    XCTAssertNil(deliverInput.runID)
    XCTAssertFalse(deliverInput.force)
    let deliverText = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "workflow-deliver-text"), response: deliverResponse,
      args: ["workflow", "deliver", "-", "--no-color"], stdinData: Data("x".utf8)).1
    XCTAssertEqual(deliverText.exitCode, 0, deliverText.stderr)
    XCTAssertTrue(deliverText.stdout.contains("Provisional"), deliverText.stdout)
    XCTAssertTrue(deliverText.stdout.contains("missing_sections"), deliverText.stdout)

    let noStdin = try runProwl(args: ["workflow", "deliver", "-"], environment: [ProwlSocket.environmentKey: "/nonexistent.sock"])
    XCTAssertNotEqual(noStdin.exitCode, 0)
  }

  // MARK: - skills (local-only)

  func testSkillsListIsLocalOnlyAndValidatesAgainstSchema() throws {
    try withSkillsFixture { fixture in
      let result = try runProwl(args: ["skills", "list", "--json"], environment: fixture.environment)

      XCTAssertEqual(result.exitCode, 0, result.stderr)
      XCTAssertEqual(result.stderr, "")
      try assertResponseMatchesSchema(Data(result.stdout.utf8))
      let output = try jsonObject(from: result.stdout)
      XCTAssertEqual(output["command"] as? String, "skills")
      XCTAssertEqual(output["schema_version"] as? String, "prowl.cli.skills.v1")
      let data = try XCTUnwrap(output["data"] as? [String: Any])
      XCTAssertEqual(data["action"] as? String, "list")
      let skills = try XCTUnwrap(data["skills"] as? [[String: Any]])
      XCTAssertEqual(skills.map { $0["id"] as? String }, ["prowl-cli", "reviewer"])
      XCTAssertEqual(skills.map { $0["audience"] as? String }, ["user", "workflow"])
      let targets = try XCTUnwrap(skills[0]["targets"] as? [[String: Any]])
      XCTAssertEqual(
        targets.map { $0["id"] as? String }, ["claude", "codex", "agents", "devin", "antigravity", "trae"])
      XCTAssertEqual(targets.map { $0["detected"] as? Bool }, [true, false, true, false, false, false])
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.socketPath), "The command never touches the socket")

      let text = try runProwl(args: ["skills", "list", "--no-color"], environment: fixture.environment)
      XCTAssertEqual(text.exitCode, 0, text.stderr)
      XCTAssertTrue(text.stdout.contains("prowl-cli"))
      XCTAssertTrue(text.stdout.contains("workflow"))
      XCTAssertTrue(text.stdout.contains("not installed"))
    }
  }

  func testSkillsInstallStatusUninstallRoundTripAcrossAllTargets() throws {
    try withSkillsFixture { fixture in
      let install = try runProwl(
        args: [
          "skills", "install", "prowl-cli", "--target", "claude", "--target", "codex", "--target", "agents", "--target", "devin",
          "--target", "antigravity", "--target", "trae", "--json",
        ],
        environment: fixture.environment
      )
      XCTAssertEqual(install.exitCode, 0, install.stderr)
      XCTAssertEqual(install.stderr, "")
      try assertResponseMatchesSchema(Data(install.stdout.utf8))
      let installData = try XCTUnwrap(try jsonObject(from: install.stdout)["data"] as? [String: Any])
      XCTAssertEqual(installData["action"] as? String, "install")
      XCTAssertEqual(installData["scope"] as? String, "user")
      XCTAssertEqual(installData["root"] as? String, fixture.home.path(percentEncoded: false))
      XCTAssertNil(installData["note"])
      let installResults = try XCTUnwrap(installData["results"] as? [[String: Any]])
      XCTAssertEqual(
        installResults.map { $0["target"] as? String }, ["claude", "codex", "agents", "devin", "antigravity", "trae"])
      XCTAssertEqual(
        installResults.map { $0["before"] as? String },
        ["not_installed", "not_installed", "not_installed", "not_installed", "not_installed", "not_installed"])
      XCTAssertEqual(
        installResults.map { $0["after"] as? String },
        ["installed", "installed", "installed", "installed", "installed", "installed"])
      for target in [".claude", ".codex", ".agents", ".config/devin", ".gemini/antigravity-cli", ".trae"] {
        let link = fixture.home.appending(path: "\(target)/skills/prowl-cli").path(percentEncoded: false)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), fixture.skillPath("prowl-cli"))
      }

      let list = try runProwl(args: ["skills", "list", "--json"], environment: fixture.environment)
      XCTAssertEqual(list.exitCode, 0, list.stderr)
      let listData = try XCTUnwrap(try jsonObject(from: list.stdout)["data"] as? [String: Any])
      let listed = try XCTUnwrap(listData["skills"] as? [[String: Any]])
      let statuses = try XCTUnwrap(listed[0]["targets"] as? [[String: Any]]).map { $0["status"] as? String }
      XCTAssertEqual(statuses, ["installed", "installed", "installed", "installed", "installed", "installed"])

      let uninstall = try runProwl(args: ["skills", "uninstall", "--json"], environment: fixture.environment)
      XCTAssertEqual(uninstall.exitCode, 0, uninstall.stderr)
      try assertResponseMatchesSchema(Data(uninstall.stdout.utf8))
      let uninstallData = try XCTUnwrap(try jsonObject(from: uninstall.stdout)["data"] as? [String: Any])
      XCTAssertEqual(uninstallData["action"] as? String, "uninstall")
      let uninstallResults = try XCTUnwrap(uninstallData["results"] as? [[String: Any]])
      XCTAssertEqual(
        uninstallResults.map { $0["target"] as? String }, ["claude", "codex", "agents", "devin", "antigravity", "trae"])
      XCTAssertEqual(
        uninstallResults.map { $0["after"] as? String },
        ["not_installed", "not_installed", "not_installed", "not_installed", "not_installed", "not_installed"])
      for target in [".claude", ".codex", ".agents", ".config/devin", ".gemini/antigravity-cli", ".trae"] {
        let link = fixture.home.appending(path: "\(target)/skills/prowl-cli").path(percentEncoded: false)
        XCTAssertNil(try? FileManager.default.attributesOfItem(atPath: link))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.home.appending(path: "\(target)/skills").path()))
      }
      XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.skillPath("prowl-cli") + "/SKILL.md"))
    }
  }

  func testSkillsInstallRefusesWorkflowSkillsAndRealDirectoriesInBothOutputModes() throws {
    try withSkillsFixture { fixture in
      let workflow = try runProwl(args: ["skills", "install", "reviewer", "--json"], environment: fixture.environment)
      XCTAssertNotEqual(workflow.exitCode, 0)
      try assertResponseMatchesSchema(Data(workflow.stdout.utf8))
      let workflowError = try XCTUnwrap(try jsonObject(from: workflow.stdout)["error"] as? [String: Any])
      XCTAssertEqual(workflowError["code"] as? String, "SKILL_NOT_INSTALLABLE")

      let workflowText = try runProwl(args: ["skills", "install", "reviewer"], environment: fixture.environment)
      XCTAssertNotEqual(workflowText.exitCode, 0)
      XCTAssertEqual(workflowText.stdout, "")
      XCTAssertTrue(workflowText.stderr.contains("error [SKILL_NOT_INSTALLABLE]"))

      let realDirectory = fixture.home.appending(path: ".claude/skills/prowl-cli")
      try FileManager.default.createDirectory(at: realDirectory, withIntermediateDirectories: true)
      try Data("keep".utf8).write(to: realDirectory.appending(path: "SKILL.md"))
      let conflict = try runProwl(
        args: ["skills", "install", "prowl-cli", "--target", "claude", "--json"],
        environment: fixture.environment
      )
      XCTAssertNotEqual(conflict.exitCode, 0)
      try assertResponseMatchesSchema(Data(conflict.stdout.utf8))
      let conflictError = try XCTUnwrap(try jsonObject(from: conflict.stdout)["error"] as? [String: Any])
      XCTAssertEqual(conflictError["code"] as? String, "INSTALL_CONFLICT")
      XCTAssertEqual(try Data(contentsOf: realDirectory.appending(path: "SKILL.md")), Data("keep".utf8))
      XCTAssertNil(
        try? FileManager.default.destinationOfSymbolicLink(atPath: realDirectory.path(percentEncoded: false)))

      let unknownTarget = try runProwl(
        args: ["skills", "install", "--target", "cursor", "--json"], environment: fixture.environment)
      XCTAssertNotEqual(unknownTarget.exitCode, 0)
      let unknownTargetError = try XCTUnwrap(try jsonObject(from: unknownTarget.stdout)["error"] as? [String: Any])
      XCTAssertEqual(unknownTargetError["code"] as? String, "TARGET_NOT_FOUND")

      let unknownSkill = try runProwl(args: ["skills", "path", "missing", "--json"], environment: fixture.environment)
      XCTAssertNotEqual(unknownSkill.exitCode, 0)
      let unknownSkillError = try XCTUnwrap(try jsonObject(from: unknownSkill.stdout)["error"] as? [String: Any])
      XCTAssertEqual(unknownSkillError["code"] as? String, "SKILL_NOT_FOUND")
    }
  }

  func testSkillsProjectScopePrintsHygieneNoteOnceAndNeverTouchesGit() throws {
    try withSkillsFixture { fixture in
      let repo = fixture.root.appending(path: "repo", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: repo.appending(path: ".git/info"), withIntermediateDirectories: true)
      try Data("ref: refs/heads/main\n".utf8).write(to: repo.appending(path: ".git/HEAD"))
      try FileManager.default.createDirectory(at: repo.appending(path: ".claude"), withIntermediateDirectories: true)
      let gitBefore = try gitEntries(repo)

      let text = try runProwl(
        args: ["skills", "install", "--scope", "project", "--path", repo.path(percentEncoded: false), "--no-color"],
        environment: fixture.environment
      )
      XCTAssertEqual(text.exitCode, 0, text.stderr)
      XCTAssertEqual(text.stderr.components(separatedBy: ".git/info/exclude").count - 1, 1, text.stderr)
      XCTAssertFalse(text.stdout.contains(".git/info/exclude"))
      XCTAssertTrue(text.stdout.contains("claude"))
      let link = repo.appending(path: ".claude/skills/prowl-cli").path(percentEncoded: false)
      XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), fixture.skillPath("prowl-cli"))

      let json = try runProwl(
        args: ["skills", "uninstall", "--scope", "project", "--path", repo.path(percentEncoded: false), "--json"],
        environment: fixture.environment
      )
      XCTAssertEqual(json.exitCode, 0, json.stderr)
      XCTAssertEqual(json.stderr, "")
      try assertResponseMatchesSchema(Data(json.stdout.utf8))
      let data = try XCTUnwrap(try jsonObject(from: json.stdout)["data"] as? [String: Any])
      XCTAssertEqual(data["scope"] as? String, "project")
      XCTAssertEqual(data["root"] as? String, repo.path(percentEncoded: false).trimmingTrailingPathSeparator())
      let note = try XCTUnwrap(data["note"] as? String)
      XCTAssertEqual(note.components(separatedBy: ".git/info/exclude").count - 1, 1)
      XCTAssertNil(try? FileManager.default.attributesOfItem(atPath: link))
      XCTAssertEqual(try gitEntries(repo), gitBefore)
    }
  }

  func testSkillsCoverDedicatedHomesOfProfilesInJSONAndText() throws {
    try withSkillsFixture { fixture in
      let paths = ConfigSyncPaths(root: fixture.dataRoot)
      let ready = UUID()
      let missing = UUID()
      for (id, name) in [(ready, "Work"), (missing, "Later")] {
        let folder = paths.config.appending(path: "profiles/\(id.uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"id":"\#(id.uuidString)","name":"\#(name)","runtime":"codex","bindsDedicatedHome":true}"#.utf8)
          .write(to: folder.appending(path: "profile.json"))
      }
      try FileManager.default.createDirectory(at: paths.dedicatedHome(for: ready), withIntermediateDirectories: true)
      let slot = paths.dedicatedHome(for: ready).appending(path: "skills/prowl-cli").path(percentEncoded: false)

      let list = try runProwl(args: ["skills", "list", "--json"], environment: fixture.environment)
      XCTAssertEqual(list.exitCode, 0, list.stderr)
      try assertResponseMatchesSchema(Data(list.stdout.utf8))
      let listData = try XCTUnwrap(try jsonObject(from: list.stdout)["data"] as? [String: Any])
      let profiles = try XCTUnwrap((listData["skills"] as? [[String: Any]])?.first?["profiles"] as? [[String: Any]])
      XCTAssertEqual(Set(profiles.map { $0["name"] as? String }), ["Work", "Later"])
      let work = try XCTUnwrap(profiles.first { $0["name"] as? String == "Work" })
      XCTAssertEqual(work["status"] as? String, "not_installed")
      XCTAssertEqual(work["runtime"] as? String, "codex")
      XCTAssertEqual(work["synced"] as? Bool, false)
      XCTAssertEqual(work["path"] as? String, slot)
      let later = try XCTUnwrap(profiles.first { $0["name"] as? String == "Later" })
      XCTAssertEqual(later["status"] as? String, "skipped")
      XCTAssertEqual(later["reason"] as? String, "home_missing")

      let install = try runProwl(args: ["skills", "install", "prowl-cli", "--json"], environment: fixture.environment)
      XCTAssertEqual(install.exitCode, 0, install.stderr)
      try assertResponseMatchesSchema(Data(install.stdout.utf8))
      XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: slot), fixture.skillPath("prowl-cli"))
      XCTAssertEqual(
        try FileManager.default.destinationOfSymbolicLink(
          atPath: fixture.home.appending(path: ".claude/skills/prowl-cli").path(percentEncoded: false)),
        fixture.skillPath("prowl-cli"), "The user home is still installed")

      let text = try runProwl(args: ["skills", "install", "prowl-cli", "--no-color"], environment: fixture.environment)
      XCTAssertEqual(text.exitCode, 0, text.stderr)
      XCTAssertTrue(text.stdout.contains("profile Work (codex)"), text.stdout)
      XCTAssertTrue(text.stdout.contains("! profile Later (codex) skipped"), text.stdout)
      XCTAssertTrue(text.stdout.contains("! 1 profile(s) skipped."), text.stdout)

      let listText = try runProwl(args: ["skills", "list", "--no-color"], environment: fixture.environment)
      XCTAssertTrue(listText.stdout.contains("(Work, codex)"), listText.stdout)

      let named = try runProwl(
        args: ["skills", "uninstall", "--profile", "Work", "--json"], environment: fixture.environment)
      XCTAssertEqual(named.exitCode, 0, named.stderr)
      try assertResponseMatchesSchema(Data(named.stdout.utf8))
      XCTAssertNil(try? FileManager.default.attributesOfItem(atPath: slot))
      XCTAssertNotNil(
        try? FileManager.default.attributesOfItem(
          atPath: fixture.home.appending(path: ".claude/skills/prowl-cli").path(percentEncoded: false)),
        "--profile does not touch the user home")

      try FileManager.default.createDirectory(atPath: slot, withIntermediateDirectories: true)
      let kept = try runProwl(
        args: ["skills", "uninstall", "--profile", "Work", "--json"], environment: fixture.environment)
      XCTAssertEqual(kept.exitCode, 0, kept.stderr)
      try assertResponseMatchesSchema(Data(kept.stdout.utf8))
      let keptData = try XCTUnwrap(try jsonObject(from: kept.stdout)["data"] as? [String: Any])
      let keptProfile = try XCTUnwrap((keptData["profiles"] as? [[String: Any]])?.first)
      XCTAssertEqual(keptProfile["status"] as? String, "ok")
      XCTAssertEqual((keptProfile["results"] as? [[String: Any]])?.first?["reason"] as? String, "occupied")
      XCTAssertTrue(FileManager.default.fileExists(atPath: slot))

      let project = try runProwl(
        args: ["skills", "install", "--scope", "project", "--profile", "Work", "--json"],
        environment: fixture.environment)
      XCTAssertNotEqual(project.exitCode, 0)
      try assertResponseMatchesSchema(Data(project.stdout.utf8))
      let error = try XCTUnwrap(try jsonObject(from: project.stdout)["error"] as? [String: Any])
      XCTAssertEqual(error["code"] as? String, "INVALID_ARGUMENT")
    }
  }

  func testSkillsPathPrintsBundledDirectoryAndFailsClosedWithoutBundle() throws {
    try withSkillsFixture { fixture in
      let path = try runProwl(args: ["skills", "path", "reviewer"], environment: fixture.environment)
      XCTAssertEqual(path.exitCode, 0, path.stderr)
      XCTAssertEqual(path.stdout, fixture.skillPath("reviewer") + "\n")
      XCTAssertEqual(path.stderr, "")

      let pathJSON = try runProwl(args: ["skills", "path", "reviewer", "--json"], environment: fixture.environment)
      XCTAssertEqual(pathJSON.exitCode, 0, pathJSON.stderr)
      try assertResponseMatchesSchema(Data(pathJSON.stdout.utf8))
      let data = try XCTUnwrap(try jsonObject(from: pathJSON.stdout)["data"] as? [String: Any])
      let skill = try XCTUnwrap(data["skill"] as? [String: Any])
      XCTAssertEqual(skill["path"] as? String, fixture.skillPath("reviewer"))
      XCTAssertEqual(skill["audience"] as? String, "workflow")

      var brokenEnvironment = fixture.environment
      brokenEnvironment["PROWL_SKILLS_DIR"] = fixture.root.appending(path: "missing-skills").path(percentEncoded: false)
      let missing = try runProwl(args: ["skills", "list", "--json"], environment: brokenEnvironment)
      XCTAssertNotEqual(missing.exitCode, 0)
      try assertResponseMatchesSchema(Data(missing.stdout.utf8))
      let error = try XCTUnwrap(try jsonObject(from: missing.stdout)["error"] as? [String: Any])
      XCTAssertEqual(error["code"] as? String, "BUNDLE_NOT_FOUND")

      let missingText = try runProwl(args: ["skills", "list"], environment: brokenEnvironment)
      XCTAssertNotEqual(missingText.exitCode, 0)
      XCTAssertEqual(missingText.stdout, "")
      XCTAssertTrue(missingText.stderr.contains("error [BUNDLE_NOT_FOUND]"))
    }
  }

  private struct SkillsFixture {
    let root: URL
    let home: URL
    let skillsRoot: URL
    let socketPath: String

    /// The data root of Dedicated Homes; never the real `~/.prowl`.
    var dataRoot: URL { root.appending(path: "data", directoryHint: .isDirectory) }

    var environment: [String: String] {
      [
        ProwlSocket.environmentKey: socketPath,
        "PROWL_SKILLS_DIR": skillsRoot.path(percentEncoded: false),
        "HOME": home.path(percentEncoded: false),
        ConfigSyncPaths.debugDataDirectoryVariable: dataRoot.path(percentEncoded: false),
      ]
    }

    func skillPath(_ id: String) -> String {
      skillsRoot.appending(path: id, directoryHint: .notDirectory).path(percentEncoded: false)
    }
  }

  private func withSkillsFixture(_ body: (SkillsFixture) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory
      .appending(path: "prowl-skills-cli-\(UUID().uuidString)", directoryHint: .isDirectory)
      .standardizedFileURL
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appending(path: "home", directoryHint: .notDirectory)
    try FileManager.default.createDirectory(at: home.appending(path: ".claude"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: home.appending(path: ".agents"), withIntermediateDirectories: true)

    let skillsRoot = root.appending(path: "skills", directoryHint: .isDirectory)
    for (id, extra) in [("prowl-cli", ""), ("reviewer", "metadata:\n  prowl-install: workflow\n")] {
      let directory = skillsRoot.appending(path: id, directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data("---\nname: \(id)\ndescription: \(id) description.\n\(extra)---\n".utf8)
        .write(to: directory.appending(path: "SKILL.md"))
    }

    let fixture = SkillsFixture(
      root: root,
      home: home,
      skillsRoot: skillsRoot,
      socketPath: root.appending(path: "missing.sock").path(percentEncoded: false)
    )
    try body(fixture)
  }

  private func gitEntries(_ repo: URL) throws -> [String] {
    let enumerator = FileManager.default.enumerator(atPath: repo.appending(path: ".git").path(percentEncoded: false))
    var entries: [String] = []
    while let entry = enumerator?.nextObject() as? String {
      entries.append(entry)
    }
    return entries.sorted()
  }

  func testCreatePaneCommandRendersAnchorAndDirection() throws {
    let socketPath = temporarySocketPath(suffix: "create-pane-human")
    let response = try CommandResponse(
      ok: true,
      command: "create",
      schemaVersion: "prowl.cli.create.v1",
      data: RawJSON(
        encoding: makeLifecyclePayload(
          resource: .pane,
          anchor: makeTabTarget(paneID: "anchor-pane"),
          direction: .upward
        )
      )
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["create", "pane", "p12", "--direction", "up", "--no-color"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertTrue(result.stdout.contains("Created pane"), result.stdout)
    XCTAssertTrue(result.stdout.contains("pane-123"), result.stdout)
    XCTAssertTrue(result.stdout.contains("anchor: anchor-pane"), result.stdout)
    XCTAssertTrue(result.stdout.contains("direction: up"), result.stdout)
  }

  func testCloseCommandRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "close-pane")
    let response = try CommandResponse(
      ok: true,
      command: "close",
      schemaVersion: "prowl.cli.close.v1",
      data: RawJSON(encoding: makeLifecyclePayload(resource: .pane))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["close", "p12", "--force", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .close(let input) = envelope.command {
      XCTAssertEqual(input.selector, .auto("p12"))
      XCTAssertTrue(input.force)
    } else {
      XCTFail("Expected close command envelope")
    }
  }

  func testCloseAcceptsTypedTabSelector() throws {
    let socketPath = temporarySocketPath(suffix: "close-tab")
    let response = try CommandResponse(
      ok: true,
      command: "close",
      schemaVersion: "prowl.cli.close.v1",
      data: RawJSON(encoding: makeLifecyclePayload(resource: .tab))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["close", "--tab", "t6", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .close(let input) = envelope.command {
      XCTAssertEqual(input.selector, .tab("t6"))
    } else {
      XCTFail("Expected close command envelope")
    }
  }

  func testCloseRejectsMissingTargetBeforeTransport() throws {
    let result = try runProwl(args: ["close", "--json"])

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "close")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidArgument)
  }

  func testCloseRejectsWorktreeBeforeTransport() throws {
    let result = try runProwl(args: ["close", "App", "--json"])

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "close")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidArgument)
  }

  func testCloseRejectsWorktreeSelectorBeforeTransport() throws {
    let result = try runProwl(args: ["close", "--worktree", "App", "--json"])

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "close")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidArgument)
  }

  func testCreateTabRejectsPaneSelectorBeforeTransport() throws {
    let result = try runProwl(args: ["create", "tab", "--pane", "p12", "--json"])

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "create")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidArgument)
  }

  func testDeprecatedTabCreateWarnsWithoutChangingLegacyEnvelope() throws {
    let socketPath = temporarySocketPath(suffix: "deprecated-tab-create")
    let response = CommandResponse(
      ok: true,
      command: "tab",
      schemaVersion: "prowl.cli.tab.v1"
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["tab", "create", "--worktree", "App", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertTrue(result.stderr.contains("deprecated"))
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .tab = envelope.command {
      // Expected legacy transport contract during the deprecation window.
    } else {
      XCTFail("Expected tab command envelope")
    }
  }

  func testTabCreateCommandRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "tab-create")
    let response = try CommandResponse(
      ok: true,
      command: "tab",
      schemaVersion: "prowl.cli.tab.v1",
      data: RawJSON(encoding: makeTabPayload(action: .create))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["tab", "create", "--worktree", "App", "--path", "/Projects/App", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .tab(let input) = envelope.command {
      XCTAssertEqual(input.action, .create)
      XCTAssertEqual(input.selector, .worktree("App"))
      XCTAssertEqual(input.path, "/Projects/App")
    } else {
      XCTFail("Expected tab command envelope")
    }
  }

  func testTabCloseCommandRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "tab-close")
    let response = try CommandResponse(
      ok: true,
      command: "tab",
      schemaVersion: "prowl.cli.tab.v1",
      data: RawJSON(encoding: makeTabPayload(action: .close))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["tab", "close", "--tab", "tab-123", "--force", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .tab(let input) = envelope.command {
      XCTAssertEqual(input.action, .close)
      XCTAssertEqual(input.selector, .tab("tab-123"))
      XCTAssertNil(input.path)
      XCTAssertTrue(input.force)
    } else {
      XCTFail("Expected tab command envelope")
    }
  }

  func testTabCloseRejectsMissingTargetBeforeTransport() throws {
    let result = try runProwl(args: ["tab", "close", "--json"])

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "tab")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidArgument)
  }

  func testPaneCloseCommandRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "pane-close")
    let response = try CommandResponse(
      ok: true,
      command: "pane",
      schemaVersion: "prowl.cli.pane.v1",
      data: RawJSON(encoding: makePanePayload(action: .close))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["pane", "close", "--pane", "pane-123", "--force", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .pane(let input) = envelope.command {
      XCTAssertEqual(input.action, .close)
      XCTAssertEqual(input.selector, .pane("pane-123"))
      XCTAssertTrue(input.force)
    } else {
      XCTFail("Expected pane command envelope")
    }
  }

  func testPaneCloseRejectsMissingTargetBeforeTransport() throws {
    let result = try runProwl(args: ["pane", "close", "--json"])

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "pane")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidArgument)
  }

  func testFocusRejectsMultipleSelectorsBeforeTransport() throws {
    let result = try runProwl(args: ["focus", "--worktree", "Prowl", "--pane", "pane-123", "--json"])

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "focus")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidArgument)
  }

  func testFocusCommandTextRenderingFromSocket() throws {
    let socketPath = temporarySocketPath(suffix: "focus-text")
    let response = try CommandResponse(
      ok: true,
      command: "focus",
      schemaVersion: "prowl.cli.focus.v1",
      data: RawJSON(
        encoding: FocusResponseData(
          requested: FocusRequested(selector: "pane", value: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764"),
          resolvedVia: "pane",
          broughtToFront: true,
          target: FocusResponseTarget(
            worktree: ListWorktree(
              id: "Prowl:/Users/onevcat/Projects/Prowl",
              name: "Prowl",
              path: "/Users/onevcat/Projects/Prowl",
              rootPath: "/Users/onevcat/Projects/Prowl",
              kind: "git"
            ),
            tab: FocusResponseTab(
              id: "2FC00CF0-3974-4E1B-BEF8-7A08A8E3B7C0",
              title: "Prowl 1",
              selected: true
            ),
            pane: FocusResponsePane(
              id: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764",
              title: "zsh",
              cwd: "/Users/onevcat/Projects/Prowl",
              focused: true
            )
          )
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["focus"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertTrue(result.stdout.contains("Focused Prowl:Prowl"), "Missing focus header: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("requested: pane"), "Missing requested field: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("resolved: pane"), "Missing resolved field: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("tab: Prowl 1"), "Missing tab field: \(result.stdout)")
  }

  func testListCommandTextRenderingFromSocket() throws {
    let socketPath = temporarySocketPath(suffix: "list-text")
    let response = try CommandResponse(
      ok: true,
      command: "list",
      schemaVersion: "prowl.cli.list.v1",
      data: RawJSON(
        encoding: ListResponseData(
          count: 1,
          items: [
            ListResponseItem(
              worktree: ListWorktree(
                id: "Prowl:/Users/onevcat/Projects/Prowl",
                name: "Prowl",
                path: "/Users/onevcat/Projects/Prowl",
                rootPath: "/Users/onevcat/Projects/Prowl",
                kind: "git"
              ),
              tab: ListTab(
                id: "2FC00CF0-3974-4E1B-BEF8-7A08A8E3B7C0",
                handle: 7,
                title: "Prowl 1",
                selected: true
              ),
              pane: ListPane(
                id: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764",
                handle: 8,
                title: "zsh",
                cwd: "/Users/onevcat/Projects/Prowl",
                focused: true,
                visible: true
              ),
              task: ListTask(status: "running")
            )
          ]
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["list"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertTrue(result.stdout.contains("Prowl:Prowl (running)"), "Missing worktree header: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("Tab 1:"), "Missing tab label: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("t7"), "Missing tab handle: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("Pane 1:"), "Missing pane label: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("p8"), "Missing pane handle: \(result.stdout)")
    XCTAssertFalse(result.stdout.contains("6E1A2A10-D99F-4E3F-920C-D93AA3C05764"))
  }

  func testListEmptyPayloadShowsNoPanesFound() throws {
    let socketPath = temporarySocketPath(suffix: "list-empty")
    let response = try CommandResponse(
      ok: true,
      command: "list",
      schemaVersion: "prowl.cli.list.v1",
      data: RawJSON(encoding: ListResponseData(count: 0, items: []))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["list"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertTrue(result.stdout.contains("No panes found."), "Expected empty message: \(result.stdout)")
  }

  func testAgentsCommandTextRenderingFromSocket() throws {
    let socketPath = temporarySocketPath(suffix: "agents-text")
    let response = try CommandResponse(
      ok: true,
      command: "agents",
      schemaVersion: "prowl.cli.agents.v1",
      data: RawJSON(
        encoding: AgentsResponseData(
          count: 3,
          agents: [
            makeAgentResponse(
              id: "done-pane",
              name: "codex",
              status: "done",
              projectName: "Prowl",
              branch: "main",
              tabTitle: "Done tab",
              detectionReason: "legacy.detector",
              session: AgentsResponseSession(
                id: "019f4e9e-1234-4567-89ab-0123456789ab",
                path: "/Users/me/.codex/sessions/rollout.jsonl",
                confidence: "exact",
                source: "open_file"
              ),
              agentID: "4B0C9E52-5C2D-4F7A-9E61-2D6F0A1B3C4D"
            ),
            makeAgentResponse(
              id: "blocked-pane",
              handle: 3,
              name: "omp",
              status: "blocked",
              projectName: "Prowl",
              branch: "feature/cli-agents",
              tabTitle: "issue 330"
            ),
            makeAgentResponse(
              id: "working-pane",
              name: "claude",
              status: "working",
              projectName: "Notes",
              branch: "main",
              tabTitle: "review"
            ),
          ]
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["agents"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let lines = result.stdout.split(separator: "\n").map(String.init)
    XCTAssertEqual(lines.count, 3, "Unexpected agents output: \(result.stdout)")
    XCTAssertTrue(lines[0].contains("Blocked"), "Expected blocked first: \(result.stdout)")
    XCTAssertTrue(lines[0].contains("omp"), "Missing agent name: \(result.stdout)")
    XCTAssertTrue(lines[0].contains("Prowl:feature/cli-agents"), "Missing project label: \(result.stdout)")
    XCTAssertTrue(lines[0].contains("issue 330"), "Missing tab title: \(result.stdout)")
    XCTAssertTrue(lines[0].contains("p3"), "Missing pane handle: \(result.stdout)")
    XCTAssertFalse(lines[0].contains("blocked-pane"), "Unexpected UUID fallback: \(result.stdout)")
    XCTAssertTrue(lines[1].contains("Working"), "Expected working second: \(result.stdout)")
    XCTAssertTrue(lines[2].contains("Done"), "Expected done third: \(result.stdout)")
    XCTAssertTrue(lines[2].contains("session=019f4e9e-1234-4567-89ab-0123456789ab [exact]"))
    XCTAssertTrue(lines[2].contains("agent=4B0C9E52-5C2D-4F7A-9E61-2D6F0A1B3C4D"))
    XCTAssertFalse(lines[0].contains("agent="), "A pane without a record names none: \(result.stdout)")
    XCTAssertFalse(result.stdout.contains("legacy.detector"), "Detection reason must remain JSON-only")
  }

  func testAgentsEmptyPayloadShowsNoAgentsFound() throws {
    let socketPath = temporarySocketPath(suffix: "agents-empty")
    let response = try CommandResponse(
      ok: true,
      command: "agents",
      schemaVersion: "prowl.cli.agents.v1",
      data: RawJSON(encoding: AgentsResponseData(count: 0, agents: []))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["agents"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertTrue(result.stdout.contains("No agents found."), "Expected empty message: \(result.stdout)")
  }

  func testAgentsGoneRoundTripsOverSocketInTextMode() throws {
    let socketPath = temporarySocketPath(suffix: "agents-gone")
    let record = AgentsGoneAgent(
      agentID: "A1", profile: AgentsGoneProfile(id: "P1", name: "Reviewer"), runtime: "claude",
      sessionID: "8d1f6936", worktree: AgentsGoneWorktree(id: "/repo", path: "/repo", branch: "main"),
      lastPane: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764", goneReason: "agent-exit",
      // The command uses the real clock and lists only the last 7 days.
      changed: Date(timeIntervalSinceNow: -3_600).formatted(.iso8601))
    let response = try CommandResponse(
      ok: true,
      command: "agents",
      schemaVersion: "prowl.cli.agents.v1",
      data: RawJSON(encoding: AgentsGonePayload(count: 1, gone: [record]))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["agents", "--gone"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .agents(let input) = envelope.command else { return XCTFail("Expected agents command envelope") }
    XCTAssertTrue(input.gone)
    XCTAssertTrue(result.stdout.hasPrefix("Agent ended\n  Reviewer  claude  "), result.stdout)
    XCTAssertTrue(result.stdout.contains("\n    prowl agents resume A1"), result.stdout)
  }

  /// An app from before A6a ignores `gone` and answers with the live roster (docs-ai 103 A6a).
  func testAgentsGoneRejectsTheRosterOfAnOlderApp() throws {
    let response = try CommandResponse(
      ok: true,
      command: "agents",
      schemaVersion: "prowl.cli.agents.v1",
      data: RawJSON(encoding: AgentsResponseData(count: 0, agents: []))
    )

    let (_, json) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "agents-gone-old-json"),
      response: response,
      args: ["agents", "--gone", "--json"]
    )
    XCTAssertNotEqual(json.exitCode, 0)
    let payload = try jsonObject(from: json.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.agentsFailed)
    XCTAssertTrue((error["message"] as? String)?.contains("did not honor --gone") == true)

    let (_, text) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "agents-gone-old-text"),
      response: response,
      args: ["agents", "--gone"]
    )
    XCTAssertNotEqual(text.exitCode, 0)
    XCTAssertEqual(text.stdout, "")
    XCTAssertTrue(text.stderr.contains("error [AGENTS_FAILED]"), text.stderr)
  }

  func testAgentsResumeRoundTripsOverSocketInTextMode() throws {
    let payload = AgentsResumePayload(
      agentID: "A1", pane: AgentsResumePane(id: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764", handle: 4),
      runtime: "codex", sessionID: "019f4e9e", profile: AgentsResumeProfile(id: "P1", name: "Coder"))
    let response = try CommandResponse(
      ok: true,
      command: "agents.resume",
      schemaVersion: "prowl.cli.agents.resume.v1",
      data: RawJSON(encoding: payload)
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "agents-resume"),
      response: response,
      args: ["agents", "resume", "A1", "--timeout", "60"]
    )

    XCTAssertEqual(result.exitCode, 0, result.stderr)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .agentsResume(let input) = envelope.command else { return XCTFail("Expected agents.resume envelope") }
    XCTAssertEqual(input, AgentsResumeInput(agentID: "A1", timeoutSeconds: 60))
    XCTAssertEqual(
      result.stdout.trimmingCharacters(in: .newlines),
      """
      Resumed agent A1 in p4 (6E1A2A10-D99F-4E3F-920C-D93AA3C05764)
        runtime: codex  session=019f4e9e
        profile: Coder (current settings)
      """)
  }

  func testAgentsResumeRefusalKeepsItsReasonInJSON() throws {
    let response = CommandResponse(
      ok: false,
      command: "agents.resume",
      schemaVersion: "prowl.cli.agents.resume.v1",
      error: CommandError(
        code: CLIErrorCode.agentResumeRefused,
        message: "The worktree of the agent is gone, archiving, or deleting.",
        details: try RawJSON(encoding: AgentsResumeErrorDetails(reason: "worktree-missing")))
    )

    let (_, result) = try runWithMockServer(
      socketPath: temporarySocketPath(suffix: "agents-resume-refused"),
      response: response,
      args: ["agents", "resume", "A1", "--json"]
    )

    XCTAssertNotEqual(result.exitCode, 0)
    let object = try jsonObject(from: result.stdout)
    XCTAssertEqual(object["command"] as? String, "agents.resume")
    let error = try XCTUnwrap(object["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.agentResumeRefused)
    XCTAssertEqual((error["details"] as? [String: Any])?["reason"] as? String, "worktree-missing")
  }

  func testListRendersPanesFromAnAppThatOmitsVisibility() throws {
    let socketPath = temporarySocketPath(suffix: "list-no-visible")
    let data = try RawJSON(
      encoding: ListResponseData(
        count: 1,
        items: [
          ListResponseItem(
            worktree: ListWorktree(
              id: "wt-1", name: "main",
              path: "/Projects/Alpha", rootPath: "/Projects/Alpha", kind: "git"
            ),
            tab: ListTab(id: "t1", title: "Tab A", selected: true),
            pane: ListPane(id: "p1", title: "zsh", cwd: "/Projects/Alpha", focused: true, visible: nil),
            task: ListTask(status: "running")
          )
        ]
      ))
    let encoded = try XCTUnwrap(String(bytes: data.bytes, encoding: .utf8))
    XCTAssertFalse(encoded.contains("visible"), "Fixture must match an app that predates pane.visible: \(encoded)")
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let responseData = try encoder.encode(
      CommandResponse(ok: true, command: "list", schemaVersion: "prowl.cli.list.v1", data: data))
    // The current schema requires pane.visible, so an older app's response bypasses the
    // schema check that runWithMockServer applies.
    let server = try MockSocketServer(socketPath: socketPath, responseData: responseData)
    defer { server.stop() }
    try server.start()

    let result = try runProwl(args: ["list"], environment: [ProwlSocket.environmentKey: socketPath])

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertNotNil(server.waitForRequest(timeout: 2.0), "No request received by mock server")
    XCTAssertTrue(result.stdout.contains("Alpha:main (running)"), "Missing worktree: \(result.stdout)")
    XCTAssertFalse(result.stdout.contains("ok: list"), "Fell back to the generic renderer: \(result.stdout)")
  }

  func testListMultipleWorktreesGroupedWithBlankLine() throws {
    let socketPath = temporarySocketPath(suffix: "list-multi-wt")
    let response = try CommandResponse(
      ok: true,
      command: "list",
      schemaVersion: "prowl.cli.list.v1",
      data: RawJSON(
        encoding: ListResponseData(
          count: 2,
          items: [
            ListResponseItem(
              worktree: ListWorktree(
                id: "wt-1", name: "main",
                path: "/Projects/Alpha", rootPath: "/Projects/Alpha", kind: "git"
              ),
              tab: ListTab(id: "t1", title: "Tab A", selected: true),
              pane: ListPane(id: "p1", title: "zsh", cwd: "/Projects/Alpha", focused: true, visible: true),
              task: ListTask(status: "running")
            ),
            ListResponseItem(
              worktree: ListWorktree(
                id: "wt-2", name: "develop",
                path: "/Projects/Beta", rootPath: "/Projects/Beta", kind: "git"
              ),
              tab: ListTab(id: "t2", title: "Tab B", selected: true),
              pane: ListPane(id: "p2", title: "zsh", cwd: "/Projects/Beta", focused: false, visible: true),
              task: ListTask(status: "idle")
            ),
          ]
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["list"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertTrue(result.stdout.contains("Alpha:main (running)"), "Missing first worktree: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("Beta:develop (idle)"), "Missing second worktree: \(result.stdout)")

    // Worktrees should be separated by a blank line.
    let lines = result.stdout.components(separatedBy: "\n")
    let blankIndices = lines.enumerated().filter { $0.element.isEmpty }.map(\.offset)
    XCTAssertFalse(blankIndices.isEmpty, "Expected blank line between worktrees: \(result.stdout)")
  }

  func testListCwdSuppressedWhenMatchingWorktreePath() throws {
    let socketPath = temporarySocketPath(suffix: "list-cwd-dedup")
    let response = try CommandResponse(
      ok: true,
      command: "list",
      schemaVersion: "prowl.cli.list.v1",
      data: RawJSON(
        encoding: ListResponseData(
          count: 2,
          items: [
            ListResponseItem(
              worktree: ListWorktree(
                id: "wt-1", name: "main",
                path: "/Projects/App", rootPath: "/Projects/App", kind: "git"
              ),
              tab: ListTab(id: "t1", title: "Tab 1", selected: true),
              pane: ListPane(id: "p-same", title: "zsh", cwd: "/Projects/App", focused: true, visible: true),
              task: ListTask(status: "idle")
            ),
            ListResponseItem(
              worktree: ListWorktree(
                id: "wt-1", name: "main",
                path: "/Projects/App", rootPath: "/Projects/App", kind: "git"
              ),
              tab: ListTab(id: "t1", title: "Tab 1", selected: true),
              pane: ListPane(id: "p-diff", title: "zsh", cwd: "/Users/onevcat", focused: false, visible: true),
              task: ListTask(status: "idle")
            ),
          ]
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["list"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let lines = result.stdout.components(separatedBy: "\n")

    // Pane whose cwd matches worktree path should NOT repeat the cwd.
    let sameLine = lines.first { $0.contains("p-same") }
    XCTAssertNotNil(sameLine, "Missing same-cwd pane")
    XCTAssertFalse(sameLine?.contains("/Projects/App") ?? true, "cwd should be suppressed: \(sameLine ?? "")")

    // Pane whose cwd differs should show it.
    let diffLine = lines.first { $0.contains("p-diff") }
    XCTAssertNotNil(diffLine, "Missing diff-cwd pane")
    XCTAssertTrue(diffLine?.contains("/Users/onevcat") ?? false, "cwd should be shown: \(diffLine ?? "")")
  }

  func testListMultiTabMultiPaneNumbering() throws {
    let socketPath = temporarySocketPath(suffix: "list-numbering")
    let response = try CommandResponse(
      ok: true,
      command: "list",
      schemaVersion: "prowl.cli.list.v1",
      data: RawJSON(
        encoding: ListResponseData(
          count: 3,
          items: [
            ListResponseItem(
              worktree: ListWorktree(
                id: "wt-1", name: "main",
                path: "/Projects/App", rootPath: "/Projects/App", kind: "git"
              ),
              tab: ListTab(id: "tab-a", title: "Tab A", selected: false),
              pane: ListPane(id: "pa1", title: "zsh", cwd: "/Projects/App", focused: false, visible: false),
              task: ListTask(status: "idle")
            ),
            ListResponseItem(
              worktree: ListWorktree(
                id: "wt-1", name: "main",
                path: "/Projects/App", rootPath: "/Projects/App", kind: "git"
              ),
              tab: ListTab(id: "tab-b", title: "Tab B", selected: true),
              pane: ListPane(id: "pb1", title: "vim", cwd: "/Projects/App", focused: true, visible: true),
              task: ListTask(status: "idle")
            ),
            ListResponseItem(
              worktree: ListWorktree(
                id: "wt-1", name: "main",
                path: "/Projects/App", rootPath: "/Projects/App", kind: "git"
              ),
              tab: ListTab(id: "tab-b", title: "Tab B", selected: true),
              pane: ListPane(id: "pb2", title: "htop", cwd: "/Projects/App", focused: false, visible: true),
              task: ListTask(status: "idle")
            ),
          ]
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["list"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertTrue(result.stdout.contains("Tab 1:"), "Missing Tab 1: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("Tab 2:"), "Missing Tab 2: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("Pane 1:"), "Missing Pane 1: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("Pane 2:"), "Missing Pane 2: \(result.stdout)")
  }

  func testListNoColorFlagProducesCleanOutput() throws {
    let socketPath = temporarySocketPath(suffix: "list-no-color")
    let response = try CommandResponse(
      ok: true,
      command: "list",
      schemaVersion: "prowl.cli.list.v1",
      data: RawJSON(
        encoding: ListResponseData(
          count: 1,
          items: [
            ListResponseItem(
              worktree: ListWorktree(
                id: "wt-1", name: "main",
                path: "/Projects/App", rootPath: "/Projects/App", kind: "git"
              ),
              tab: ListTab(id: "t1", title: "Tab A", selected: true),
              pane: ListPane(id: "p1", title: "zsh", cwd: "/Projects/App", focused: true, visible: true),
              task: ListTask(status: "running")
            )
          ]
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["list", "--no-color"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertFalse(result.stdout.contains("\u{1B}["), "Should not contain ANSI escape codes: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("App:main (running)"), "Missing header: \(result.stdout)")
  }

  // MARK: - Send command tests

  /// How a test feeds the stdin of `prowl`.
  enum StdinFeed {
    /// `/dev/null`.
    case null
    /// A pipe with the data, closed before the start.
    case data(Data)
    /// A pipe that gets the data and closes after a delay, when the command runs.
    case delayed(Data, TimeInterval)
    /// A pipe that stays open with no data until the command exits.
    case open
  }

  private func sendResponse(source: String, characters: Int) throws -> CommandResponse {
    try CommandResponse(
      ok: true,
      command: "send",
      schemaVersion: "prowl.cli.send.v1",
      data: RawJSON(
        encoding: SendResponseData(
          target: SendResponseTarget(
            worktree: ListWorktree(
              id: "Prowl:/Projects/Prowl", name: "Prowl",
              path: "/Projects/Prowl", rootPath: "/Projects/Prowl", kind: "git"
            ),
            tab: SendResponseTab(id: "2FC00CF0-3974-4E1B-BEF8-7A08A8E3B7C0", title: "Prowl 1", selected: true),
            pane: SendResponsePane(
              id: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764",
              title: "zsh", cwd: "/Projects/Prowl", focused: true
            )
          ),
          input: SendResponseInput(
            source: source, characters: characters, bytes: characters, trailingEnterSent: true),
          createdTab: false,
          wait: nil
        ))
    )
  }

  func testSendReadsAStdinWriterThatIsSlowToTheEnd() throws {
    let socketPath = temporarySocketPath(suffix: "send-slow")
    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: try sendResponse(source: "stdin", characters: 7),
      args: ["send", "--target", "p3", "--no-wait", "--json"],
      stdin: .delayed(Data("echo hi".utf8), 0.5)
    )

    XCTAssertEqual(result.exitCode, 0, result.stderr + result.stdout)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .send(let input) = envelope.command else { return XCTFail("Expected send command envelope") }
    XCTAssertEqual(input.selector, .auto("p3"))
    XCTAssertEqual(input.text, "echo hi")
    XCTAssertEqual(input.source, .stdin)
  }

  func testSendWithTextDoesNotWaitForAnOpenStdinPipe() throws {
    let socketPath = temporarySocketPath(suffix: "send-open")
    let started = Date()
    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: try sendResponse(source: "argv", characters: 2),
      args: ["send", "ls", "--no-wait", "--json"],
      stdin: .open
    )

    XCTAssertEqual(result.exitCode, 0, result.stderr + result.stdout)
    XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .send(let input) = envelope.command else { return XCTFail("Expected send command envelope") }
    XCTAssertEqual(input.text, "ls")
    XCTAssertEqual(input.source, .argv)
  }

  func testSendWithTextAndAClosedEmptyPipeUsesTheText() throws {
    // A closed pipe is readable at its end, but it has no text.
    let socketPath = temporarySocketPath(suffix: "send-eof")
    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: try sendResponse(source: "argv", characters: 2),
      args: ["send", "--target", "p3", "hi", "--no-wait", "--json"],
      stdin: .data(Data())
    )

    XCTAssertEqual(result.exitCode, 0, result.stderr + result.stdout)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    guard case .send(let input) = envelope.command else { return XCTFail("Expected send command envelope") }
    XCTAssertEqual(input.text, "hi")
    XCTAssertEqual(input.source, .argv)
  }

  func testSendWithTextAndStdinThatHasTextIsRefused() throws {
    let result = try runProwl(args: ["send", "--target", "p3", "hi", "--json"], stdin: .data(Data("pwd".utf8)))
    XCTAssertNotEqual(result.exitCode, 0)
    XCTAssertEqual(try jsonObject(from: result.stdout)["error"].flatMap { ($0 as? [String: Any])?["code"] as? String },
                   CLIErrorCode.invalidArgument)
  }

  func testSendWithoutTextFromAnEmptyPipeIsEmptyInput() throws {
    let result = try runProwl(args: ["send", "--json"], stdin: .data(Data()))
    XCTAssertNotEqual(result.exitCode, 0)
    XCTAssertEqual(try jsonObject(from: result.stdout)["error"].flatMap { ($0 as? [String: Any])?["code"] as? String },
                   CLIErrorCode.emptyInput)
  }

  func testSendCommandRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "send")
    let response = try CommandResponse(
      ok: true,
      command: "send",
      schemaVersion: "prowl.cli.send.v1",
      data: RawJSON(
        encoding: SendResponseData(
          target: SendResponseTarget(
            worktree: ListWorktree(
              id: "Prowl:/Projects/Prowl", name: "Prowl",
              path: "/Projects/Prowl", rootPath: "/Projects/Prowl", kind: "git"
            ),
            tab: SendResponseTab(id: "2FC00CF0-3974-4E1B-BEF8-7A08A8E3B7C0", title: "Prowl 1", selected: true),
            pane: SendResponsePane(
              id: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764",
              title: "zsh", cwd: "/Projects/Prowl", focused: true
            )
          ),
          input: SendResponseInput(source: "argv", characters: 10, bytes: 10, trailingEnterSent: true),
          createdTab: false,
          wait: SendResponseWait(exitCode: 0, durationMs: 1234)
        ))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["send", "echo hello", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .send(let input) = envelope.command {
      XCTAssertEqual(input.text, "echo hello")
      XCTAssertEqual(input.source, .argv)
      XCTAssertTrue(input.trailingEnter)
      XCTAssertTrue(input.wait)
    } else {
      XCTFail("Expected send command envelope")
    }

    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, true)
    XCTAssertEqual(payload["command"] as? String, "send")
    let data = try XCTUnwrap(payload["data"] as? [String: Any])
    let wait = try XCTUnwrap(data["wait"] as? [String: Any])
    XCTAssertEqual(wait["exit_code"] as? Int, 0)
    XCTAssertEqual(wait["duration_ms"] as? Int, 1234)
  }

  func testSendNoWaitJsonShowsNullWait() throws {
    let socketPath = temporarySocketPath(suffix: "send-no-wait")
    let response = try CommandResponse(
      ok: true,
      command: "send",
      schemaVersion: "prowl.cli.send.v1",
      data: RawJSON(
        encoding: SendResponseData(
          target: SendResponseTarget(
            worktree: ListWorktree(
              id: "wt-1", name: "main",
              path: "/Projects/App", rootPath: "/Projects/App", kind: "git"
            ),
            tab: SendResponseTab(id: "t1", title: "Tab 1", selected: true),
            pane: SendResponsePane(id: "p1", title: "zsh", cwd: "/Projects/App", focused: true)
          ),
          input: SendResponseInput(source: "argv", characters: 5, bytes: 5, trailingEnterSent: true),
          createdTab: false,
          wait: nil
        ))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["send", "hello", "--no-wait", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .send(let input) = envelope.command {
      XCTAssertFalse(input.wait)
    } else {
      XCTFail("Expected send command envelope")
    }

    let payload = try jsonObject(from: result.stdout)
    let data = try XCTUnwrap(payload["data"] as? [String: Any])
    XCTAssertTrue(data["wait"] is NSNull, "wait should be null: \(data["wait"] ?? "missing")")
  }

  func testSendTextRenderingFromSocket() throws {
    let socketPath = temporarySocketPath(suffix: "send-text")
    let response = try CommandResponse(
      ok: true,
      command: "send",
      schemaVersion: "prowl.cli.send.v1",
      data: RawJSON(
        encoding: SendResponseData(
          target: SendResponseTarget(
            worktree: ListWorktree(
              id: "wt-1", name: "main",
              path: "/Projects/App", rootPath: "/Projects/App", kind: "git"
            ),
            tab: SendResponseTab(id: "t1", title: "Tab 1", selected: true),
            pane: SendResponsePane(id: "p1", title: "zsh", cwd: "/Projects/App", focused: true)
          ),
          input: SendResponseInput(source: "argv", characters: 10, bytes: 10, trailingEnterSent: true),
          createdTab: false,
          wait: SendResponseWait(exitCode: 0, durationMs: 350)
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["send", "echo hello"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertTrue(result.stdout.contains("Sent to"), "Missing 'Sent to' header: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("App:main"), "Missing worktree: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("zsh"), "Missing pane title: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("chars:"), "Missing chars label: \(result.stdout)")
  }

  func testSendNoColorProducesCleanOutput() throws {
    let socketPath = temporarySocketPath(suffix: "send-no-color")
    let response = try CommandResponse(
      ok: true,
      command: "send",
      schemaVersion: "prowl.cli.send.v1",
      data: RawJSON(
        encoding: SendResponseData(
          target: SendResponseTarget(
            worktree: ListWorktree(
              id: "wt-1", name: "main",
              path: "/Projects/App", rootPath: "/Projects/App", kind: "git"
            ),
            tab: SendResponseTab(id: "t1", title: "Tab 1", selected: true),
            pane: SendResponsePane(id: "p1", title: "zsh", cwd: "/Projects/App", focused: true)
          ),
          input: SendResponseInput(source: "argv", characters: 5, bytes: 5, trailingEnterSent: true),
          createdTab: false,
          wait: SendResponseWait(exitCode: 0, durationMs: 100)
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["send", "hello", "--no-color"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertFalse(result.stdout.contains("\u{1B}["), "Should not contain ANSI escape codes: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("Sent to"), "Missing header: \(result.stdout)")
  }

  func testSendEmptyInputReturnsError() throws {
    let result = try runProwl(args: ["send", "--json"])
    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, "EMPTY_INPUT")
  }

  func testSendTimeoutValidation() throws {
    let result = try runProwl(args: ["send", "hello", "--timeout", "0", "--json"])
    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, "INVALID_ARGUMENT")
  }

  // MARK: - Key command tests

  func testKeyCommandRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "key")
    let response = try CommandResponse(
      ok: true,
      command: "key",
      schemaVersion: "prowl.cli.key.v1",
      data: RawJSON(
        encoding: KeyResponseData(
          requested: KeyResponseRequested(token: "enter", repeat: 1),
          key: KeyResponseKey(normalized: "enter", category: "editing"),
          delivery: KeyResponseDelivery(attempted: 1, delivered: 1, mode: "keyDownUp"),
          target: KeyResponseTarget(
            worktree: ListWorktree(
              id: "Prowl:/Projects/Prowl", name: "Prowl",
              path: "/Projects/Prowl", rootPath: "/Projects/Prowl", kind: "git"
            ),
            tab: KeyResponseTab(id: "2FC00CF0-3974-4E1B-BEF8-7A08A8E3B7C0", title: "Prowl 1", selected: true),
            pane: KeyResponsePane(
              id: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764",
              title: "zsh", cwd: "/Projects/Prowl", focused: true
            )
          )
        ))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["key", "enter", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .key(let input) = envelope.command {
      XCTAssertEqual(input.token, "enter")
      XCTAssertEqual(input.rawToken, "enter")
      XCTAssertEqual(input.repeatCount, 1)
      XCTAssertEqual(input.selector, .none)
    } else {
      XCTFail("Expected key command envelope")
    }

    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, true)
    XCTAssertEqual(payload["command"] as? String, "key")
    XCTAssertEqual(payload["schema_version"] as? String, "prowl.cli.key.v1")
    let data = try XCTUnwrap(payload["data"] as? [String: Any])
    let key = try XCTUnwrap(data["key"] as? [String: Any])
    XCTAssertEqual(key["normalized"] as? String, "enter")
    XCTAssertEqual(key["category"] as? String, "editing")
  }

  func testKeyCommandAliasNormalization() throws {
    let socketPath = temporarySocketPath(suffix: "key-alias")
    let response = CommandResponse(
      ok: true,
      command: "key",
      schemaVersion: "prowl.cli.key.v1"
    )

    let (requestData, _) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["key", "return", "--json"]
    )

    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .key(let input) = envelope.command {
      XCTAssertEqual(input.token, "enter", "Alias 'return' should normalize to 'enter'")
      XCTAssertEqual(input.rawToken, "return", "rawToken should preserve original input")
    } else {
      XCTFail("Expected key command envelope")
    }
  }

  func testKeyCommandCtrlAliasNormalization() throws {
    let socketPath = temporarySocketPath(suffix: "key-ctrl-alias")
    let response = CommandResponse(
      ok: true,
      command: "key",
      schemaVersion: "prowl.cli.key.v1"
    )

    let (requestData, _) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["key", "ctrl+c", "--json"]
    )

    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .key(let input) = envelope.command {
      XCTAssertEqual(input.token, "ctrl-c", "Alias 'ctrl+c' should normalize to 'ctrl-c'")
      XCTAssertEqual(input.rawToken, "ctrl+c")
    } else {
      XCTFail("Expected key command envelope")
    }
  }

  func testKeyCommandCaseInsensitive() throws {
    let socketPath = temporarySocketPath(suffix: "key-case")
    let response = CommandResponse(
      ok: true,
      command: "key",
      schemaVersion: "prowl.cli.key.v1"
    )

    let (requestData, _) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["key", "ENTER", "--json"]
    )

    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .key(let input) = envelope.command {
      XCTAssertEqual(input.token, "enter", "Token parsing should be case-insensitive")
    } else {
      XCTFail("Expected key command envelope")
    }
  }

  func testKeyCommandWithRepeatAndSelector() throws {
    let socketPath = temporarySocketPath(suffix: "key-repeat")
    let response = CommandResponse(
      ok: true,
      command: "key",
      schemaVersion: "prowl.cli.key.v1"
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["key", "--pane", "pane-abc", "up", "--repeat", "5", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .key(let input) = envelope.command {
      XCTAssertEqual(input.token, "up")
      XCTAssertEqual(input.repeatCount, 5)
      XCTAssertEqual(input.selector, .pane("pane-abc"))
    } else {
      XCTFail("Expected key command envelope")
    }
  }

  func testKeyCommandRejectInvalidRepeatZero() throws {
    let result = try runProwl(args: ["key", "enter", "--repeat", "0", "--json"])
    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "key")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidRepeat)
  }

  func testKeyCommandRejectInvalidRepeatOver100() throws {
    let result = try runProwl(args: ["key", "enter", "--repeat", "101", "--json"])
    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidRepeat)
  }

  func testKeyCommandRejectUnsupportedKey() throws {
    let result = try runProwl(args: ["key", "hyper-k", "--json"])
    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "key")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.unsupportedKey)
  }

  func testKeyCommandRejectMultipleSelectors() throws {
    let result = try runProwl(args: ["key", "enter", "--worktree", "Prowl", "--pane", "pane-123", "--json"])
    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "key")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidArgument)
  }

  func testKeyCommandTextRenderingFromSocket() throws {
    let socketPath = temporarySocketPath(suffix: "key-text")
    let response = try CommandResponse(
      ok: true,
      command: "key",
      schemaVersion: "prowl.cli.key.v1",
      data: RawJSON(
        encoding: KeyResponseData(
          requested: KeyResponseRequested(token: "Ctrl+C", repeat: 3),
          key: KeyResponseKey(normalized: "ctrl-c", category: "control"),
          delivery: KeyResponseDelivery(attempted: 3, delivered: 3, mode: "keyDownUp"),
          target: KeyResponseTarget(
            worktree: ListWorktree(
              id: "Prowl:/Projects/Prowl", name: "Prowl",
              path: "/Projects/Prowl", rootPath: "/Projects/Prowl", kind: "git"
            ),
            tab: KeyResponseTab(id: "t1", title: "Prowl 1", selected: true),
            pane: KeyResponsePane(id: "p1", title: "Claude", cwd: "/Projects/Prowl", focused: true)
          )
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["key", "ctrl+c", "--repeat", "3"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertTrue(result.stdout.contains("Key sent to"), "Missing header: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("Prowl:Prowl"), "Missing worktree: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("Claude"), "Missing pane title: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("token:"), "Missing token label: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("ctrl-c"), "Missing normalized token: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("category:"), "Missing category label: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("control"), "Missing category value: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("repeat:"), "Missing repeat label: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("delivered:"), "Missing delivered label: \(result.stdout)")
  }

  func testKeyCommandNoColorProducesCleanOutput() throws {
    let socketPath = temporarySocketPath(suffix: "key-no-color")
    let response = try CommandResponse(
      ok: true,
      command: "key",
      schemaVersion: "prowl.cli.key.v1",
      data: RawJSON(
        encoding: KeyResponseData(
          requested: KeyResponseRequested(token: "esc", repeat: 1),
          key: KeyResponseKey(normalized: "esc", category: "control"),
          delivery: KeyResponseDelivery(attempted: 1, delivered: 1, mode: "keyDownUp"),
          target: KeyResponseTarget(
            worktree: ListWorktree(
              id: "wt-1", name: "main",
              path: "/Projects/App", rootPath: "/Projects/App", kind: "git"
            ),
            tab: KeyResponseTab(id: "t1", title: "Tab 1", selected: true),
            pane: KeyResponsePane(id: "p1", title: "zsh", cwd: "/Projects/App", focused: true)
          )
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["key", "esc", "--no-color"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertFalse(result.stdout.contains("\u{1B}["), "Should not contain ANSI escape codes: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("Key sent to"), "Missing header: \(result.stdout)")
  }

  func testKeyCommandAllCanonicalTokensAccepted() throws {
    let canonicalTokens = [
      "enter", "esc", "tab", "backspace",
      "up", "down", "left", "right",
      "pageup", "pagedown", "home", "end",
      "ctrl-c", "ctrl-d", "ctrl-l",
    ]
    for token in canonicalTokens {
      let socketPath = temporarySocketPath(suffix: "key-canonical-\(token)")
      let response = CommandResponse(
        ok: true,
        command: "key",
        schemaVersion: "prowl.cli.key.v1"
      )

      let (requestData, result) = try runWithMockServer(
        socketPath: socketPath,
        response: response,
        args: ["key", token, "--json"]
      )

      XCTAssertEqual(result.exitCode, 0, "Token '\(token)' should be accepted")
      let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
      if case .key(let input) = envelope.command {
        XCTAssertEqual(input.token, token, "Canonical token '\(token)' should pass through unchanged")
      } else {
        XCTFail("Expected key command envelope for token '\(token)'")
      }
    }
  }

  func testKeyCommandAllAliasesNormalize() throws {
    let aliasMap: [(alias: String, canonical: String)] = [
      ("return", "enter"),
      ("escape", "esc"),
      ("arrow-up", "up"),
      ("arrow-down", "down"),
      ("arrow-left", "left"),
      ("arrow-right", "right"),
      ("pgup", "pageup"),
      ("pgdn", "pagedown"),
      ("ctrl+c", "ctrl-c"),
      ("ctrl+d", "ctrl-d"),
      ("ctrl+l", "ctrl-l"),
    ]
    for (alias, canonical) in aliasMap {
      let socketPath = temporarySocketPath(suffix: "key-alias-\(alias)")
      let response = CommandResponse(
        ok: true,
        command: "key",
        schemaVersion: "prowl.cli.key.v1"
      )

      let (requestData, _) = try runWithMockServer(
        socketPath: socketPath,
        response: response,
        args: ["key", alias, "--json"]
      )

      let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
      if case .key(let input) = envelope.command {
        XCTAssertEqual(input.token, canonical, "Alias '\(alias)' should normalize to '\(canonical)'")
        XCTAssertEqual(input.rawToken, alias, "rawToken should preserve '\(alias)'")
      } else {
        XCTFail("Expected key command envelope for alias '\(alias)'")
      }
    }
  }

  func testKeyCommandExpandedTokensAccepted() throws {
    let tokenCases: [(raw: String, normalized: String)] = [
      ("cmd-c", "cmd-c"),
      ("command-shift-k", "cmd-shift-k"),
      ("alt-enter", "opt-enter"),
      ("ctrl-z", "ctrl-z"),
      ("A", "shift-a"),
      ("Ctrl-A", "shift-ctrl-a"),
      ("CTRL-A", "shift-ctrl-a"),
      ("ctrl-left-bracket", "ctrl-left-bracket"),
      ("ctrl-backslash", "ctrl-backslash"),
      ("ctrl-right-bracket", "ctrl-right-bracket"),
      ("ctrl-shift-6", "shift-ctrl-6"),
      ("ctrl-shift-minus", "shift-ctrl-minus"),
      ("deleteforward", "delete-forward"),
      ("f12", "f12"),
      ("[", "left-bracket"),
    ]

    for (raw, normalized) in tokenCases {
      let socketPath = temporarySocketPath(
        suffix: "key-expanded-\(normalized.replacingOccurrences(of: "-", with: "_"))")
      let response = CommandResponse(
        ok: true,
        command: "key",
        schemaVersion: "prowl.cli.key.v1"
      )

      let (requestData, result) = try runWithMockServer(
        socketPath: socketPath,
        response: response,
        args: ["key", raw, "--json"]
      )

      XCTAssertEqual(result.exitCode, 0, "Token '\(raw)' should be accepted")
      let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
      if case .key(let input) = envelope.command {
        XCTAssertEqual(input.token, normalized)
        XCTAssertEqual(input.rawToken, raw)
      } else {
        XCTFail("Expected key command envelope for token '\(raw)'")
      }
    }
  }

  func testKeyCommandRejectsUnsupportedShiftedSymbolLiteral() throws {
    let result = try runProwl(args: ["key", "!", "--json"])
    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "key")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.unsupportedKey)
  }

  // MARK: - Read command tests

  func testReadCommandRoundTripsOverSocket() throws {
    let socketPath = temporarySocketPath(suffix: "read")
    let response = try CommandResponse(
      ok: true,
      command: "read",
      schemaVersion: "prowl.cli.read.v1",
      data: RawJSON(
        encoding: ReadResponseData(
          target: ReadResponseTarget(
            worktree: ListWorktree(
              id: "Prowl:/Projects/Prowl",
              name: "Prowl",
              path: "/Projects/Prowl",
              rootPath: "/Projects/Prowl",
              kind: "git"
            ),
            tab: ReadResponseTab(
              id: "2FC00CF0-3974-4E1B-BEF8-7A08A8E3B7C0",
              title: "Prowl 1",
              selected: true
            ),
            pane: ReadResponsePane(
              id: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764",
              title: "zsh",
              cwd: "/Projects/Prowl",
              focused: true
            )
          ),
          mode: "last",
          last: 5,
          source: "scrollback",
          truncated: false,
          lineCount: 5,
          text: "1\n2\n3\n4\n5"
        ))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["read", "--pane", "pane-123", "--last", "5", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .read(let input) = envelope.command {
      XCTAssertEqual(input.selector, .pane("pane-123"))
      XCTAssertEqual(input.last, 5)
      XCTAssertEqual(input.source, .viewport)
    } else {
      XCTFail("Expected read command envelope")
    }

    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, true)
    XCTAssertEqual(payload["command"] as? String, "read")
    XCTAssertEqual(payload["schema_version"] as? String, "prowl.cli.read.v1")
  }

  func testReadDetectionSourcePassesExactSourceToApp() throws {
    let socketPath = temporarySocketPath(suffix: "read-detection")
    let response = try CommandResponse(
      ok: true,
      command: "read",
      schemaVersion: "prowl.cli.read.v1",
      data: RawJSON(
        encoding: ReadResponseData(
          target: ReadResponseTarget(
            worktree: ListWorktree(
              id: "Prowl:/Projects/Prowl",
              name: "Prowl",
              path: "/Projects/Prowl",
              rootPath: "/Projects/Prowl",
              kind: "git"
            ),
            tab: ReadResponseTab(id: "tab-1", title: "Prowl 1", selected: true),
            pane: ReadResponsePane(id: "pane-1", title: "zsh", cwd: "/Projects/Prowl", focused: true)
          ),
          mode: "snapshot",
          last: nil,
          source: "detection",
          truncated: false,
          lineCount: 2,
          text: "active-line-1\nactive-line-2"
        ))
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["read", "--source", "detection", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .read(let input) = envelope.command {
      XCTAssertEqual(input.source, .detection)
    } else {
      XCTFail("Expected read command envelope")
    }

    let payload = try jsonObject(from: result.stdout)
    let data = try XCTUnwrap(payload["data"] as? [String: Any])
    XCTAssertEqual(data["source"] as? String, "detection")
  }

  func testReadDetectionSourceRejectsUnhonoredSource() throws {
    let socketPath = temporarySocketPath(suffix: "read-detection-unhonored")
    let response = try CommandResponse(
      ok: true,
      command: "read",
      schemaVersion: "prowl.cli.read.v1",
      data: RawJSON(
        encoding: ReadResponseData(
          target: ReadResponseTarget(
            worktree: ListWorktree(
              id: "Prowl:/Projects/Prowl",
              name: "Prowl",
              path: "/Projects/Prowl",
              rootPath: "/Projects/Prowl",
              kind: "git"
            ),
            tab: ReadResponseTab(id: "tab-1", title: "Prowl 1", selected: true),
            pane: ReadResponsePane(id: "pane-1", title: "zsh", cwd: "/Projects/Prowl", focused: true)
          ),
          mode: "snapshot",
          last: nil,
          source: "screen",
          truncated: false,
          lineCount: 1,
          text: "viewport"
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["read", "--source", "detection", "--json"]
    )

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.readFailed)
    XCTAssertTrue((error["message"] as? String)?.contains("did not honor") == true)
  }

  func testReadDetectionSourceRejectsUnhonoredSourceInTextModeWithoutLeakingText() throws {
    let socketPath = temporarySocketPath(suffix: "read-detection-unhonored-text")
    let response = try CommandResponse(
      ok: true,
      command: "read",
      schemaVersion: "prowl.cli.read.v1",
      data: RawJSON(
        encoding: ReadResponseData(
          target: ReadResponseTarget(
            worktree: ListWorktree(
              id: "Prowl:/Projects/Prowl",
              name: "Prowl",
              path: "/Projects/Prowl",
              rootPath: "/Projects/Prowl",
              kind: "git"
            ),
            tab: ReadResponseTab(id: "tab-1", title: "Prowl 1", selected: true),
            pane: ReadResponsePane(id: "pane-1", title: "zsh", cwd: "/Projects/Prowl", focused: true)
          ),
          mode: "snapshot",
          last: nil,
          source: "screen",
          truncated: false,
          lineCount: 1,
          text: "private viewport text"
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["read", "--source", "detection"]
    )

    XCTAssertNotEqual(result.exitCode, 0)
    XCTAssertEqual(result.stdout, "")
    XCTAssertTrue(result.stderr.contains("error [READ_FAILED]"))
    XCTAssertFalse(result.stderr.contains("private viewport text"))
    XCTAssertEqual(result.stderr.components(separatedBy: "READ_FAILED").count - 1, 1)
  }

  func testReadWithoutLastDefaultsToSnapshot() throws {
    let socketPath = temporarySocketPath(suffix: "read-snapshot")
    let response = CommandResponse(
      ok: true,
      command: "read",
      schemaVersion: "prowl.cli.read.v1"
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["read", "--json"]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .read(let input) = envelope.command {
      XCTAssertEqual(input.selector, .none)
      XCTAssertNil(input.last)
    } else {
      XCTFail("Expected read command envelope")
    }
  }

  func testReadRejectsInvalidLastBeforeTransport() throws {
    let result = try runProwl(args: ["read", "--last", "0", "--json"])

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "read")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidArgument)
  }

  func testReadRejectsMultipleSelectorsBeforeTransport() throws {
    let result = try runProwl(args: ["read", "--worktree", "Prowl", "--pane", "pane-123", "--json"])

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    XCTAssertEqual(payload["command"] as? String, "read")
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidArgument)
  }

  func testReadTextRenderingFromSocket() throws {
    let socketPath = temporarySocketPath(suffix: "read-text")
    let response = try CommandResponse(
      ok: true,
      command: "read",
      schemaVersion: "prowl.cli.read.v1",
      data: RawJSON(
        encoding: ReadResponseData(
          target: ReadResponseTarget(
            worktree: ListWorktree(
              id: "wt-1",
              name: "main",
              path: "/Projects/App",
              rootPath: "/Projects/App",
              kind: "git"
            ),
            tab: ReadResponseTab(id: "t1", title: "Tab 1", selected: true),
            pane: ReadResponsePane(id: "p1", title: "zsh", cwd: "/Projects/App", focused: true)
          ),
          mode: "last",
          last: 3,
          source: "scrollback",
          truncated: false,
          lineCount: 3,
          text: "a\nb\nc"
        ))
    )

    let (_, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: ["read"]
    )

    XCTAssertEqual(result.exitCode, 0)
    XCTAssertTrue(result.stdout.contains("Read from"), "Missing header: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("mode:"), "Missing mode line: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("source:"), "Missing source line: \(result.stdout)")
    XCTAssertTrue(result.stdout.contains("a\nb\nc"), "Missing text body: \(result.stdout)")
  }

  func testReadWaitStablePassesOptionsToEnvelope() throws {
    let socketPath = temporarySocketPath(suffix: "read-wait-stable")
    let response = CommandResponse(
      ok: true,
      command: "read",
      schemaVersion: "prowl.cli.read.v1"
    )

    let (requestData, result) = try runWithMockServer(
      socketPath: socketPath,
      response: response,
      args: [
        "read", "--wait-stable",
        "--stable-interval", "150",
        "--stable-period", "600",
        "--wait-timeout", "5",
        "--json",
      ]
    )

    XCTAssertEqual(result.exitCode, 0)
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: requestData)
    if case .read(let input) = envelope.command {
      XCTAssertTrue(input.waitStable)
      XCTAssertEqual(input.stableIntervalMs, 150)
      XCTAssertEqual(input.stablePeriodMs, 600)
      XCTAssertEqual(input.waitTimeoutSeconds, 5)
    } else {
      XCTFail("Expected read command envelope")
    }
  }

  func testReadStabilityOptionsRequireWaitStable() throws {
    let result = try runProwl(args: ["read", "--stable-interval", "150", "--json"])

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidArgument)
  }

  func testReadWaitStableRejectsOutOfRangeInterval() throws {
    let result = try runProwl(args: ["read", "--wait-stable", "--stable-interval", "10", "--json"])

    XCTAssertNotEqual(result.exitCode, 0)
    let payload = try jsonObject(from: result.stdout)
    XCTAssertEqual(payload["ok"] as? Bool, false)
    let error = try XCTUnwrap(payload["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? String, CLIErrorCode.invalidArgument)
  }

  // MARK: - Helpers


  private func runWithMockServer(
    socketPath: String,
    response: CommandResponse,
    args: [String],
    stdinData: Data? = nil,
    stdin: StdinFeed? = nil,
    environment: [String: String] = [:]
  ) throws -> (Data, CommandResult) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let responseData = try encoder.encode(response)
    return try runWithMockServer(
      socketPath: socketPath,
      responseData: responseData,
      args: args,
      stdinData: stdinData,
      stdin: stdin,
      environment: environment
    )
  }

  private func runWithMockServer(
    socketPath: String,
    responseData: Data,
    args: [String],
    stdinData: Data? = nil,
    stdin: StdinFeed? = nil,
    environment: [String: String] = [:]
  ) throws -> (Data, CommandResult) {
    try assertResponseMatchesSchema(responseData)
    let server = try MockSocketServer(socketPath: socketPath, responseData: responseData)
    defer { server.stop() }
    try server.start()

    var requestEnvironment = environment
    requestEnvironment[ProwlSocket.environmentKey] = socketPath
    let result = try runProwl(
      args: args, environment: requestEnvironment, stdin: stdin ?? stdinData.map { .data($0) } ?? .null)

    let requestData = try XCTUnwrap(server.waitForRequest(timeout: 2.0), "No request received by mock server")
    return (requestData, result)
  }

  private func assertResponseMatchesSchema(_ responseData: Data) throws {
    let response = try JSONDecoder().decode(CommandResponse.self, from: responseData)
    guard response.data != nil || response.ok == false else { return }

    let schemaText = try XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8))
    let responseText = try XCTUnwrap(String(data: responseData, encoding: .utf8))
    let schema = try Schema(instance: schemaText)
    let result = try schema.validate(instance: responseText)
    XCTAssertTrue(
      result.isValid,
      "Socket response violates JSON Schema for \(response.command) \(response.schemaVersion)."
    )
  }

  private func makeLifecyclePayload(
    resource: LifecycleResource,
    anchor: TabTarget? = nil,
    direction: CreatePaneDirection? = nil,
    launch: LifecycleCommandLaunch? = nil,
    dispatch: DispatchPendingRecord? = nil,
    warnings: [LifecycleCommandWarning]? = nil
  ) -> LifecycleCommandPayload {
    LifecycleCommandPayload(
      resource: resource,
      anchor: anchor,
      direction: direction,
      launch: launch,
      dispatch: dispatch,
      warnings: warnings,
      target: makeTabTarget()
    )
  }

  private func makeTabPayload(action: TabAction) -> TabCommandPayload {
    TabCommandPayload(action: action, target: makeTabTarget())
  }

  private func makePanePayload(action: PaneAction) -> PaneCommandPayload {
    PaneCommandPayload(action: action, target: makeTabTarget())
  }

  private func makeAgentResponse(
    id: String,
    handle: Int? = nil,
    name: String,
    status: String,
    projectName: String,
    branch: String,
    tabTitle: String,
    detectionReason: String? = nil,
    session: AgentsResponseSession? = nil,
    agentID: String? = nil
  ) -> AgentsResponseAgent {
    AgentsResponseAgent(
      id: id,
      type: name,
      name: name,
      status: status,
      rawState: status,
      detectionReason: detectionReason,
      lastChangedAt: "2026-06-13T04:12:25Z",
      project: AgentsResponseProject(name: projectName, branch: branch, path: "/Projects/\(projectName)"),
      worktree: ListWorktree(
        id: "\(projectName):/Projects/\(projectName)",
        name: branch,
        path: "/Projects/\(projectName)",
        rootPath: "/Projects/\(projectName)",
        kind: "git"
      ),
      tab: ListTab(id: "\(id)-tab", title: tabTitle, selected: true),
      pane: AgentsResponsePane(
        id: id,
        handle: handle,
        index: 1,
        title: name,
        cwd: "/Projects/\(projectName)",
        focused: false
      ),
      session: session,
      agentID: agentID
    )
  }

  private func makeTabTarget(paneID: String = "pane-123") -> TabTarget {
    TabTarget(
      worktree: TabTargetWorktree(
        id: "App:/Projects/App",
        name: "App",
        path: "/Projects/App",
        rootPath: "/Projects/App",
        kind: "git"
      ),
      tab: TabTargetTab(id: "tab-123", title: "App 1", selected: true),
      pane: TabTargetPane(id: paneID, title: "zsh", cwd: "/Projects/App", focused: true)
    )
  }

  private func runProwl(
    args: [String],
    environment: [String: String] = [:],
    stdinData: Data? = nil,
    stdin: StdinFeed? = nil
  ) throws -> CommandResult {
    let binaryPath = try ensureProwlBinary()
    var mergedEnvironment = ProcessInfo.processInfo.environment
    for (key, value) in environment {
      mergedEnvironment[key] = value
    }
    return try runProcess(
      executable: binaryPath,
      arguments: args,
      currentDirectory: packageRoot.path,
      environment: mergedEnvironment,
      stdin: stdin ?? stdinData.map { .data($0) } ?? .null
    )
  }

  private func runProwlWithDefaultSIGPIPE(
    args: [String],
    environment: [String: String],
    stdinData: Data
  ) throws -> CommandResult {
    let binaryPath = try ensureProwlBinary()
    var mergedEnvironment = ProcessInfo.processInfo.environment
    for (key, value) in environment {
      mergedEnvironment[key] = value
    }
    return try runProcess(
      executable: "/bin/sh",
      arguments: ["-c", "trap - PIPE; exec \"$@\"", "sh", binaryPath] + args,
      currentDirectory: packageRoot.path,
      environment: mergedEnvironment,
      stdinData: stdinData
    )
  }

  private func ensureProwlBinary() throws -> String {
    let candidates = [
      packageRoot.appendingPathComponent(".build/debug/prowl").path,
      packageRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/prowl").path,
      packageRoot.appendingPathComponent(".build/x86_64-apple-macosx/debug/prowl").path,
    ]

    if let existing = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
      return existing
    }

    throw NSError(
      domain: "ProwlCLITests",
      code: 1,
      userInfo: [
        NSLocalizedDescriptionKey: "Could not find prowl binary. Checked: \(candidates.joined(separator: ", "))"
      ]
    )
  }

  private func runProcess(
    executable: String,
    arguments: [String],
    currentDirectory: String,
    environment: [String: String]? = nil,
    stdinData: Data? = nil,
    stdin: StdinFeed? = nil
  ) throws -> CommandResult {
    let feed = stdin ?? stdinData.map { .data($0) } ?? .null
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory)
    if let environment {
      process.environment = environment
    }

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    let stdinPipe = Pipe()
    switch feed {
    case .null:
      // Use /dev/null so isatty(stdin) doesn't incorrectly report stdin data.
      process.standardInput = FileHandle.nullDevice
    case .data(let data):
      process.standardInput = stdinPipe
      stdinPipe.fileHandleForWriting.write(data)
      stdinPipe.fileHandleForWriting.closeFile()
    case .delayed, .open:
      process.standardInput = stdinPipe
    }

    // Process.waitUntilExit spins the run loop for each short-lived CLI invocation.
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    try process.run()
    if case .delayed(let data, let delay) = feed {
      let writer = stdinPipe.fileHandleForWriting
      // prowl can exit before the write; then the write must fail, not end the test run.
      _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
      DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
        try? writer.write(contentsOf: data)
        try? writer.close()
      }
    }
    if exited.wait(timeout: .now() + 20) == .timedOut {
      process.terminate()
      exited.wait()
      XCTFail("prowl did not exit in 20 seconds")
    }
    if case .open = feed {
      stdinPipe.fileHandleForWriting.closeFile()
    }

    let stdout = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let stderr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return CommandResult(exitCode: process.terminationStatus, stdout: stdout, stderr: stderr)
  }

  private func jsonObject(from text: String) throws -> [String: Any] {
    let data = try XCTUnwrap(text.data(using: .utf8))
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  private func assertNoRawJSONControlCharacters(
    in text: String,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    guard let data = text.data(using: .utf8) else {
      XCTFail("Output is not UTF-8", file: file, line: line)
      return
    }

    for byte in data where byte < 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D {
      XCTFail("Output contains raw control byte 0x\(String(byte, radix: 16))", file: file, line: line)
    }
  }

  /// Directory for mock-server socket files, kept deliberately short. AF_UNIX
  /// `sun_path` is capped at ~104 bytes; `NSTemporaryDirectory()` alone is ~49,
  /// so a descriptive filename can overflow and `bind()` silently
  /// truncates the path. A truncated path would not match the string we pass to
  /// `unlink()`, leaking the socket file. `/tmp` keeps the full path well under
  /// the limit (and matches the CLI's own socket convention).
  private static let socketDirectory = "/tmp"
  private static let socketPrefix = "prowl-cli-test-"

  private func temporarySocketPath(suffix: String) -> String {
    let uuid = UUID().uuidString.prefix(18)
    let filename = "\(Self.socketPrefix)\(getpid())-\(suffix)-\(uuid).sock"
    let path = (Self.socketDirectory as NSString).appendingPathComponent(filename)
    // Fail fast if a future suffix pushes the path past the sun_path limit,
    // rather than letting bind() truncate and leak the socket again.
    precondition(path.utf8.count <= 103, "Socket path exceeds AF_UNIX sun_path limit: \(path)")
    return path
  }
}

private struct OpenResponseData: Encodable {
  let invocation: String
  let requestedPath: String?
  let resolvedPath: String?
  let resolution: String
  let appLaunched: Bool

  enum CodingKeys: String, CodingKey {
    case invocation
    case requestedPath = "requested_path"
    case resolvedPath = "resolved_path"
    case resolution
    case appLaunched = "app_launched"
    case broughtToFront = "brought_to_front"
    case createdTab = "created_tab"
    case target
  }

  let broughtToFront: Bool
  let createdTab = false
  let target: OpenResponseTarget? = nil

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(invocation, forKey: .invocation)
    try container.encode(requestedPath, forKey: .requestedPath)
    try container.encode(resolvedPath, forKey: .resolvedPath)
    try container.encode(resolution, forKey: .resolution)
    try container.encode(appLaunched, forKey: .appLaunched)
    try container.encode(broughtToFront, forKey: .broughtToFront)
    try container.encode(createdTab, forKey: .createdTab)
    try container.encode(target, forKey: .target)
  }
}

private struct OpenResponseTarget: Encodable {
  let worktree: ListWorktree
  let tab: OpenResponseTab
  let pane: OpenResponsePane
}

private struct OpenResponseTab: Encodable {
  let id: String
  let title: String
  let cwd: String?
}

private struct OpenResponsePane: Encodable {
  let id: String
  let title: String
  let cwd: String?
}

private struct ListResponseData: Encodable {
  let count: Int
  let items: [ListResponseItem]
}

private struct ListResponseItem: Encodable {
  let worktree: ListWorktree
  let tab: ListTab
  let pane: ListPane
  let task: ListTask
}

private struct ListWorktree: Encodable {
  let id: String
  let name: String
  let path: String

  enum CodingKeys: String, CodingKey {
    case id
    case name
    case path
    case rootPath = "root_path"
    case kind
  }

  let rootPath: String
  let kind: String
}

private struct ListTab: Encodable {
  let id: String
  let handle: Int?
  let title: String
  let selected: Bool

  init(id: String, handle: Int? = nil, title: String, selected: Bool) {
    self.id = id
    self.handle = handle
    self.title = title
    self.selected = selected
  }
}

private struct ListPane: Encodable {
  let id: String
  let handle: Int?
  let title: String
  let cwd: String?
  let focused: Bool
  let visible: Bool?
  let agent: String?

  init(
    id: String,
    handle: Int? = nil,
    title: String,
    cwd: String?,
    focused: Bool,
    visible: Bool?,
    agent: String? = nil
  ) {
    self.id = id
    self.handle = handle
    self.title = title
    self.cwd = cwd
    self.focused = focused
    self.visible = visible
    self.agent = agent
  }
}

private struct ListTask: Encodable {
  let status: String?
}

private struct AgentsResponseData: Encodable {
  let count: Int
  let agents: [AgentsResponseAgent]
}

private struct AgentsResponseAgent: Encodable {
  let id: String
  let type: String
  let name: String
  let status: String

  enum CodingKeys: String, CodingKey {
    case id
    case type
    case name
    case status
    case rawState = "raw_state"
    case detectionReason = "detection_reason"
    case lastChangedAt = "last_changed_at"
    case project
    case worktree
    case tab
    case pane
    case session
    case agentID = "agent_id"
  }

  let rawState: String
  let detectionReason: String?
  let lastChangedAt: String
  let project: AgentsResponseProject
  let worktree: ListWorktree
  let tab: ListTab
  let pane: AgentsResponsePane
  let session: AgentsResponseSession?
  let agentID: String?
}

private struct AgentsResponseSession: Encodable {
  let id: String
  let path: String?
  let confidence: String
  let source: String
}

private struct AgentsResponseProject: Encodable {
  let name: String
  let branch: String
  let path: String
}

private struct AgentsResponsePane: Encodable {
  let id: String
  let handle: Int?
  let index: Int
  let title: String
  let cwd: String?
  let focused: Bool

  init(id: String, handle: Int? = nil, index: Int, title: String, cwd: String?, focused: Bool) {
    self.id = id
    self.handle = handle
    self.index = index
    self.title = title
    self.cwd = cwd
    self.focused = focused
  }
}

private struct FocusResponseData: Encodable {
  let requested: FocusRequested

  enum CodingKeys: String, CodingKey {
    case requested
    case resolvedVia = "resolved_via"
    case broughtToFront = "brought_to_front"
    case target
  }

  let resolvedVia: String
  let broughtToFront: Bool
  let target: FocusResponseTarget
}

private struct FocusRequested: Encodable {
  let selector: String
  let value: String?
}

private struct FocusResponseTarget: Encodable {
  let worktree: ListWorktree
  let tab: FocusResponseTab
  let pane: FocusResponsePane
}

private struct FocusResponseTab: Encodable {
  let id: String
  let title: String
  let selected: Bool
}

private struct FocusResponsePane: Encodable {
  let id: String
  let title: String
  let cwd: String?
  let focused: Bool
}

private struct SendResponseData: Encodable {
  let target: SendResponseTarget
  let input: SendResponseInput

  enum CodingKeys: String, CodingKey {
    case target
    case input
    case createdTab = "created_tab"
    case wait
  }

  let createdTab: Bool
  let wait: SendResponseWait?

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(target, forKey: .target)
    try container.encode(input, forKey: .input)
    try container.encode(createdTab, forKey: .createdTab)
    if let wait {
      try container.encode(wait, forKey: .wait)
    } else {
      try container.encodeNil(forKey: .wait)
    }
  }
}

private struct SendResponseTarget: Encodable {
  let worktree: ListWorktree
  let tab: SendResponseTab
  let pane: SendResponsePane
}

private struct SendResponseTab: Encodable {
  let id: String
  let title: String
  let selected: Bool
}

private struct SendResponsePane: Encodable {
  let id: String
  let title: String
  let cwd: String?
  let focused: Bool
}

private struct SendResponseInput: Encodable {
  let source: String
  let characters: Int
  let bytes: Int

  enum CodingKeys: String, CodingKey {
    case source
    case characters
    case bytes
    case trailingEnterSent = "trailing_enter_sent"
  }

  let trailingEnterSent: Bool

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(source, forKey: .source)
    try container.encode(characters, forKey: .characters)
    try container.encode(bytes, forKey: .bytes)
    try container.encode(trailingEnterSent, forKey: .trailingEnterSent)
  }
}

private struct SendResponseWait: Encodable {
  let exitCode: Int?
  let durationMs: Int

  enum CodingKeys: String, CodingKey {
    case exitCode = "exit_code"
    case durationMs = "duration_ms"
  }
}

private struct KeyResponseData: Encodable {
  let requested: KeyResponseRequested
  let key: KeyResponseKey
  let delivery: KeyResponseDelivery
  let target: KeyResponseTarget
}

private struct KeyResponseRequested: Encodable {
  let token: String
  let `repeat`: Int
}

private struct KeyResponseKey: Encodable {
  let normalized: String
  let category: String
}

private struct KeyResponseDelivery: Encodable {
  let attempted: Int
  let delivered: Int
  let mode: String
}

private struct KeyResponseTarget: Encodable {
  let worktree: ListWorktree
  let tab: KeyResponseTab
  let pane: KeyResponsePane
}

private struct KeyResponseTab: Encodable {
  let id: String
  let title: String
  let selected: Bool
}

private struct KeyResponsePane: Encodable {
  let id: String
  let title: String
  let cwd: String?
  let focused: Bool
}

private struct ReadResponseData: Encodable {
  let target: ReadResponseTarget
  let mode: String
  let last: Int?
  let source: String
  let truncated: Bool

  enum CodingKeys: String, CodingKey {
    case target
    case mode
    case last
    case source
    case truncated
    case lineCount = "line_count"
    case text
  }

  let lineCount: Int
  let text: String
}

private struct ReadResponseTarget: Encodable {
  let worktree: ListWorktree
  let tab: ReadResponseTab
  let pane: ReadResponsePane
}

private struct ReadResponseTab: Encodable {
  let id: String
  let title: String
  let selected: Bool
}

private struct ReadResponsePane: Encodable {
  let id: String
  let title: String
  let cwd: String?
  let focused: Bool
}

private struct CommandResult {
  let exitCode: Int32
  let stdout: String
  let stderr: String
}

private final class MockSocketServer: @unchecked Sendable {
  private let socketPath: String
  private let responseData: Data
  private let responseByteDelayMicroseconds: useconds_t
  private let closesAfterRequestLength: Bool

  private var serverFD: Int32 = -1
  private var receivedRequestData: Data?
  private let lock = NSLock()
  private let requestSemaphore = DispatchSemaphore(value: 0)

  init(
    socketPath: String,
    responseData: Data,
    responseByteDelayMicroseconds: useconds_t = 0,
    closesAfterRequestLength: Bool = false
  ) throws {
    self.socketPath = socketPath
    self.responseData = responseData
    self.responseByteDelayMicroseconds = responseByteDelayMicroseconds
    self.closesAfterRequestLength = closesAfterRequestLength
  }

  deinit { stop() }

  /// Idempotent teardown: closes the listening socket and removes its file.
  /// Invoked via `defer` from the test helper so cleanup does not rely on
  /// non-deterministic `deinit` timing — the accept loop runs on a background
  /// queue, which can delay ARC release and leave the bound socket file behind.
  func stop() {
    if serverFD >= 0 {
      close(serverFD)
      serverFD = -1
    }
    unlink(socketPath)
  }

  func start() throws {
    unlink(socketPath)

    serverFD = socket(AF_UNIX, SOCK_STREAM, 0)
    guard serverFD >= 0 else {
      throw MockSocketError.socketCreateFailed
    }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)

    let pathBytes = Array(socketPath.utf8)
    let maxLength = MemoryLayout.size(ofValue: addr.sun_path) - 1
    let copyLength = min(pathBytes.count, maxLength)

    withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
      for index in 0..<copyLength {
        buffer[index] = pathBytes[index]
      }
      buffer[copyLength] = 0
    }

    let bindResult = withUnsafePointer(to: &addr) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { addrPointer in
        bind(serverFD, addrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }

    guard bindResult == 0 else {
      throw MockSocketError.bindFailed
    }

    guard listen(serverFD, 1) == 0 else {
      throw MockSocketError.listenFailed
    }

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self else { return }
      let clientFD = accept(self.serverFD, nil, nil)
      guard clientFD >= 0 else { return }
      defer { close(clientFD) }
      var noSigPipe: Int32 = 1
      _ = withUnsafePointer(to: &noSigPipe) {
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, $0, socklen_t(MemoryLayout<Int32>.size))
      }

      do {
        let lengthData = try self.readExact(fd: clientFD, count: 4)
        if self.closesAfterRequestLength {
          self.requestSemaphore.signal()
          return
        }
        let bodyLength = lengthData.withUnsafeBytes {
          UInt32(bigEndian: $0.load(as: UInt32.self))
        }
        let body = try self.readExact(fd: clientFD, count: Int(bodyLength))

        self.lock.lock()
        self.receivedRequestData = body
        self.lock.unlock()
        self.requestSemaphore.signal()

        var responseLength = UInt32(self.responseData.count).bigEndian
        try withUnsafeBytes(of: &responseLength) { lengthBytes in
          try self.writeAll(fd: clientFD, bytes: lengthBytes)
        }
        if self.responseByteDelayMicroseconds == 0 {
          try self.responseData.withUnsafeBytes { bytes in
            try self.writeAll(fd: clientFD, bytes: bytes)
          }
        } else {
          for byte in self.responseData {
            var value = byte
            try withUnsafeBytes(of: &value) { try self.writeAll(fd: clientFD, bytes: $0) }
            usleep(self.responseByteDelayMicroseconds)
          }
        }
      } catch {
        self.requestSemaphore.signal()
      }
    }
  }

  func waitForRequest(timeout: TimeInterval) -> Data? {
    let result = requestSemaphore.wait(timeout: .now() + timeout)
    guard result == .success else { return nil }

    lock.lock()
    defer { lock.unlock() }
    return receivedRequestData
  }

  private func readExact(fd: Int32, count: Int) throws -> Data {
    var data = Data(capacity: count)
    var remaining = count
    let bufferSize = min(count, 65536)
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 1)
    defer { buffer.deallocate() }

    while remaining > 0 {
      let toRead = min(remaining, bufferSize)
      let readCount = Darwin.read(fd, buffer, toRead)
      guard readCount > 0 else {
        throw MockSocketError.readFailed
      }
      data.append(buffer.assumingMemoryBound(to: UInt8.self), count: readCount)
      remaining -= readCount
    }

    return data
  }

  private func writeAll(fd: Int32, bytes: UnsafeRawBufferPointer) throws {
    var offset = 0
    while offset < bytes.count {
      let written = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
      guard written > 0 else {
        throw MockSocketError.writeFailed
      }
      offset += written
    }
  }
}

private enum MockSocketError: Error {
  case socketCreateFailed
  case bindFailed
  case listenFailed
  case readFailed
  case writeFailed
}

private final class PermissionDeniedSocket {
  private let socketPath: String
  private var serverFD: Int32 = -1

  init(socketPath: String) {
    self.socketPath = socketPath
  }

  deinit { stop() }

  func start() throws {
    unlink(socketPath)
    serverFD = socket(AF_UNIX, SOCK_STREAM, 0)
    guard serverFD >= 0 else {
      throw MockSocketError.socketCreateFailed
    }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8)
    let maxLength = MemoryLayout.size(ofValue: addr.sun_path) - 1
    let copyLength = min(pathBytes.count, maxLength)
    withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
      for index in 0..<copyLength {
        buffer[index] = pathBytes[index]
      }
      buffer[copyLength] = 0
    }

    let bindResult = withUnsafePointer(to: &addr) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { addrPointer in
        bind(serverFD, addrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard bindResult == 0 else {
      throw MockSocketError.bindFailed
    }
    guard listen(serverFD, 1) == 0 else {
      throw MockSocketError.listenFailed
    }
    guard chmod(socketPath, 0) == 0 else {
      throw MockSocketError.bindFailed
    }
  }

  func stop() {
    if serverFD >= 0 {
      close(serverFD)
      serverFD = -1
    }
    chmod(socketPath, S_IRUSR | S_IWUSR)
    unlink(socketPath)
  }
}
