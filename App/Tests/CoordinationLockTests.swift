import Clocks
import Foundation
import ProwlCLIShared
import SQLite3
import Testing

@testable import Prowl

/// Another process reads the coordination store while Prowl writes to it. A commit needs every
/// reader to release its lock first.
@MainActor
struct CoordinationLockTests {
  private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  private let pane = UUID()

  @Test func writeWaitsForAShortRead() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let reader = try Reader(root)
    reader.release(after: .milliseconds(30))
    try store.hold(message("a"))
    #expect(try store.heldMessages().map(\.id) == ["a"])
  }

  @Test func openWaitsLongerThanAWrite() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    try CoordinationStore(baseDirectory: root).hold(message("a"))
    let reader = try Reader(root)
    reader.release(after: .milliseconds(400))
    let store = try CoordinationStore(baseDirectory: root)
    #expect(try store.heldMessages().isEmpty)
  }

  @Test func deliveredMessageKeepsItsExitUntilTheReadEnds() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    do {
      let clock = TestClock()
      let queue = HeldMessageQueue(store: try CoordinationStore(baseDirectory: root), clock: clock)
      queue.attempt = { _ in .delivered }
      try queue.enqueue(message("a"))
      let reader = try Reader(root)
      await queue.flush(pane.uuidString)
      #expect(!queue.holds(target: pane.uuidString))
      #expect(queue.isRetrying)
      reader.release()
      await clock.advance(by: HeldMessageQueue.retryInterval)
      for _ in 0..<100 where queue.isRetrying { await Task.yield() }
      #expect(!queue.isRetrying)
    }
    #expect(try eventsAfterRestart() == [["message.held", "app", "a"], ["message.delivered", "app", "a"]])
  }

  /// One lock costs one wait, not one wait for each message.
  @Test func closedPaneWaitsOnceForAllItsMessages() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let ids = (0..<HeldMessageQueue.capacityPerTarget).map(String.init)
    do {
      let queue = HeldMessageQueue(store: try CoordinationStore(baseDirectory: root), clock: TestClock())
      for id in ids { try queue.enqueue(message(id)) }
      let reader = try Reader(root)
      #expect(ContinuousClock().measure { queue.targetClosed(pane.uuidString) } < .seconds(2))
      let start = ContinuousClock.now
      await queue.flushAll()
      #expect(ContinuousClock.now - start < .seconds(2))
      #expect(queue.isRetrying)
      reader.release()
      await queue.flushAll()
      #expect(!queue.isRetrying)
    }
    let exits = try eventsAfterRestart().filter { $0[0] != "message.held" }
    #expect(exits == ids.map { ["message.dropped", HeldMessageQueue.paneClosedCause, $0] })
  }

  @Test func inboxDeliveriesWaitOnceForTheReadToEnd() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    store.locateInbox(agentID: "worker", at: pane)
    let queue = HeldMessageQueue(store: store, clock: TestClock(), collect: {})
    let ids = (0..<HeldMessageQueue.capacityPerTarget).map(String.init)
    for id in ids {
      _ = try queue.enqueueInbox(
        InboxItem(id: id, kind: .message, sender: "s", wake: true), body: "x", target: pane.uuidString,
        recipient: "worker")
    }
    queue.attempt = { _ in .delivered }
    let reader = try Reader(root)
    let start = ContinuousClock.now
    await queue.flushAll()
    await queue.flushAll()
    #expect(ContinuousClock.now - start < .seconds(2))
    #expect(try store.unreadInbox(for: "worker").allSatisfy { $0.state == .queued })
    reader.release()
    await queue.flushAll()
    #expect(try store.unreadInbox(for: "worker").allSatisfy { $0.state == .delivered })
  }

  @Test func lockedWriteReportsTheSQLiteCode() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let reader = try Reader(root)
    defer { reader.release() }
    let error = #expect(throws: SQLiteFailure.self) { try store.hold(message("a")) }
    #expect(error?.isLock == true)
    #expect(ProwlLogger.errorIdentity(try #require(error)) == "error_domain=SQLite error_code=5")
  }

  private func message(_ id: String) -> CoordinationStore.HeldMessage {
    .init(id: id, sender: "s", target: pane.uuidString, text: "x")
  }

  /// The next owner drops every row that is still held, so a lost exit shows as `app.restart`.
  private func eventsAfterRestart() throws -> [[String]] {
    try CoordinationStore(baseDirectory: root).database
      .run("SELECT kind, actor, record_id FROM events ORDER BY sequence")
  }
}

/// A connection in a read transaction, as a second process has it. The folder lock of the store
/// keeps `CoordinationDatabase` out. It opens for writing, although it only reads: in one process,
/// a read-only connection makes the writer fail with an I/O error, not with the lock of a second process.
private nonisolated final class Reader: @unchecked Sendable {
  private let handle: OpaquePointer

  init(_ root: URL) throws {
    var connection: OpaquePointer?
    let path = root.appending(path: "state/coordination.sqlite").path
    guard sqlite3_open_v2(path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let connection,
      sqlite3_exec(connection, "BEGIN; SELECT count(*) FROM events", nil, nil, nil) == SQLITE_OK
    else { throw CocoaError(.fileReadUnknown) }
    handle = connection
  }

  deinit { sqlite3_close(handle) }

  func release() { sqlite3_exec(handle, "ROLLBACK", nil, nil, nil) }

  func release(after delay: DispatchTimeInterval) {
    DispatchQueue.global().asyncAfter(deadline: .now() + delay) { self.release() }
  }
}
