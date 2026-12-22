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
    guard item.state == .queued, !agentID.isEmpty, !item.id.isEmpty else { throw Failure.invalidRecord }
    guard let header = String(data: try JSONEncoder().encode(item), encoding: .utf8) else {
      throw Failure.invalidRecord
    }
    try writeBody(body) { name in
      try database.run(
        "INSERT INTO inbox_items(id, agent_id, header, body) VALUES (?, ?, ?, ?)",
        [item.id, agentID, header, name])
      try event("inbox.queued", id: item.id, actor: Self.actor)
    }
  }

  func unreadInbox(for agentID: String) throws -> [InboxItem] {
    try database.run(
      """
      SELECT header FROM inbox_items
      WHERE agent_id = ? AND json_extract(header, '$.state') != 'read' ORDER BY rowid
      """, [agentID]
    ).map { try JSONDecoder().decode(InboxItem.self, from: Data($0[0].utf8)) }
  }

  func readInbox(id: String, for agentID: String) throws -> InboxReadPayload? {
    guard let (item, name) = try inboxEntry(id: id, for: agentID) else { return nil }
    // A missing file must leave the item unread.
    let body = try readBody(name)
    let read = try advanceInbox(item, to: .read, actor: Self.actor)
    return InboxReadPayload(item: read, body: body)
  }

  func markInboxDelivered(id: String, for agentID: String) throws {
    guard let (item, _) = try inboxEntry(id: id, for: agentID) else { throw Failure.invalidRecord }
    _ = try advanceInbox(item, to: .delivered, actor: "app")
  }

  private func inboxEntry(id: String, for agentID: String) throws -> (InboxItem, String)? {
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
