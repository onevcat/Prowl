import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The rows of workflow runs in the coordination store, and the folders that they own (docs-ai 103.016).
@MainActor
struct WorkflowRunIndexTests {
  nonisolated private static let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

  private func temporaryRoot() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "workflow-run-index-\(UUID().uuidString)")
  }

  private func row(
    _ state: String = "running", attention: WorkflowRunRecord.Attention? = nil, age: TimeInterval = 0,
    storage: WorkflowHistoryStorage? = nil
  ) -> WorkflowHistoryIndex {
    let id = UUID()
    let date = Self.now.addingTimeInterval(-age)
    let directory = (storage ?? .init(baseURL: URL(filePath: "/history")))
      .directory(root: URL(filePath: "/project"), createdAt: date, runID: id)
    let active = ["running", "needs_attention"].contains(state)
    return WorkflowHistoryIndex(
      id: id, name: "Review", worktreeID: "wt", root: "/project",
      status: .init(state: state, step: attention?.step, dependent: nil, attention: attention),
      startedAt: date, updatedAt: date, finishedAt: active ? nil : date,
      directory: WorkflowHistoryStorage.relativePath(of: directory), sourcePaneID: UUID(),
      participants: ["reviewer": [UUID()]], sessions: ["reviewer": ["pi:1"]])
  }

  private func write(_ row: WorkflowHistoryIndex, storage: WorkflowHistoryStorage) throws -> URL {
    let directory = storage.baseURL.appending(path: row.directory)
    try storage.prepare(directory)
    let log = directory.appending(path: "log.md")
    try Data("log".utf8).write(to: log)
    try FileManager.default.setAttributes([.modificationDate: row.updatedAt], ofItemAtPath: log.path)
    return directory
  }

  @Test func rowsRoundTripAndOnlyNewStatesAreEvents() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let attention = WorkflowRunRecord.Attention(
      reason: "blocked", message: "m", actions: [.cancel], step: "ask", role: "reviewer", ordinal: 1, issues: nil)
    let first = row()
    let waiting = row("needs_attention", attention: attention)
    try store.saveWorkflowRun(first)
    try store.saveWorkflowRun(first)
    try store.saveWorkflowRun(waiting)
    #expect(try store.workflowRuns() == [first, waiting])
    #expect(try store.workflowRun(id: waiting.id)?.status.attention == attention)
    #expect(try store.workflowRun(id: UUID()) == nil)
    try CoordinationStore.$actor.withValue("cli:1") { try store.deleteWorkflowRuns([first.id, UUID()]) }
    #expect(try store.workflowRuns() == [waiting])
    #expect(
      try store.database.run("SELECT kind, actor, record_id FROM events ORDER BY sequence") == [
        ["run.running", "app", first.id.uuidString], ["run.needs_attention", "app", waiting.id.uuidString],
        ["run.deleted", "cli:1", first.id.uuidString],
      ])
  }

  @Test func aNewOwnerInterruptsActiveRunsOnce() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let running = row()
    let waiting = row(
      "needs_attention",
      attention: .init(
        reason: "blocked", message: "m", actions: [], step: "ask", role: nil, ordinal: nil, issues: nil))
    let ended = row("completed")
    do {
      let store = try CoordinationStore(baseDirectory: root)
      for run in [running, waiting, ended] { try store.saveWorkflowRun(run) }
      #expect(throws: CoordinationStore.Failure.occupied) { try CoordinationStore(baseDirectory: root) }
      #expect(try store.workflowRuns() == [running, waiting, ended])
    }
    do {
      let store = try CoordinationStore(baseDirectory: root)
      #expect(store.interruptedRuns == [running.id, waiting.id])
      for id in store.interruptedRuns {
        let row = try #require(try store.workflowRun(id: id))
        #expect(row.state == "interrupted" && row.finishedAt == row.updatedAt && row.finishedAt != nil)
        #expect(row.status.step == nil && row.status.attention == nil)
      }
      #expect(try store.workflowRun(id: ended.id) == ended)
    }
    #expect(try CoordinationStore(baseDirectory: root).interruptedRuns.isEmpty)
  }

  @Test func version3GainsRunsAndKeepsItsRows() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let agent = AgentRecord(
      id: "a1", created: Self.now, changed: Self.now, state: .live, profileID: "profile", runtime: "codex",
      worktree: .init(id: "wt", path: "/repo", root: "/repo", branch: "main"), lastPane: "pane")
    do {
      let store = try CoordinationStore(baseDirectory: root)
      try store.startAgent(agent)
      try store.database.run("DROP TABLE questions")
      try store.database.run("DROP TABLE inbox_items")
      try store.database.run("DROP TABLE workflow_runs")
      try store.database.run("DROP TABLE nudges")
      try store.dropMissionTables()
      try store.database.run("PRAGMA user_version = 3")
    }
    let store = try CoordinationStore(baseDirectory: root)
    #expect(try store.agents(state: .gone).map(\.id) == ["a1"])
    #expect(try store.workflowRuns().isEmpty)
    try store.saveWorkflowRun(row())
    #expect(try store.database.run("PRAGMA user_version") == [["10"]])
  }

  // MARK: - Folders and rows

  @Test func historyProtectsUncollectedGateRuns() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = WorkflowHistoryStorage(baseURL: root.appending(path: "history"))
    let store = try CoordinationStore(baseDirectory: root)
    let expired = row("completed", age: 4 * 86400, storage: storage)
    let folder = try write(expired, storage: storage)
    let gate = GateAttempt(
      task: "t", assignment: 1, submission: 1, mission: "m", member: "dev", giver: "lead", workflow: "pair")
    try store.enqueueGate(gate)
    try store.saveWorkflowRun(expired, gate: gate)
    try await withDependencies {
      $0[WorkflowHistoryStorageKey.self] = storage
      $0[WorkflowRunIndexClient.self] = .store(store)
      $0.date = .constant(Self.now)
    } operation: {
      let operations = WorkflowHistoryOperations.liveValue
      try await operations.maintain()
      #expect(try await operations.clear().removed.isEmpty)
      await #expect(throws: WorkflowHistoryError.self) { try await operations.delete(folder) }
      #expect(FileManager.default.fileExists(atPath: folder.path))
      #expect(try store.workflowRuns() == [expired])
    }
  }

  @Test func cleanupDeletesFoldersThenRows() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = WorkflowHistoryStorage(baseURL: root.appending(path: "history"))
    let store = try CoordinationStore(baseDirectory: root)
    let day: TimeInterval = 86400
    let expired = row("completed", age: 4 * day, storage: storage)
    let recent = row("completed", age: day / 2, storage: storage)
    let lost = row("completed", age: day / 2, storage: storage)
    let unsafe = row("completed", age: 4 * day, storage: storage)
    for run in [expired, recent, lost, unsafe] { try store.saveWorkflowRun(run) }
    let expiredFolder = try write(expired, storage: storage)
    _ = try write(recent, storage: storage)
    try FileManager.default.createSymbolicLink(
      at: try write(unsafe, storage: storage).appending(path: "link"), withDestinationURL: root)

    try await withDependencies {
      $0[WorkflowHistoryStorageKey.self] = storage
      $0[WorkflowRunIndexClient.self] = .store(store)
      $0.date = .constant(Self.now)
    } operation: {
      let operations = WorkflowHistoryOperations.liveValue
      try await operations.maintain()
      #expect(!FileManager.default.fileExists(atPath: expiredFolder.path))
      // `lost` is a row that a crash left after its folder was deleted.
      #expect(try store.workflowRuns().map(\.id) == [recent.id, unsafe.id])

      try await operations.delete(storage.baseURL.appending(path: recent.directory))
      #expect(try store.workflowRuns().map(\.id) == [unsafe.id])
      #expect(try await operations.clear().removed.isEmpty)
      #expect(try store.workflowRuns().map(\.id) == [unsafe.id])
    }
  }

  @Test(arguments: [true, false])
  func theArchiveOfAnInterruptedRunSaysWhereAndWhyItStopped(needsAttention: Bool) async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = WorkflowHistoryStorage(baseURL: root.appending(path: "history"))
    let attention = WorkflowRunRecord.Attention(
      reason: "blocked", message: "Reviewer waits for a permission.", actions: [.cancel], step: "ask",
      role: "reviewer", ordinal: 1, issues: nil)
    var waiting = row(
      needsAttention ? "needs_attention" : "running", attention: needsAttention ? attention : nil, storage: storage)
    waiting.activeStep = "ask"
    waiting.waitingFor = "delivery 'brief' from role 'reviewer'"
    let folder = try write(waiting, storage: storage)
    try CoordinationStore(baseDirectory: root).saveWorkflowRun(waiting)

    let interrupted = try #require(try CoordinationStore(baseDirectory: root).workflowRun(id: waiting.id))
    #expect(interrupted.status == .init(state: "interrupted", step: nil, dependent: nil, attention: nil))
    let zip = root.appending(path: "run.zip")
    try await withDependencies {
      $0[WorkflowHistoryStorageKey.self] = storage
    } operation: {
      try await WorkflowHistoryOperations.archive(interrupted, at: folder, to: zip)
    }
    let unzip = Process()
    let output = Pipe()
    unzip.executableURL = URL(filePath: "/usr/bin/unzip")
    unzip.arguments = ["-p", zip.path, "\(waiting.id.uuidString)/status.json"]
    unzip.standardOutput = output
    try unzip.run()
    let data = try #require(try output.fileHandleForReading.readToEnd())
    unzip.waitUntilExit()
    let status = try WorkflowRunRecord.makeDecoder().decode(WorkflowHistoryIndex.self, from: data)
    #expect(status.state == "interrupted" && status.finishedAt != nil)
    #expect(
      status.beforeInterruption
        == .init(
          state: waiting.state, step: "ask", waitingFor: waiting.waitingFor,
          attention: needsAttention ? attention : nil))
    #expect(status.activeStep == nil && status.waitingFor == nil)
  }

  @Test func anAppWithoutTheStoreDoesNotTouchTheHistory() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = WorkflowHistoryStorage(baseURL: root.appending(path: "history"))
    let folder = try write(row("completed", age: 10 * 86400, storage: storage), storage: storage)
    let owner = AgentDispatchStore.live(baseDirectory: root)
    let guest = AgentDispatchStore.live(baseDirectory: root)
    #expect(owner.coordination != nil && !owner.isStoreOccupied)
    #expect(guest.coordination == nil && guest.isStoreOccupied)
    let index = WorkflowRunIndexClient.live(guest)
    #expect(index.limit() == .anotherInstance)
    #expect(WorkflowRunIndexClient.live(AgentDispatchStore()).limit() == .storeUnavailable)
    #expect(WorkflowRunIndexClient.live(owner).limit() == nil)

    try await withDependencies {
      $0[WorkflowHistoryStorageKey.self] = storage
      $0[WorkflowRunIndexClient.self] = index
      $0.date = .constant(Self.now)
    } operation: {
      let operations = WorkflowHistoryOperations.liveValue
      try await operations.maintain()
      await #expect(throws: WorkflowHistoryUnavailable.self) { try await operations.preview() }
      await #expect(throws: WorkflowHistoryUnavailable.self) { try await operations.clear() }
      await #expect(throws: WorkflowHistoryUnavailable.self) { try await operations.delete(folder) }
    }
    #expect(FileManager.default.fileExists(atPath: folder.path))
  }
}
