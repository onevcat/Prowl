import Foundation
import ProwlCLIShared

extension CoordinationMachine {
  /// Reading a queued item is legal. A late Enter confirmation must never undo a read.
  static func advance(_ item: InboxItem, to state: InboxItem.State) -> InboxItem? {
    switch (item.state, state) {
    case (.queued, .delivered), (.queued, .read), (.delivered, .read):
      var next = item
      next.state = state
      return next
    default:
      return nil
    }
  }
}

extension CoordinationStore {
  func enqueueInbox(_ item: InboxItem, for agentID: String, body: String) throws {
    try writeBody(body) { name in try insertInbox(item, for: agentID, name: name, actor: Self.actor) }
  }

  func insertInbox(_ item: InboxItem, for agentID: String, name: String, actor: String) throws {
    guard item.state == .queued, !agentID.isEmpty, !item.id.isEmpty else { throw Failure.invalidRecord }
    guard let header = String(data: try JSONEncoder().encode(item), encoding: .utf8) else {
      throw Failure.invalidRecord
    }
    try database.run(
      "INSERT INTO inbox_items(id, agent_id, header, body) VALUES (?, ?, ?, ?)",
      [item.id, agentID, header, name])
    try event("inbox.queued", id: item.id, actor: actor)
  }

  /// Obsolete submissions stay readable, but must never wake the giver for a decision.
  func unreadInbox(for agentID: String, forDelivery: Bool = false) throws -> [InboxItem] {
    let current =
      forDelivery
      ? """
      AND (json_extract(header, '$.kind') != 'submission' OR EXISTS (
        SELECT 1 FROM dispatches WHERE id = json_extract(header, '$.task.id') AND state = 'completed'
          AND json_extract(binding, '$.task.assignment') = json_extract(header, '$.task.assignment')
          AND json_extract(binding, '$.task.decision') IS NULL))
      """ : ""
    return try database.run(
      """
      SELECT header FROM inbox_items
      WHERE agent_id = ? AND json_extract(header, '$.state') != 'read'
        AND (json_extract(header, '$.kind') != 'question' OR EXISTS (
          SELECT 1 FROM questions WHERE id = inbox_items.id AND state = 'open'))
        \(current) ORDER BY rowid
      """, [agentID]
    ).map { try JSONDecoder().decode(InboxItem.self, from: Data($0[0].utf8)) }
  }

  func readInbox(id: String, for agentID: String) throws -> InboxReadPayload? {
    guard let (item, name) = try inboxEntry(id: id, for: agentID) else { return nil }
    // A missing file must leave the item unread.
    let body = item.kind == .withdrawal ? "" : try readBody(name)
    var current = item
    if item.kind == .question {
      current.question = try QuestionReceipt(id: id, state: question(id: id).state)
    }
    let read = try advanceInbox(current, to: .read, actor: Self.actor)
    return InboxReadPayload(item: read, body: body)
  }

  func markInboxDelivered(id: String, for agentID: String) throws {
    guard let (item, _) = try inboxEntry(id: id, for: agentID) else { throw Failure.invalidRecord }
    _ = try advanceInbox(item, to: .delivered, actor: "app")
  }

  func inboxEntry(id: String, for agentID: String) throws -> (InboxItem, String)? {
    guard
      let row = try database.run(
        "SELECT header, body FROM inbox_items WHERE id = ? AND agent_id = ?", [id, agentID]
      ).first
    else { return nil }
    let item = try JSONDecoder().decode(InboxItem.self, from: Data(row[0].utf8))
    guard item.id == id else { throw Failure.invalidRecord }
    return (item, row[1])
  }

  private func advanceInbox(_ item: InboxItem, to state: InboxItem.State, actor: String) throws -> InboxItem {
    guard let next = CoordinationMachine.advance(item, to: state) else { return item }
    try database.transaction {
      try database.run(
        "UPDATE inbox_items SET header = json_set(header, '$.state', ?) WHERE id = ?", [state.rawValue, item.id])
      try requireChange()
      try event("inbox.\(state.rawValue)", id: item.id, actor: actor)
    }
    return next
  }
}
