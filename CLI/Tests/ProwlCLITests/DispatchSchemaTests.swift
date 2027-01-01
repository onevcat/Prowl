import Foundation
import JSONSchema
import ProwlCLIContracts
import XCTest

final class DispatchSchemaTests: XCTestCase {
  func testSchemaPublishesGovernedDispatchDefinitionsAndErrorDetails() throws {
    let root = try XCTUnwrap(
      JSONSerialization.jsonObject(with: ProwlCLIContractBundle.schemaData) as? [String: Any]
    )
    let definitions = try XCTUnwrap(root["$defs"] as? [String: Any])
    for name in [
      "dispatchPendingRecord",
      "dispatchCompletedRecord",
      "dispatchGoneRecord",
      "dispatchInterruptedRecord",
      "dispatchAbandonedRecord",
      "dispatchRecord",
      "agentSignals",
      "agentWaitScreen",
      "taskReadResponse", "taskDoneResponse", "taskFailResponse",
      "agentsDispatchResponse",
      "agentsDispatchErrorDetails",
      "agentsDispatchCompleteResponse",
      "agentsDispatchAbandonResponse",
      "agentsWaitResponse",
    ] {
      XCTAssertNotNil(definitions[name], "Missing schema definition: \(name)")
    }

    let error = try XCTUnwrap(definitions["error"] as? [String: Any])
    let properties = try XCTUnwrap(error["properties"] as? [String: Any])
    XCTAssertNotNil(properties["details"])
    XCTAssertEqual(Set(try XCTUnwrap(error["required"] as? [String])), ["code", "message"])
  }

  func testSchemaAcceptsStrictDispatchSuccessAndWaitFailureFixtures() throws {
    let completion = #"{"ok":true,"command":"agents.dispatch-complete","schema_version":"prowl.cli.agents.dispatch-complete.v1","data":{"target":{"worktree":{"id":"wt","name":"main","path":"/Projects/Prowl","root_path":"/Projects/Prowl","kind":"git"},"tab":{"id":"tab","title":"Tab","selected":true},"pane":{"id":"pane","title":"Pane","cwd":"/Projects/Prowl","focused":true}},"receipt":{"id":"d1","state":"completed","outcome":"succeeded","summary":"Done","created_at":"2026-08-23T02:00:00.000Z","completed_at":"2026-08-23T02:01:00.000Z"},"replayed":false}}"#
    let timeout = #"{"ok":false,"command":"agents.wait","schema_version":"prowl.cli.agents.wait.v1","error":{"code":"WAIT_TIMEOUT","message":"Timed out.","details":{"mode":"dispatch","waited_ms":600000,"target":{"worktree":{"id":"wt","name":"main","path":"/Projects/Prowl","root_path":"/Projects/Prowl","kind":"git"},"tab":{"id":"tab","title":"Tab","selected":true},"pane":{"id":"pane","title":"Pane","cwd":"/Projects/Prowl","focused":true}},"record":{"id":"d1","state":"pending","created_at":"2026-08-23T02:00:00.000Z"},"screen":{"status":"unavailable","requested_lines":20,"source":"detection","waited_ms":0}}}}"#

    try assertValid(completion)
    for verb in ["task.done", "task.fail"] {
      try assertValid(completion.replacingOccurrences(of: "agents.dispatch-complete", with: verb))
    }
    try assertValid(timeout)
    let held = timeout.replacingOccurrences(
      of: #""mode":"dispatch""#, with: #""mode":"dispatch","queue_reason":"unconfirmed_input""#)
    try assertValid(held)
    try assertInvalid(held.replacingOccurrences(of: "unconfirmed_input", with: "other"))
    let interrupted = timeout.replacingOccurrences(of: "WAIT_TIMEOUT", with: "DISPATCH_INTERRUPTED")
      .replacingOccurrences(
        of: #""state":"pending""#, with: #""state":"interrupted","interrupted_at":"2026-08-23T02:01:00.000Z""#)
    try assertValid(interrupted)
    // A6a: an interrupted record names its cause and the agent of its binding.
    let resumable = interrupted.replacingOccurrences(
      of: #""mode":"dispatch""#, with: #""mode":"dispatch","cause":"app.pane-closed","agent_id":"agent-1""#)
    try assertValid(resumable)
    try assertValid(resumable.replacingOccurrences(of: #","agent_id":"agent-1""#, with: ""))
    try assertInvalid(resumable.replacingOccurrences(of: "app.pane-closed", with: "app.surface_closed"))
    try assertInvalid(resumable.replacingOccurrences(of: #""cause":"app.pane-closed","#, with: ""))
    try assertInvalid(resumable.replacingOccurrences(of: #""agent_id":"agent-1""#, with: #""agent_id":"""#))
    let pendingWithCause = timeout.replacingOccurrences(
      of: #""mode":"dispatch""#, with: #""mode":"dispatch","cause":"app.restart""#)
    try assertInvalid(pendingWithCause)
  }

  func testSchemaAcceptsDispatchSuccessAndStructuredRefusalsButNotUnknownDetails() throws {
    let target =
      #"{"worktree":{"id":"wt","name":"main","path":"/Projects/Prowl","root_path":"/Projects/Prowl","kind":"git"},"tab":{"id":"tab","title":"Tab","selected":true},"pane":{"id":"pane","title":"Pane","cwd":"/Projects/Prowl","focused":true}}"#
    let success =
      #"{"ok":true,"command":"agents.dispatch","schema_version":"prowl.cli.agents.dispatch.v1","data":{"target":"# + target
      + #","dispatch":{"id":"d2","state":"pending","created_at":"2026-08-29T02:00:00.000Z"}}}"#
    let pending =
      #"{"ok":false,"command":"agents.dispatch","schema_version":"prowl.cli.agents.dispatch.v1","error":{"code":"DISPATCH_PENDING","message":"Pending.","details":{"target":"# + target
      + #","record":{"id":"d1","state":"pending","created_at":"2026-08-29T02:00:00.000Z"}}}}"#
    let busy =
      #"{"ok":false,"command":"agents.dispatch","schema_version":"prowl.cli.agents.dispatch.v1","error":{"code":"DISPATCH_TARGET_BUSY","message":"Busy.","details":{"target":"# + target
      + #","observation":{"status":"working","raw_state":"working","source":"detection","confidence":"heuristic","at":"2026-08-29T02:00:00.000Z","revision":3},"signals":{"channels":[]}}}}"#
    let unknown =
      #"{"ok":false,"command":"agents.dispatch","schema_version":"prowl.cli.agents.dispatch.v1","error":{"code":"DISPATCH_PENDING","message":"Pending.","details":{"target":"# + target
      + #","waited_ms":1}}}"#
    let extraData =
      #"{"ok":true,"command":"agents.dispatch","schema_version":"prowl.cli.agents.dispatch.v1","data":{"target":"# + target
      + #","dispatch":{"id":"d2","state":"pending","created_at":"2026-08-29T02:00:00.000Z"},"delivered":true}}"#
    let draft =
      #"{"ok":false,"command":"agents.dispatch","schema_version":"prowl.cli.agents.dispatch.v1","error":{"code":"DISPATCH_TARGET_BUSY","message":"Draft.","details":{"target":"# + target
      + #","input":{"reason":"draft","draft":{"text":"git push","is_complete":true},"replaceable":true,"recovery":"stash"}}}}"#
    let replaced =
      #"{"ok":true,"command":"agents.dispatch","schema_version":"prowl.cli.agents.dispatch.v1","data":{"target":"# + target
      + #","dispatch":{"id":"d2","state":"pending","created_at":"2026-08-29T02:00:00.000Z"},"replaced_draft":{"text":"git push","is_complete":true,"recovery":"stash","cleared":false}}}"#
    let unknownReason =
      #"{"ok":false,"command":"agents.dispatch","schema_version":"prowl.cli.agents.dispatch.v1","error":{"code":"DISPATCH_TARGET_BUSY","message":"Draft.","details":{"target":"# + target
      + #","input":{"reason":"merged","replaceable":false}}}}"#

    let read =
      #"{"ok":true,"command":"task.read","schema_version":"prowl.cli.task.read.v1","data":{"target":"# + target
      + #","id":"j0123456789ab","assignment":1,"giver":"pane:lead","prompt":"review","state":"pending"}}"#
    try assertValid(read)
    let waiting = read.replacingOccurrences(
      of: #""state":"pending""#, with: #""state":"completed","viewer":"giver","submission":1,"awaiting_decision":true"#)
    try assertValid(waiting)
    try assertValid(waiting.replacingOccurrences(
      of: #""awaiting_decision":true"#, with: #""awaiting_decision":false,"decision":"merged""#))
    let gated = waiting.replacingOccurrences(of: "task.read", with: "task.gate").replacingOccurrences(
      of: #""awaiting_decision":true"#,
      with: #""awaiting_decision":false,"gate":{"workflow":"review","attempt":1,"state":"queued"}"#)
    try assertValid(gated)
    try assertInvalid(gated.replacingOccurrences(of: #""attempt":1"#, with: #""attempt":0"#))
    try assertInvalid(gated.replacingOccurrences(of: "queued", with: "approved"))
    try assertInvalid(waiting.replacingOccurrences(of: #""viewer":"giver""#, with: #""viewer":"guest""#))
    let moved = read.replacingOccurrences(of: "task.read", with: "task.move").replacingOccurrences(
      of: #""assignment":1"#, with: #""assignment":2,"status":"queued","queue_reason":"unconfirmed_input","serves":"j2""#)
    try assertValid(moved)
    try assertInvalid(moved.replacingOccurrences(of: "queued", with: "delivered"))
    for verb in ["task.accept", "task.return", "task.cancel", "task.move"] {
      let decision = read.replacingOccurrences(of: "task.read", with: verb).replacingOccurrences(
        of: #""state":"pending""#, with: #""state":"completed","submission":1,"decision":"accepted","outcome":"succeeded","facts":{"changed_files":1},"summary":"done","replayed":false"#)
      try assertValid(decision)
      try assertInvalid(decision.replacingOccurrences(of: "accepted", with: "wrong"))
      let held = decision.replacingOccurrences(
        of: #""decision":"accepted""#,
        with: #""decision":"accepted","serves":"j2","still_held":{"id":"j2","assignment":1,"brief":true}"#)
      try assertValid(held)
      try assertInvalid(held.replacingOccurrences(of: #""id":"j2","#, with: ""))
    }
    try assertInvalid(read.replacingOccurrences(of: #""assignment":1,"#, with: ""))
    try assertValid(success)
    for status in ["delivered", "queued"] {
      try assertValid(success.replacingOccurrences(
        of: #""dispatch":{"#, with: #""status":"\#(status)","assignment":1,"dispatch":{"#))
    }
    let queued = success.replacingOccurrences(
      of: #""dispatch":{"#, with: #""status":"queued","queue_reason":"unconfirmed_input","dispatch":{"#)
    let message =
      #"{"ok":true,"command":"message","schema_version":"prowl.cli.message.v1","data":{"target":"# + target
      + #","status":"queued","message_id":"m1","sender":"driver","queue_reason":"unconfirmed_input"}}"#
    for receipt in [queued, message] {
      try assertValid(receipt)
      try assertInvalid(receipt.replacingOccurrences(of: "queued", with: "delivered"))
    }
    try assertValid(pending)
    try assertValid(busy)
    try assertValid(draft)
    try assertValid(replaced)
    try assertInvalid(unknown)
    try assertInvalid(extraData)
    try assertInvalid(unknownReason)
  }

  func testSchemaRejectsCrossVariantFieldsAndUnknownWaitDetails() throws {
    let invalidRecord = #"{"ok":true,"command":"agents.dispatch-complete","schema_version":"prowl.cli.agents.dispatch-complete.v1","data":{"target":{"worktree":{"id":"wt","name":"main","path":"/Projects/Prowl","root_path":"/Projects/Prowl","kind":"git"},"tab":{"id":"tab","title":"Tab","selected":true},"pane":{"id":"pane","title":"Pane","cwd":"/Projects/Prowl","focused":true}},"receipt":{"id":"d1","state":"completed","outcome":"succeeded","summary":"Done","created_at":"now","completed_at":"later","gone_at":"illegal"},"replayed":false}}"#
    let invalidDetails = #"{"ok":false,"command":"agents.wait","schema_version":"prowl.cli.agents.wait.v1","error":{"code":"WAIT_TIMEOUT","message":"Timed out.","details":{"mode":"dispatch","waited_ms":1,"unexpected":true}}}"#

    try assertInvalid(invalidRecord)
    try assertInvalid(invalidDetails)
  }

  private func assertValid(_ instance: String) throws {
    let schemaText = try XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8))
    let result = try Schema(instance: schemaText).validate(instance: instance)
    XCTAssertTrue(result.isValid, "Expected valid schema fixture: \(result.errors ?? [])")
  }

  private func assertInvalid(_ instance: String) throws {
    let schemaText = try XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8))
    let result = try Schema(instance: schemaText).validate(instance: instance)
    XCTAssertFalse(result.isValid)
  }
}
