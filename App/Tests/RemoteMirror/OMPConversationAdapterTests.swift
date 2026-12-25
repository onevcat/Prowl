import Foundation
import Testing

@testable import Prowl

struct OMPConversationAdapterTests {
  private typealias Event = MirrorConversationEvent

  private func message(_ fields: MirrorConversationRecord, id: String = "entry") -> MirrorConversationRecord {
    ["type": "message", "id": id, "message": fields]
  }

  private func run(_ records: [MirrorConversationRecord]) -> [Event] {
    var adapter = OMPConversationAdapter()
    return records.flatMap { adapter.events(for: $0) }
  }

  @Test func partialReplayKeepsOneSessionAndWaitsForACompleteLine() throws {
    let pipeline = try #require(MirrorTranscriptPipeline(agent: .omp))
    let slot = #"{"type":"title","v":1,"title":"Current title"}"#
    let header = #"{"type":"session","id":"ours","title":"Old title","cwd":"/repo"}"#
    let head = Data("\(slot)\n\(header)\n".utf8)
    let start = #"{"type":"message","message":{"role":"user","timestamp":1000,"content":"hel"#
    let data = Data("tail of title\n\(header)\n\(start)".utf8)
    let replay = pipeline.ingest(.replay(data, head: head, startsMidRecord: true))
    #expect(replay.events.map(\.kind) == [.sessionStarted])
    guard case .session(let session) = try #require(replay.events.first).payload else {
      Issue.record("expected a session")
      return
    }
    #expect(session.id == "ours" && session.title == "Current title" && session.cwd == "/repo")
    let more = pipeline.ingest(.appended(Data("lo\"}}\r\n".utf8)))
    #expect(more.events.map(\.kind) == [.turnStarted, .userMessage])
    guard case .message(let user) = try #require(more.events.last).payload else {
      Issue.record("expected a user message")
      return
    }
    #expect(user.text.text == "hello" && more.events.last?.timestamp == Date(timeIntervalSince1970: 1))
  }

  @Test func compactionAndClearHaveDifferentBoundaries() throws {
    let events = run([
      ["type": "session", "id": "s"],
      ["type": "title_change", "title": "Review"],
      ["type": "model_change", "model": "local/main"],
      ["type": "model_change", "role": "default", "model": "local/main"],
      ["type": "model_change", "role": "smol", "model": "local/small"],
      message(["role": "user", "content": "one"], id: "old"),
      ["type": "compaction", "summary": "private"],
      ["type": "reset_boundary", "activeLeafId": NSNull()],
      ["type": "reset_boundary"],
      message(["role": "assistant", "content": [], "stopReason": "aborted"]),
    ])
    try #require(
      events.map(\.kind) == [
        .sessionStarted, .sessionUpdated, .sessionUpdated, .turnStarted, .userMessage, .contextCompacted,
        .sessionChanged, .sessionStarted, .turnCompleted,
      ])
    guard case .session(let changed) = events[6].payload, case .session(let session) = events[7].payload,
      case .turn(let turn) = events[8].payload
    else {
      Issue.record("expected a session change and a fresh turn")
      return
    }
    #expect(changed.reason == .clear)
    #expect(session.id == "s" && session.title == "Review" && session.model == "local/main")
    #expect(turn.status == .aborted && turn.id == nil)
  }

  @Test func publicBlocksKeepTheirOrderWithoutPrivateData() throws {
    let events = run([
      ["type": "custom", "data": "PRIVATE"],
      message(["role": "developer", "content": "PRIVATE"]),
      message(["role": "user", "content": "PRIVATE", "synthetic": true]),
      message(["role": "user", "content": "PRIVATE", "parentIrc": ["from": "parent"]]),
      message(
        [
          "role": "user",
          "content": [["type": "text", "text": "look"], ["type": "image", "data": "PRIVATE"]],
        ], id: "question"),
      message([
        "role": "assistant", "stopReason": "toolUse", "providerPayload": ["items": ["PRIVATE"]],
        "content": [
          ["type": "thinking", "thinking": "PRIVATE"], ["type": "redactedThinking", "data": "PRIVATE"],
          ["type": "text", "text": "before", "textSignature": "PRIVATE"],
          ["type": "toolCall", "id": "a", "name": "bash", "arguments": ["command": "pwd", "env": "PRIVATE"]],
          ["type": "text", "text": "after"],
          ["type": "toolCall", "id": "b", "name": "plugin", "arguments": ["command": "PRIVATE", "path": "PRIVATE"]],
        ],
      ]),
      message([
        "role": "toolResult", "toolCallId": "b", "toolName": "plugin", "isError": false,
        "content": [["type": "text", "text": "answer"], ["type": "internal", "text": "PRIVATE"]],
        "details": ["diff": "PRIVATE"],
      ]),
      message([
        "role": "toolResult", "toolCallId": "a", "toolName": "bash", "isError": true,
        "content": [["type": "text", "text": "failed"]], "details": ["exitCode": 1, "wallTimeMs": 1234.5],
      ]),
      message(["role": "user", "content": "stop", "steering": true]),
      message(["role": "assistant", "content": [], "stopReason": "error", "errorMessage": "PRIVATE"]),
    ])
    try #require(
      events.map(\.kind) == [
        .turnStarted, .userMessage, .assistantMessage, .toolStarted, .assistantMessage, .toolStarted,
        .toolCompleted, .toolCompleted, .userMessage, .turnCompleted,
      ])
    guard case .message(let user) = events[1].payload, case .message(let before) = events[2].payload,
      case .toolStart(let shell) = events[3].payload, case .message(let after) = events[4].payload,
      case .toolStart(let plugin) = events[5].payload, case .toolEnd(let answer) = events[6].payload,
      case .toolEnd(let failure) = events[7].payload, case .turn(let turn) = events[9].payload
    else {
      Issue.record("unexpected message payloads")
      return
    }
    #expect(user.text.text == "look" && user.images == 1)
    #expect(before.text.text == "before" && after.text.text == "after")
    #expect(shell.command == "pwd" && shell.kind == .shell && shell.id == failure.id)
    #expect(failure.status == .error && failure.exitCode == 1 && failure.output?.text == "failed")
    #expect(failure.durationMs == 1234)
    #expect(plugin.kind == .other && plugin.title == "plugin" && plugin.id == answer.id)
    #expect(answer.status == .succeeded && answer.output?.text == "answer")
    #expect(turn.id == "question" && turn.status == .aborted && turn.reason == "error")
    let wire = try JSONEncoder().encode(events)
    let json = try #require(String(bytes: wire, encoding: .utf8))
    #expect(!json.contains("PRIVATE"))
  }

  @Test func editSendsOnlyThePathAndBoundedResult() throws {
    let long = String(repeating: "界", count: 4096)
    let events = run([
      message([
        "role": "assistant", "stopReason": "toolUse",
        "content": [
          [
            "type": "toolCall", "id": "edit", "name": "edit",
            "arguments": ["input": "@@:open File.swift\n@@:find\nPRIVATE\n@@:rep\nPRIVATE"],
          ]
        ],
      ]),
      message([
        "role": "toolResult", "toolCallId": "edit", "toolName": "edit", "isError": false,
        "content": [["type": "text", "text": long]],
        "details": ["diff": long, "oldText": "PRIVATE", "newText": "PRIVATE"],
      ]),
    ])
    guard case .toolStart(let call) = try #require(events.first).payload,
      case .toolEnd(let end) = try #require(events.last).payload
    else {
      Issue.record("expected an edit and its result")
      return
    }
    #expect(call.path == "File.swift")
    #expect(end.output == MirrorBoundedText(long))
    #expect(end.diff == MirrorBoundedText(long, limit: MirrorBoundedText.diffLimit))
    let wire = try JSONEncoder().encode(events)
    let json = try #require(String(bytes: wire, encoding: .utf8))
    #expect(!json.contains("PRIVATE"))
  }

  @Test func missingStartsSurviveButMalformedResultsDoNotReportSuccess() throws {
    let events = run([
      message(["role": "toolResult", "toolCallId": "bad", "isError": 0]),
      message(["role": "toolResult", "isError": false]),
      message([
        "role": "toolResult", "toolCallId": "early", "toolName": "read", "isError": false,
        "content": [["type": "image", "data": "PRIVATE"]],
      ]),
    ])
    #expect(events.map(\.kind) == [.toolCompleted])
    guard case .toolEnd(let end) = try #require(events.first).payload else {
      Issue.record("expected the result without its start")
      return
    }
    #expect(end.id == "early" && end.name == "read" && end.isImage == true && end.output == nil)
  }
}
