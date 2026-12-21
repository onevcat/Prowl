import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct CoordinationStoreTests {
  @Test func restartKeepsReceiptsAndInterruptsPendingWorkOnce() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let completed: AgentDispatchSnapshot
    let pending: String
    do {
      let owner = try CoordinationStore(baseDirectory: root)
      let store = AgentDispatchStore(coordination: owner)
      let id = try store.issue().record.id
      try store.bind(dispatchID: id, binding: binding)
      completed = try store.complete(
        surfaceID: binding.surfaceID, outcome: .succeeded, summary: "done"
      ).snapshot
      pending = try store.issue().record.id
      try store.bind(dispatchID: pending, binding: binding)
      #expect(throws: CoordinationStore.Failure.occupied) {
        try CoordinationStore(baseDirectory: root)
      }
      #expect(store.snapshot(dispatchID: pending)?.record.state == .pending)
    }
    let owner = try CoordinationStore(baseDirectory: root)
    let store = AgentDispatchStore(coordination: owner)
    #expect(store.snapshot(dispatchID: completed.record.id) == completed)
    #expect(store.snapshot(dispatchID: pending)?.record.state == .interrupted)
    let handler = AgentWaitCommandHandler(
      observeDispatch: { id in
        do { return .success(try store.observe(dispatchID: id)) } catch { return .failure(.notFound) }
      },
      revalidateDispatch: { store.revalidate($0) })
    func wait(_ id: String) async -> CommandResponse {
      await handler.handle(
        envelope: CommandEnvelope(
          output: .json,
          command: .agentsWait(AgentWaitInput(mode: .dispatch, dispatchID: id, timeoutSeconds: 1))))
    }
    let success = await wait(completed.record.id)
    #expect(success.ok)
    let failure = await wait(pending)
    #expect(failure.error?.code == CLIErrorCode.dispatchInterrupted)
    let details = try #require(failure.error?.details).decode(as: AgentWaitErrorDetails.self)
    guard case .dispatch(let dispatch) = details else {
      Issue.record("Missing interrupted dispatch")
      return
    }
    #expect(dispatch.record.id == pending)
    #expect(dispatch.record.state == .interrupted)
    #expect(store.pendingSnapshot(surfaceID: binding.surfaceID) == nil)
    #expect(
      try store.abandon(dispatchID: pending, reason: "stop").snapshot.record.state == .abandoned)
    #expect(
      FileManager.default.fileExists(atPath: root.appending(path: "state/coordination.sqlite").path)
    )
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "config").path))
  }

  private let binding = AgentDispatchBinding(
    surfaceID: UUID(),
    target: TabTarget(
      worktree: TabTargetWorktree(
        id: "wt", name: "main", path: "/repo", rootPath: "/repo", kind: "git"),
      tab: TabTargetTab(id: "tab", title: "Tab", selected: true),
      pane: TabTargetPane(id: "pane", title: "Pane", cwd: "/repo", focused: true)),
    evidenceEpoch: UUID())

  @Test func onlyBoundDispatchesSurviveAndFallbackCannotTouchTheOwner() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = AgentDispatchStore.live(baseDirectory: root)
    let owner = try #require(first.coordination)
    let reserved = try first.issue().record.id
    #expect(try owner.dispatch(id: reserved) == nil)
    first.cancelIssuance(dispatchID: reserved)
    let id = try first.issue().record.id
    try first.bind(dispatchID: id, binding: binding)
    let fallback = AgentDispatchStore.live(baseDirectory: root)
    #expect(fallback.coordination == nil)
    #expect(fallback.snapshot(dispatchID: id) == nil)
    let local = try fallback.issue().record.id
    try fallback.bind(dispatchID: local, binding: binding)
    _ = try fallback.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: "local")
    #expect(try owner.dispatch(id: local) == nil)
    #expect(try owner.dispatch(id: id)?.record.state == .pending)
    first.cancelIssuance(dispatchID: id)
    #expect(try owner.dispatch(id: id) == nil)
  }

  @Test func durableReceiptsOutliveTheOldLimitAndReplayCreatesNoEvent() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    var ids: [String] = []
    do {
      let store = AgentDispatchStore.live(baseDirectory: root)
      for index in 0...256 {
        let id = try store.issue().record.id
        ids.append(id)
        try CoordinationStore.$actor.withValue("pane:parent") { try store.bind(dispatchID: id, binding: binding) }
        let result = try store.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: String(index))
        #expect(!result.replayed)
      }
      let retry = try store.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: "256")
      #expect(retry.replayed)
      #expect(store.snapshot(dispatchID: ids[0])?.record.state == .completed)
    }
    let database = try CoordinationDatabase(directory: root.appending(path: "state"))
    let events = try database.run("SELECT actor, kind, record_id FROM events ORDER BY sequence")
    #expect(events.count == 514)
    #expect(events.first == ["pane:parent", "dispatch.bound", ids[0]])
    #expect(events.last == ["pane:" + binding.surfaceID.uuidString, "dispatch.completed", ids[256]])
  }

  @Test func migrationPreservesPendingRowsAndRecoveryRunsOnce() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appending(path: "state")
    do {
      let database = try CoordinationDatabase(directory: directory)
      try database.run(
        "CREATE TABLE events(sequence INTEGER PRIMARY KEY, time TEXT, actor TEXT, kind TEXT, record_id TEXT)")
      try database.run(
        """
        CREATE TABLE dispatches(id TEXT PRIMARY KEY, created TEXT, binding TEXT,
          state TEXT, changed TEXT, detail TEXT, body TEXT)
        """
      )
      let encoded = try #require(String(data: JSONEncoder().encode(binding), encoding: .utf8))
      try database.run("INSERT INTO dispatches VALUES ('old', '1', ?, 'pending', '1', '', '')", [encoded])
      try database.run("PRAGMA user_version = 1")
    }
    let message = CoordinationStore.HeldMessage(id: "h1", sender: "s", target: "t", text: "one\ntwo")
    do {
      let store = try CoordinationStore(baseDirectory: root)
      try store.hold(message)
      #expect(try store.dispatch(id: "old")?.record.state == .interrupted)
    }
    do {
      let store = try CoordinationStore(baseDirectory: root)
      #expect(try store.heldMessages() == [message])
      try store.removeHeldMessage(id: "h1")
      try store.removeHeldMessage(id: "h1")
      #expect(try store.heldMessages().isEmpty)
    }
    let database = try CoordinationDatabase(directory: directory)
    #expect(try database.run("PRAGMA user_version") == [["2"]])
    #expect(
      try database.run("SELECT kind FROM events ORDER BY sequence") == [
        ["dispatch.interrupted"], ["message.held"], ["message.removed"],
      ])
  }

  @Test func eventFailureRollsBackTheRowAndBody() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appending(path: "state")
    do {
      let database = try CoordinationDatabase(directory: directory)
      try database.migrate()
      try database.run(
        """
        CREATE TRIGGER fail_event BEFORE INSERT ON events WHEN NEW.kind != 'dispatch.bound'
        BEGIN SELECT RAISE(ABORT, 'event failed'); END
        """)
    }
    do {
      let store = AgentDispatchStore.live(baseDirectory: root)
      let owner = try #require(store.coordination)
      let id = try store.issue().record.id
      try store.bind(dispatchID: id, binding: binding)
      #expect(throws: AgentDispatchStoreError.storageFailed) {
        try store.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: "not saved")
      }
      #expect(store.snapshot(dispatchID: id)?.record.state == .pending)
      #expect(try owner.dispatch(id: id)?.record.state == .pending)
      #expect(throws: CoordinationStore.Failure.database) {
        try owner.hold(.init(id: "h", sender: "s", target: "t", text: "not saved"))
      }
      #expect(try owner.heldMessages().isEmpty)
    }
    let database = try CoordinationDatabase(directory: directory)
    #expect(try database.run("SELECT kind FROM events") == [["dispatch.bound"]])
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "coordination-bodies").path).isEmpty
    )
  }

  @Test func stateCannotRedirectToConfig() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appending(path: "config")
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: root.appending(path: "state"), withDestinationURL: config)
    #expect(throws: WorkflowHistoryError.self) { try CoordinationStore(baseDirectory: root) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: config.path).isEmpty)
  }

  private func temporaryRoot() -> URL {
    FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  }
}
