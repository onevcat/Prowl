import Foundation

/// Oh My Pi session JSONL (docs-ai 087). The message array preserves the order of text and
/// calls. Results carry the call ID even when the start fell outside the replay window.
nonisolated struct OMPConversationAdapter: MirrorConversationAdapter {
  private typealias Event = MirrorConversationEvent
  private typealias Value = MirrorConversationRecordValue

  let agent = DetectedAgent.omp
  private var session = Event.Session()
  private var turnID: String?

  private static let toolKinds: [String: Event.ToolKind] = [
    "bash": .shell, "read": .read, "edit": .edit, "write": .edit, "grep": .search, "glob": .search,
    "web_search": .web, "task": .agent, "ask": .question,
  ]

  mutating func bootstrap(_ record: MirrorConversationRecord) -> [MirrorConversationEvent] {
    guard session.id == nil else { return [] }
    switch Value.string(record, "type") {
    case "title":
      // The optional fixed-width title slot precedes the session header.
      if let title = Value.string(record, "title"), !title.isEmpty { session.title = title }
      return []
    case "session":
      guard let id = Value.string(record, "id"), !id.isEmpty else { return [] }
      session.id = id
      session.cwd = Value.string(record, "cwd")
      session.title = session.title ?? Value.string(record, "title")
      return [Event(.sessionStarted, .session(session), at: Value.timestamp(record), source: .transcript)]
    default: return []
    }
  }

  mutating func events(for record: MirrorConversationRecord) -> [MirrorConversationEvent] {
    // Even a null activeLeafId marks an append to a different branch.
    guard record["activeLeafId"] == nil else { return [] }
    switch Value.string(record, "type") {
    case "title", "session": return bootstrap(record)
    case "title_change":
      guard let title = Value.string(record, "title"), title != session.title else { return [] }
      session.title = title
      return [Event(.sessionUpdated, .session(.init(title: title)), at: Value.timestamp(record), source: .transcript)]
    case "model_change":
      guard (Value.string(record, "role") ?? "default") == "default",
        let model = Value.string(record, "model"), model != session.model
      else { return [] }
      session.model = model
      return [Event(.sessionUpdated, .session(.init(model: model)), at: Value.timestamp(record), source: .transcript)]
    case "compaction":
      return [Event(.contextCompacted, .none, at: Value.timestamp(record), source: .transcript)]
    case "reset_boundary":
      turnID = nil
      let date = Value.timestamp(record)
      var events = [Event(.sessionChanged, .session(.init(reason: .clear)), at: date, source: .transcript)]
      if session.id != nil { events.append(Event(.sessionStarted, .session(session), at: date, source: .transcript)) }
      return events
    case "message": return messageEvents(record)
    default: return []
    }
  }

  private mutating func messageEvents(_ record: MirrorConversationRecord) -> [Event] {
    guard let message = Value.object(record, "message") else { return [] }
    let date = Value.timestamp(record) ?? Value.epochMilliseconds(message, "timestamp")
    switch Value.string(message, "role") {
    case "user": return userEvents(message, id: Value.string(record, "id"), at: date)
    case "assistant": return assistantEvents(message, at: date)
    case "toolResult": return Self.toolResult(message, at: date)
    default: return []
    }
  }

  /// Only public text blocks count. Other blocks can contain private text fields.
  private static func text(_ message: MirrorConversationRecord) -> String? {
    if let string = Value.string(message, "content") { return string.isEmpty ? nil : string }
    guard let blocks = Value.objects(message, "content") else { return nil }
    let parts = blocks.compactMap { block in
      Value.string(block, "type") == "text" ? Value.string(block, "text") : nil
    }
    return parts.isEmpty ? nil : parts.joined(separator: "\n")
  }

  private mutating func userEvents(_ message: MirrorConversationRecord, id: String?, at date: Date?) -> [Event] {
    guard Value.bool(message, "synthetic") != true, message["parentIrc"] == nil else { return [] }
    let text = Self.text(message) ?? ""
    let images = Value.imageCount(message["content"])
    guard !text.isEmpty || images > 0 else { return [] }
    let payload = Event.Message(text: .init(text), origin: .human, images: images > 0 ? images : nil)
    let event = Event(.userMessage, .message(payload), at: date, source: .transcript)
    if Value.bool(message, "steering") == true { return [event] }
    turnID = id
    return [Event(.turnStarted, .turn(.init(id: id, origin: .human)), at: date, source: .transcript), event]
  }

  private mutating func assistantEvents(_ message: MirrorConversationRecord, at date: Date?) -> [Event] {
    guard let blocks = Value.objects(message, "content") else { return [] }
    let reason = Value.string(message, "stopReason")
    let model = Value.string(message, "model")
    var events: [Event] = []
    for block in blocks {
      switch Value.string(block, "type") {
      case "text":
        guard let text = Value.string(block, "text"), !text.isEmpty else { continue }
        let payload = Event.Message(text: .init(text), phase: reason == "stop" ? .final : .commentary, model: model)
        events.append(Event(.assistantMessage, .message(payload), at: date, source: .transcript))
      case "toolCall":
        if let start = Self.toolStart(block) {
          events.append(Event(.toolStarted, .toolStart(start), at: date, source: .transcript))
        }
      default: break
      }
    }
    // A toolUse stop ends a model response, not the user's turn.
    let turn: Event.Turn
    switch reason {
    case "stop": turn = .init(id: turnID, status: .completed)
    case "aborted", "error", "length": turn = .init(id: turnID, status: .aborted, reason: reason)
    default: return events
    }
    turnID = nil
    events.append(Event(.turnCompleted, .turn(turn), at: date, source: .transcript))
    return events
  }

  private static func toolStart(_ block: MirrorConversationRecord) -> Event.ToolStart? {
    guard let id = Value.string(block, "id"), !id.isEmpty, let name = Value.string(block, "name"), !name.isEmpty
    else { return nil }
    let kind = toolKinds[name] ?? .other
    let arguments = Value.object(block, "arguments") ?? [:]
    let command = kind == .shell ? Value.string(arguments, "command").map { MirrorBoundedText($0).text } : nil
    var path = kind == .read || kind == .edit || kind == .search ? Value.string(arguments, "path") : nil
    // In sloppy edit mode the first line names the file. The rest is the patch, not a path.
    if name == "edit", path == nil, let input = Value.string(arguments, "input"), input.hasPrefix("@@:open ") {
      path = String(input.dropFirst("@@:open ".count).prefix { !$0.isNewline })
    }
    return .init(
      id: id, name: name, kind: kind, title: Value.title(command ?? path ?? name), command: command, path: path)
  }

  private static func toolResult(_ message: MirrorConversationRecord, at date: Date?) -> [Event] {
    guard let id = Value.string(message, "toolCallId"), !id.isEmpty, let failed = Value.bool(message, "isError") else {
      return []
    }
    let name = Value.string(message, "toolName")
    let details = Value.object(message, "details") ?? [:]
    let diff = name == "edit" ? Value.string(details, "diff") : nil
    let end = Event.ToolEnd(
      id: id, name: name, status: failed ? .error : .succeeded,
      exitCode: name == "bash" ? Value.int(details, "exitCode") : nil,
      output: text(message).map { MirrorBoundedText($0) },
      diff: diff.flatMap { $0.isEmpty ? nil : MirrorBoundedText($0, limit: MirrorBoundedText.diffLimit) },
      durationMs: name == "bash" ? Value.int(details, "wallTimeMs") : nil,
      isImage: Value.imageCount(message["content"]) > 0 ? true : nil)
    return [Event(.toolCompleted, .toolEnd(end), at: date, source: .transcript)]
  }
}
