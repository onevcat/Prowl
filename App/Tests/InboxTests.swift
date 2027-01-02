import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct InboxTests {
  private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

  @Test func versionFiveKeepsExistingMailAndAddsQuestions() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    do {
      let store = try CoordinationStore(baseDirectory: root)
      try store.enqueueInbox(item, for: "a", body: text)
      try store.database.run("DROP TABLE IF EXISTS questions")
      try store.database.run("DROP TABLE nudges")
      try store.dropMissionTables()
      try store.database.run("PRAGMA user_version = 5")
    }
    let store = try CoordinationStore(baseDirectory: root)
    #expect(try store.database.run("PRAGMA user_version") == [["12"]])
    #expect(try store.database.run("SELECT * FROM questions").isEmpty)
    #expect(try store.readInbox(id: item.id, for: "a")?.body == text)
  }

  @Test func versionFourKeepsHistoryAndAddsAnEmptyInbox() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    do {
      let store = try CoordinationStore(baseDirectory: root)
      try store.database.run("DROP TABLE questions")
      try store.database.run("DROP TABLE IF EXISTS inbox_items")
      try store.database.run("DROP TABLE nudges")
      try store.dropMissionTables()
      try store.database.run("PRAGMA user_version = 4")
      try store.database.run(
        "INSERT INTO events(time, actor, kind, record_id) VALUES ('1', 'app', 'dispatch.bound', 'old')")
    }
    let store = try CoordinationStore(baseDirectory: root)
    #expect(try store.database.run("PRAGMA user_version") == [["12"]])
    #expect(try store.hasIssued("old"))
    #expect(try store.database.run("SELECT * FROM inbox_items").isEmpty)
  }

  @Test func readWinsOverLateDeliveryAndReplayDoesNotWrite() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    try store.enqueueInbox(item, for: "a", body: text)
    try store.enqueueInbox(notice, for: "a", body: "Accepted")
    #expect(try store.unreadInbox(for: "a") == [item, notice])
    #expect(try store.unreadInbox(for: "b").isEmpty)
    #expect(try store.readInbox(id: item.id, for: "b") == nil)
    let first = try #require(try store.readInbox(id: item.id, for: "a"))
    #expect(first.body == text)
    #expect(first.item.state == .read)
    try store.markInboxDelivered(id: item.id, for: "a")
    #expect(try store.readInbox(id: item.id, for: "a") == first)
    #expect(try store.unreadInbox(for: "a") == [notice])
    #expect(try events(store) == ["inbox.queued", "inbox.queued", "inbox.read"])
  }

  @Test func reopeningKeepsTheOwnerButForgetsThePane() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let pane = UUID()
    do {
      let store = try CoordinationStore(baseDirectory: root)
      store.locateInbox(agentID: "a", at: pane)
      try store.enqueueInbox(item, for: "a", body: text)
      try store.markInboxDelivered(id: item.id, for: "a")
      try store.markInboxDelivered(id: item.id, for: "a")
      #expect(try store.unreadInbox(for: "a").first?.state == .delivered)
    }
    do {
      let store = try CoordinationStore(baseDirectory: root)
      #expect(store.inboxOwner(at: pane) == nil)
      store.locateInbox(agentID: "b", at: pane)
      let replacement = UUID()
      store.locateInbox(agentID: "a", at: replacement)
      #expect(store.inboxOwner(at: pane) == "b")
      #expect(store.inboxOwner(at: replacement) == "a")
      #expect(try store.readInbox(id: item.id, for: "a")?.body == text)
    }
    let store = try CoordinationStore(baseDirectory: root)
    #expect(try store.unreadInbox(for: "a").isEmpty)
    #expect(try store.readInbox(id: item.id, for: "a")?.body == text)
    #expect(try events(store) == ["inbox.queued", "inbox.delivered", "inbox.read"])
  }

  @Test func eventFailureRollsBackTheItemAndBody() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let directory = root.appending(path: "state/coordination-bodies")
    try store.database.run("CREATE TRIGGER reject BEFORE INSERT ON events BEGIN SELECT RAISE(ABORT, 'test'); END")
    #expect(throws: SQLiteFailure.self) {
      try store.enqueueInbox(item, for: "a", body: text)
    }
    #expect(try store.unreadInbox(for: "a").isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    try store.database.run("DROP TRIGGER reject")
    try store.enqueueInbox(item, for: "a", body: text)
    try store.database.run("CREATE TRIGGER reject BEFORE INSERT ON events BEGIN SELECT RAISE(ABORT, 'test'); END")
    #expect(throws: SQLiteFailure.self) { try store.markInboxDelivered(id: item.id, for: "a") }
    #expect(throws: SQLiteFailure.self) { _ = try store.readInbox(id: item.id, for: "a") }
    #expect(try store.unreadInbox(for: "a") == [item])
    #expect(try events(store) == ["inbox.queued"])
  }

  @Test func missingBodyDoesNotConsumeTheItem() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    try store.enqueueInbox(item, for: "a", body: text)
    let directory = root.appending(path: "state/coordination-bodies")
    let body = try #require(
      try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
    try FileManager.default.removeItem(at: body)
    #expect(throws: (any Error).self) { _ = try store.readInbox(id: item.id, for: "a") }
    #expect(try store.unreadInbox(for: "a") == [item])
    #expect(try events(store) == ["inbox.queued"])
  }

  @Test func routerScopesListAndReadToTheResolvedCaller() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let pane = UUID()
    store.locateInbox(agentID: "a", at: pane)
    try store.enqueueInbox(item, for: "a", body: text)
    let caller = CallerPane(worktreeID: "/repo", surfaceID: pane)
    let resolve: AgentSignalCommandHandler.ResolveCaller = { context in
      context.callerProcessID == 7 ? caller : nil
    }
    let router = CLICommandRouter(
      resolveDispatchCaller: resolve, inboxHandler: InboxCommandHandler(store: store, resolveCaller: resolve))
    func request(_ input: InboxInput, pid: pid_t? = 7) async -> CommandResponse {
      await router.route(
        CommandEnvelope(output: .json, command: .inbox(input)), context: CLICommandContext(callerProcessID: pid))
    }
    let list = await request(.list)
    #expect(list.command == "inbox")
    var listed = item
    listed.senderAgent = .init(agentID: "other")
    #expect(try list.data?.decode(as: InboxListPayload.self).items == [listed])
    let outside = await request(.read(item.id), pid: nil)
    let unknown = await request(.list, pid: 8)
    #expect(outside.error?.code == CLIErrorCode.inboxContextRequired)
    #expect(unknown.error?.code == CLIErrorCode.inboxContextRequired)
    store.locateInbox(agentID: "b", at: pane)
    let wrong = await request(.read(item.id))
    let fake = await request(.read("fake"))
    #expect(wrong.error?.code == CLIErrorCode.inboxNotFound)
    #expect(fake.error?.code == wrong.error?.code)
    #expect(try store.unreadInbox(for: "a") == [item])
    store.locateInbox(agentID: "a", at: pane)
    let result = await request(.read(item.id))
    #expect(result.command == "inbox.read")
    #expect(try result.data?.decode(as: InboxReadPayload.self).body == text)
    #expect(
      try store.database.run("SELECT actor FROM events WHERE kind = 'inbox.read'") == [["pane:" + pane.uuidString]])
    store.locateInbox(agentID: "a", at: UUID())
    #expect(store.inboxOwner(at: pane) == nil)
  }

  private let text = "first\nsecond\tline"
  private let item = InboxItem(id: "i1", kind: .message, sender: "Reviewer", senderAgentID: "other", wake: true)
  private let notice = InboxItem(
    id: "i2", kind: .accepted, sender: "Prowl", wake: false, task: .init(id: "j1", assignment: 2, submission: 1))

  private func events(_ store: CoordinationStore) throws -> [String] {
    try store.database.run("SELECT kind FROM events ORDER BY sequence").map { $0[0] }
  }
}
