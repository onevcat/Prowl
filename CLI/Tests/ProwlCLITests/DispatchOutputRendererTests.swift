import Foundation
import ProwlCLIShared
import XCTest

@testable import prowl

final class DispatchOutputRendererTests: XCTestCase {
  func testTaskTextEscapesControlCharacters() {
    let task = TaskReadPayload(
      id: "j2", assignment: 2, giver: "lead", target: Self.target, prompt: "a\u{1b}[31m\n\tb", state: .pending)
    XCTAssertTrue(OutputRenderer.taskReadText(task).hasSuffix("a\\u{1B}[31m\n\tb"))
  }

  func testQueuedPointerAndParent() {
    var task = TaskReadPayload(
      id: "j2", assignment: 2, giver: "lead", target: Self.target, prompt: "Check.", state: .pending)
    task.serves = "j1"
    task.status = .queued
    task.queueReason = .unconfirmedInput
    let text = OutputRenderer.taskReadText(task)
    XCTAssertTrue(text.contains("Serves: j1\nPointer: queued to \(Self.target.pane.id)"))
    XCTAssertTrue(text.contains("queue reason: unconfirmed_input"))
  }

  func testAcceptedTaskNamesTheTaskThatIsStillHeld() {
    var task = TaskReadPayload(
      id: "j2", assignment: 1, giver: "lead", target: Self.target, prompt: "Check.", state: .completed)
    task.decision = .accepted
    task.viewer = .giver
    task.serves = "j1"
    XCTAssertFalse(OutputRenderer.taskReadText(task).contains("still hold"))
    task.stillHeld = HeldTask(id: "j1", assignment: 3)
    XCTAssertTrue(
      OutputRenderer.taskReadText(task).contains("prowl task done j1 --assignment 3 --summary \"<result>\""))
    task.stillHeld = HeldTask(id: "j1", assignment: 3, brief: true)
    let brief = OutputRenderer.taskReadText(task)
    XCTAssertTrue(brief.contains("prowl mission report --kind result"))
    XCTAssertFalse(brief.contains("task done"))
  }

  func testTaskReadShowsWhoDecidesAndWhatAnInterruptionMeans() {
    func render(_ state: DispatchRecordState, viewer: TaskReadPayload.Viewer, failed: Bool = false) -> String {
      var task = TaskReadPayload(
        id: "j1", assignment: 1, giver: "driver", target: Self.target, prompt: "Check.", state: state)
      if state == .completed {
        task.submission = 1
        task.outcome = failed ? .failed : .succeeded
      }
      task.viewer = viewer
      task.awaitingDecision = state == .completed
      return OutputRenderer.taskReadText(task)
    }
    let submitted = render(.completed, viewer: .giver)
    XCTAssertTrue(submitted.contains("Awaiting your decision"))
    XCTAssertFalse(submitted.contains("Do not start"))
    XCTAssertTrue(render(.completed, viewer: .giver, failed: true).contains("cannot be accepted"))
    let held = render(.completed, viewer: .holder)
    XCTAssertTrue(held.contains("Awaiting the giver"))
    XCTAssertTrue(held.contains("Do not start"))
    let interrupted = render(.interrupted, viewer: .giver)
    XCTAssertTrue(interrupted.contains("task move"))
    XCTAssertFalse(interrupted.contains("Do not start"))
  }

  func testTaskHelpExplainsDecisionsAndVersions() {
    for command in ["read", "done", "fail", "accept", "return", "cancel", "move"] {
      let lines = TaskCommand.helpMessage().split(separator: "\n")
      XCTAssertTrue(
        lines.contains {
          $0.split(separator: " ").first.map(String.init) == command && $0.split(separator: " ").count > 1
        })
    }
    XCTAssertTrue(TaskCommand.Done.helpMessage().contains("assignment number"))
    XCTAssertTrue(TaskCommand.Done.helpMessage().contains("summary of"))
    XCTAssertTrue(TaskCommand.Accept.helpMessage().contains("submission number"))
  }

  func testOnlyPendingTasksCanStart() {
    for state: DispatchRecordState in [.pending, .abandoned, .completed, .gone, .interrupted] {
      let task = TaskReadPayload(
        id: "j1", assignment: 1, giver: "driver", target: Self.target, prompt: "Check this.", state: state)
      let warning = state == .pending ? "" : " Do not start this task."
      XCTAssertEqual(
        OutputRenderer.taskReadText(task),
        "Task j1 (\(state.rawValue)), assignment 1, from driver\(warning)\nCheck this.")
    }
  }

  func testCompletionAndAbandonmentReceiptsRenderDeterministically() {
    let completion = DispatchCompleteCommandPayload(
      target: Self.target,
      receipt: DispatchCompletedRecord(
        id: "d1",
        outcome: .succeeded,
        summary: "Implemented and verified.",
        createdAt: "2026-08-23T02:00:00.000Z",
        completedAt: "2026-08-23T02:01:00.000Z"
      ),
      replayed: false
    )
    XCTAssertEqual(
      OutputRenderer.dispatchCompleteText(completion),
      "Completed dispatch d1: succeeded\n  pane: pane\n  summary: Implemented and verified."
    )

    let abandonment = DispatchAbandonCommandPayload(
      target: Self.target,
      record: DispatchAbandonedRecord(
        id: "d2",
        createdAt: "2026-08-23T02:00:00.000Z",
        abandonedAt: "2026-08-23T02:01:00.000Z",
        reason: "Worker stopped reporting"
      ),
      replayed: true
    )
    XCTAssertEqual(
      OutputRenderer.dispatchAbandonText(abandonment),
      "Abandoned dispatch d2 (replayed)\n  pane: pane\n  reason: Worker stopped reporting"
    )
  }

  func testDispatchReceiptAndRefusalsRenderDeterministically() throws {
    let payload = AgentDispatchCommandPayload(
      target: Self.target,
      dispatch: DispatchPendingRecord(id: "d2", createdAt: "2026-08-29T02:00:00.000Z")
    )
    XCTAssertEqual(
      OutputRenderer.dispatchText(payload),
      "Dispatched d2 (pending)\n  pane: pane\n  created: 2026-08-29T02:00:00.000Z"
    )

    let pending = CommandError(
      code: "DISPATCH_PENDING",
      message: "Pending.",
      details: try RawJSON(
        encoding: AgentDispatchErrorDetails(
          target: Self.target,
          record: .pending(DispatchPendingRecord(id: "d1", createdAt: "2026-08-29T02:00:00.000Z"))
        ))
    )
    XCTAssertEqual(
      OutputRenderer.errorText(pending, command: "agents.dispatch"),
      "error [DISPATCH_PENDING]: Pending.\n  pane: pane\n  dispatch: d1 (pending)"
    )

    let busy = CommandError(
      code: "DISPATCH_TARGET_BUSY",
      message: "Busy.",
      details: try RawJSON(
        encoding: AgentDispatchErrorDetails(
          target: Self.target,
          observation: AgentWaitObservation(
            status: .working,
            rawState: "working",
            source: "detection",
            confidence: "heuristic",
            timestamp: "2026-08-29T02:00:00.000Z",
            revision: 3
          ),
          signals: AgentSignalsPayload(channels: [], last: nil, lastBinding: nil)
        ))
    )
    XCTAssertEqual(
      OutputRenderer.errorText(busy, command: "agents.dispatch"),
      "error [DISPATCH_TARGET_BUSY]: Busy.\n  pane: pane\n  observation: working [heuristic] via detection"
    )

    let draft = CommandError(
      code: "DISPATCH_TARGET_BUSY",
      message: "Draft.",
      details: try RawJSON(
        encoding: AgentDispatchErrorDetails(
          target: Self.target,
          input: AgentInputRefusalDetails(
            reason: .draft, draft: AgentComposerDraftPayload(text: "git push\n  --force", isComplete: true),
            replaceable: true, recovery: .stash)
        ))
    )
    XCTAssertEqual(
      OutputRenderer.errorText(draft, command: "agents.dispatch"),
      "error [DISPATCH_TARGET_BUSY]: Draft.\n  pane: pane\n  input: draft (--on-draft replace clears it)\n"
        + "  draft: “git push --force”"
    )
    let hidden = CommandError(
      code: "DISPATCH_TARGET_BUSY",
      message: "Draft.",
      details: try RawJSON(
        encoding: AgentDispatchErrorDetails(
          target: Self.target,
          input: AgentInputRefusalDetails(
            reason: .draft, draft: AgentComposerDraftPayload(text: "[Image #1]", isComplete: false),
            replaceable: false)
        ))
    )
    XCTAssertEqual(
      OutputRenderer.errorText(hidden, command: "agents.dispatch"),
      "error [DISPATCH_TARGET_BUSY]: Draft.\n  pane: pane\n  input: draft\n"
        + "  draft: “[Image #1]” (partly hidden on screen)"
    )

    let replaced = AgentDispatchCommandPayload(
      target: Self.target,
      dispatch: DispatchPendingRecord(id: "d3", createdAt: "2026-11-07T02:00:00.000Z"),
      replacedDraft: AgentReplacedDraftPayload(text: String(repeating: "长", count: 70), isComplete: true, recovery: .stash)
    )
    XCTAssertEqual(
      OutputRenderer.dispatchText(replaced),
      "Dispatched d3 (pending)\n  pane: pane\n  created: 2026-11-07T02:00:00.000Z\n  replaced draft: “"
        + String(repeating: "长", count: 60)
        + "…” (stashed; the agent puts it back in the input box after the message)"
    )
  }

  func testDispatchOverADraftThatDidNotClearSaysSo() throws {
    let payload = AgentDispatchCommandPayload(
      target: Self.target,
      dispatch: DispatchPendingRecord(id: "d4", createdAt: "2026-12-03T02:00:00.000Z"),
      replacedDraft: AgentReplacedDraftPayload(text: "Ask Codex", isComplete: false, recovery: nil, cleared: false)
    )
    XCTAssertEqual(
      OutputRenderer.dispatchText(payload),
      "Dispatched d4 (pending)\n  pane: pane\n  created: 2026-12-03T02:00:00.000Z\n"
        + "  draft not cleared, sent anyway: “Ask Codex”"
    )
    // A Host from before `cleared` never delivered over a draft.
    let old = try JSONDecoder().decode(
      AgentReplacedDraftPayload.self, from: Data(#"{"text":"a","is_complete":true}"#.utf8))
    XCTAssertTrue(old.cleared)
  }

  func testWaitSuccessRendersModeProvenanceAndSummary() {
    for milliseconds in [0, 125] {
      let payload = AgentWaitCommandPayload.dispatch(
        AgentDispatchWaitPayload(
          waitedMilliseconds: milliseconds,
          target: Self.target,
          receipt: DispatchCompletedRecord(
            id: "d1",
            outcome: .succeeded,
            summary: "Done",
            createdAt: "2026-08-23T02:00:00.000Z",
            completedAt: "2026-08-23T02:01:00.000Z"
          ),
          signals: AgentSignalsPayload(channels: [], last: nil, lastBinding: nil)
        )
      )

      XCTAssertEqual(
        OutputRenderer.agentWaitText(payload),
        "Dispatch d1 succeeded (waited \(milliseconds) ms)\n  pane: pane\n  summary: Done"
      )
    }
  }

  func testUnconfirmedInputIsVisibleOnBothQueueReceiptsAndWait() throws {
    let pending = DispatchPendingRecord(id: "d1", createdAt: "now")
    let dispatch = AgentDispatchCommandPayload(
      target: Self.target, dispatch: pending, status: .queued, assignment: 1, queueReason: .unconfirmedInput)
    let message = MessageCommandPayload(
      status: .queued, messageID: "m", target: Self.target, sender: "driver", queueReason: .unconfirmedInput)
    let wait = AgentWaitErrorDetails.dispatch(
      .init(waitedMilliseconds: 1, target: Self.target, record: .pending(pending), queueReason: .unconfirmedInput))
    let error = CommandError(code: "WAIT_TIMEOUT", message: "Timed out.", details: try RawJSON(encoding: wait))
    for output in [
      OutputRenderer.dispatchText(dispatch), OutputRenderer.messageText(message),
      OutputRenderer.errorText(error, command: "agents.wait"),
    ] {
      XCTAssertTrue(output.contains("queue reason: unconfirmed_input"))
      XCTAssertTrue(output.contains("prowl read"))
    }
  }

  func testStructuredWaitFailureTextIncludesLastKnownRecord() throws {
    let details = AgentWaitErrorDetails.dispatch(
      AgentDispatchWaitErrorDetails(
        waitedMilliseconds: 600_000,
        target: Self.target,
        record: .pending(
          DispatchPendingRecord(id: "d1", createdAt: "2026-08-23T02:00:00.000Z")
        )
      )
    )
    let error = CommandError(
      code: "WAIT_TIMEOUT",
      message: "Timed out.",
      details: try RawJSON(encoding: details)
    )

    XCTAssertEqual(
      OutputRenderer.errorText(error, command: "agents.wait"),
      "error [WAIT_TIMEOUT]: Timed out.\n  dispatch: d1 (pending)\n  pane: pane\n  waited: 600000 ms"
    )
  }

  func testInterruptedWaitTextNamesTheCauseAndTheAgent() throws {
    let details = AgentWaitErrorDetails.dispatch(
      AgentDispatchWaitErrorDetails(
        waitedMilliseconds: 0, target: Self.target,
        record: .interrupted(
          DispatchInterruptedRecord(
            id: "j0123456789ab", createdAt: "2026-12-22T02:00:00.000Z", interruptedAt: "2026-12-22T02:01:00.000Z")),
        cause: .paneClosed, agentID: "agent-1"))
    let error = CommandError(
      code: "DISPATCH_INTERRUPTED", message: "Interrupted.", details: try RawJSON(encoding: details))

    XCTAssertEqual(
      OutputRenderer.errorText(error, command: "agents.wait"),
      "error [DISPATCH_INTERRUPTED]: Interrupted.\n  dispatch: j0123456789ab (interrupted)\n"
        + "  cause: app.pane-closed\n  agent: agent-1 (prowl agents resume agent-1)\n  pane: pane\n  waited: 0 ms"
    )
  }

  private static let target = TabTarget(
    worktree: TabTargetWorktree(
      id: "wt", name: "main", path: "/Projects/Prowl", rootPath: "/Projects/Prowl", kind: "git"
    ),
    tab: TabTargetTab(id: "tab", title: "Tab", selected: true),
    pane: TabTargetPane(id: "pane", title: "Pane", cwd: "/Projects/Prowl", focused: true)
  )
}
