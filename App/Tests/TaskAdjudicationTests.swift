import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct TaskAdjudicationTests {
  @Test func giverCanReadTheSubmissionButCannotAnswerForTheWorker() async throws {
    let store = AgentDispatchStore()
    let id = try bind(store)
    _ = try store.answerTask(
      id: id, caller: worker.surfaceID, assignment: 1, outcome: .succeeded, summary: "ready")
    let handler = TaskCommandHandler(store: store, resolveCaller: { _ in .init(worktreeID: "wt", surfaceID: giver) })
    let response = await handler.handle(
      envelope: .init(output: .json, command: .task(.init(action: .read, id: id))),
      context: .init(callerProcessID: 1))
    #expect(response.ok)
    #expect(throws: AgentDispatchStoreError.sourceMismatch) {
      try store.answerTask(id: id, caller: giver, assignment: 1, outcome: .succeeded, summary: "ready")
    }
  }

  @Test func readHintNamesBothAuthorizedPanes() async throws {
    let store = AgentDispatchStore()
    let id = try bind(store)
    let outsider = UUID()
    let handler = TaskCommandHandler(store: store, resolveCaller: { _ in .init(worktreeID: "wt", surfaceID: outsider) })
    let request = CommandEnvelope(output: .json, command: .task(.init(action: .read, id: id)))
    let denied = await handler.handle(envelope: request, context: .init(callerProcessID: 1))
    let external = await handler.handle(envelope: request)
    #expect(denied.error?.code == CLIErrorCode.dispatchSourceMismatch)
    #expect(external.error?.code == CLIErrorCode.dispatchContextRequired)
    #expect(
      denied.error?.message == "Run this command in the pane that holds this task or the pane that dispatched it.")
    #expect(external.error?.message == denied.error?.message)
  }

  @Test func invalidDecisionNamesTheActualConflict() async throws {
    let store = AgentDispatchStore()
    let id = try bind(store)
    let handler = TaskCommandHandler(store: store, resolveCaller: { _ in .init(worktreeID: "wt", surfaceID: giver) })
    func decide(_ action: TaskInput.Action, on key: String) async -> CommandResponse {
      let input = TaskInput(action: action, id: key, assignment: 1, submission: 1)
      return await handler.handle(
        envelope: .init(output: .json, command: .task(input)), context: .init(callerProcessID: 1))
    }

    try answer(store, id, 1)
    #expect(await decide(.accept, on: id).ok)
    let accepted = await decide(.cancel, on: id)
    #expect(accepted.error?.code == CLIErrorCode.taskInvalidDecision)
    #expect(accepted.error?.message == "This task has already been accepted.")

    let failedID = try bind(store)
    try answer(store, failedID, 1, failed: true)
    let failed = await decide(.accept, on: failedID)
    #expect(failed.error?.code == CLIErrorCode.taskInvalidDecision)
    #expect(failed.error?.message == "A failed answer cannot be accepted.")
    #expect(await decide(.cancel, on: failedID).ok)
    let cancelled = await decide(.accept, on: failedID)
    #expect(cancelled.error?.code == CLIErrorCode.taskInvalidDecision)
    #expect(cancelled.error?.message == "This task has already been cancelled.")
  }

  private let giver = UUID()
  private let worker = AgentDispatchBinding(
    surfaceID: UUID(),
    target: TabTarget(
      worktree: TabTargetWorktree(id: "wt", name: "main", path: "/repo", rootPath: "/repo", kind: "git"),
      tab: TabTargetTab(id: "tab", title: "Worker", selected: true),
      pane: TabTargetPane(id: "pane", title: "Worker", cwd: "/repo", focused: true)),
    evidenceEpoch: UUID())

  private func bind(_ store: AgentDispatchStore) throws -> String {
    let id = try store.issue(taskBody: "Review").record.id
    try CoordinationStore.$actor.withValue("pane:" + giver.uuidString) {
      try store.bind(dispatchID: id, binding: worker)
    }
    return id
  }

  @discardableResult
  private func answer(_ store: AgentDispatchStore, _ id: String, _ version: Int, failed: Bool = false) throws
    -> AgentDispatchMutationResult
  {
    try store.answerTask(
      id: id, caller: worker.surfaceID, assignment: version,
      outcome: failed ? .failed : .succeeded, summary: "answer \(version)",
      facts: .init(head: "abc", changedFiles: version))
  }

  @Test(arguments: [TaskInput.Action.accept, .return, .cancel])
  func missingPromptRefusesDecisionBeforeCommit(_ action: TaskInput.Action) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appending(path: "state")
    let firstID: String
    do {
      let store = AgentDispatchStore(coordination: try CoordinationStore(baseDirectory: root))
      firstID = try bind(store)
      let first = try answer(store, firstID, 1).snapshot
      let second = try answer(store, bind(store), 1).snapshot
      let name = try #require(first.binding?.task?.body)
      try FileManager.default.moveItem(
        at: directory.appending(path: "coordination-bodies").appending(path: name),
        to: root.appending(path: "missing"))
      let queue = HeldMessageQueue(store: nil)
      let handler = TaskCommandHandler(
        store: store, resolveCaller: { _ in .init(worktreeID: "wt", surfaceID: giver) },
        queue: queue, available: { _ in true })
      let request = TaskInput(
        action: action, id: firstID, assignment: 1, submission: 1, reason: action == .return ? "revise" : nil)
      let response = await handler.handle(
        envelope: .init(output: .json, command: .task(request)), context: .init(callerProcessID: 1))
      #expect(response.error?.code == CLIErrorCode.dispatchFailed)
      #expect(store.snapshot(dispatchID: firstID) == first)
      #expect(try store.coordination?.dispatch(id: firstID) == first)
      #expect(store.snapshot(dispatchID: second.record.id) == second)
      #expect(queue.messages(for: worker.surfaceID.uuidString).isEmpty)
    }
    let database = try CoordinationDatabase(directory: directory)
    let events = try database.run("SELECT kind FROM events WHERE record_id = ? ORDER BY sequence", [firstID])
    #expect(events == [["dispatch.bound"], ["dispatch.completed"]])
  }

  @Test func returnReopensAnEvictedReceiptWithoutLosingHistory() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AgentDispatchStore(coordination: try CoordinationStore(baseDirectory: root))
    store.giverAgentID = { _ in "lead" }
    let firstID = try bind(store)
    let otherID = try bind(store)
    let first = try answer(store, firstID, 1).snapshot
    let other = try answer(store, otherID, 1).snapshot
    let request = TaskInput(action: .return, id: firstID, assignment: 1, submission: 1, reason: "more")
    #expect(throws: TaskReviewFailure.holderGone) { try store.reviewTask(request, caller: giver) }
    #expect(throws: TaskReviewFailure.full) {
      try store.reviewTask(request, caller: giver) { _ in throw TaskReviewFailure.full }
    }
    #expect(store.snapshot(dispatchID: firstID) == first)
    let result = try store.reviewTask(request, caller: giver) { binding in
      #expect(binding.surfaceID == worker.surfaceID)
    }
    #expect(!result.replayed)
    #expect(try store.reviewTask(request, caller: giver).replayed)
    let name = try #require(first.binding?.task?.body)
    let file = root.appending(path: "state/coordination-bodies").appending(path: name)
    let hidden = root.appending(path: "hidden")
    try FileManager.default.moveItem(at: file, to: hidden)
    #expect(try store.taskBody(id: firstID, caller: worker.surfaceID) == "Review")
    try FileManager.default.moveItem(at: hidden, to: file)
    #expect(store.pendingDispatches(surfaceID: worker.surfaceID) == [result.snapshot])
    #expect(try store.returnReason(result.snapshot) == "more")
    #expect(throws: AgentDispatchStoreError.sourceMismatch) { try answer(store, firstID, 1) }
    let second = try answer(store, firstID, 2).snapshot
    #expect(throws: TaskReviewFailure.stale) { try store.reviewTask(request, caller: giver) }
    let row = try #require(try store.coordination?.dispatch(id: firstID))
    #expect(row == second)
    let task = try #require(row.binding?.task)
    #expect(task.giverAgentID == "lead")
    let history = try #require(task.submissions)
    #expect(history.map(\.facts.changedFiles) == [1, 2])
    #expect(try history.map { try store.coordination?.readBody($0.body) } == ["answer 1", "answer 2"])
    #expect(try store.coordination?.readBody(try #require(history.first?.returnBody)) == "more")
    #expect(store.snapshot(dispatchID: otherID) == other)
  }

  @Test func failedSubmissionAndThirdReturnAreRefused() throws {
    let store = AgentDispatchStore()
    let id = try bind(store)
    for number in 1...3 {
      try answer(store, id, number, failed: true)
      let accept = TaskInput(action: .accept, id: id, assignment: number, submission: number)
      #expect(throws: TaskReviewFailure.failedAnswer) { try store.reviewTask(accept, caller: giver) }
      let request = TaskInput(action: .return, id: id, assignment: number, submission: number, reason: "redo")
      if number < 3 {
        _ = try store.reviewTask(request, caller: giver) { _ in }
      } else {
        #expect(throws: TaskReviewFailure.limit) { try store.reviewTask(request, caller: giver) { _ in } }
      }
    }
    let stale = TaskInput(action: .cancel, id: id, assignment: 3)
    #expect(throws: TaskReviewFailure.stale) { try store.reviewTask(stale, caller: giver) }
    let cancel = TaskInput(action: .cancel, id: id, assignment: 3, submission: 3)
    #expect(throws: AgentDispatchStoreError.sourceMismatch) { try store.reviewTask(cancel, caller: worker.surfaceID) }
    let receipt = try store.reviewTask(cancel, caller: giver).snapshot
    #expect(receipt.binding?.task?.decision == .cancelled)
    #expect(receipt.record.state == .completed)
    #expect(try store.reviewTask(cancel, caller: giver).replayed)
  }

  @Test func concurrentDecisionsHaveOneWinner() async throws {
    let store = AgentDispatchStore()
    let id = try bind(store)
    try answer(store, id, 1)
    let handler = TaskCommandHandler(store: store, resolveCaller: { _ in .init(worktreeID: "wt", surfaceID: giver) })
    @MainActor func review(_ action: TaskInput.Action) async -> Bool {
      let command = TaskInput(action: action, id: id, assignment: 1, submission: 1)
      return await handler.handle(
        envelope: .init(output: .json, command: .task(command)),
        context: .init(callerProcessID: 1)
      ).ok
    }
    async let accepted = review(.accept)
    async let cancelled = review(.cancel)
    let results = await (accepted, cancelled)
    #expect(results.0 != results.1)
  }

  @Test func cancelledDuringMeasurementCannotReopenOrDeliver() async throws {
    let store = AgentDispatchStore()
    let id = try bind(store)
    let queue = HeldMessageQueue(store: nil)
    let pane = worker.surfaceID.uuidString
    let handler = TaskCommandHandler(
      store: store,
      resolveCaller: { _ in .init(worktreeID: "wt", surfaceID: worker.surfaceID) }, queue: queue,
      facts: { _ in
        _ = try? store.reviewTask(.init(action: .cancel, id: id, assignment: 1), caller: giver)
        return TaskFacts()
      })
    try queue.enqueue(.init(id: id, sender: "lead", target: pane, text: "pointer", isTask: true))
    let response = await handler.handle(
      envelope: .init(
        output: .json,
        command: .task(
          .init(action: .done, id: id, assignment: 1, summary: "late"))), context: .init(callerProcessID: 1))
    #expect(response.error?.code == CLIErrorCode.dispatchAlreadyTerminal)
    #expect(store.snapshot(dispatchID: id)?.record.state == .abandoned)
    #expect(queue.messages(for: pane).isEmpty)
  }

  @Test func failedReturnRollsBackBindingAndReason() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appending(path: "state")
    do {
      let database = try CoordinationDatabase(directory: folder)
      try database.migrate()
      try database.run(
        """
        CREATE TRIGGER refuse BEFORE INSERT ON events WHEN NEW.kind = 'dispatch.returned'
        BEGIN SELECT RAISE(ABORT, 'failed'); END
        """)
    }
    let store = AgentDispatchStore(coordination: try CoordinationStore(baseDirectory: root))
    let id = try bind(store)
    let original = try answer(store, id, 1).snapshot
    let request = TaskInput(action: .return, id: id, assignment: 1, submission: 1, reason: "more")
    #expect(throws: AgentDispatchStoreError.storageFailed) { try store.reviewTask(request, caller: giver) { _ in } }
    #expect(store.snapshot(dispatchID: id) == original)
    #expect(try store.coordination?.dispatch(id: id) == original)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "coordination-bodies").path).count == 2
    )
  }

  @Test func slowGitLeavesBothFactsUnknown() async {
    var reader = TaskFactReader()
    let (responses, completion) = AsyncStream<TaskFacts>.makeStream()
    defer { completion.finish() }
    reader.timeout = .zero
    reader.measure = { _ in
      for await result in responses { return result }
      return TaskFacts(head: "too late", changedFiles: 0)
    }
    let facts = await reader.read(FileManager.default.temporaryDirectory)
    #expect(facts == TaskFacts())
  }
}

struct TaskFactTests {
  @Test func changedFilesCountsARenameOnceEvenWhenStatusRenamesIsDisabled() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try runFixtureGit(["init", "-q", "-b", "main", root.path(percentEncoded: false)])
    try "text".write(to: root.appending(path: "before"), atomically: true, encoding: .utf8)
    try runFixtureGit(["add", "before"], in: root)
    try runFixtureGit(
      ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "seed"], in: root)
    try runFixtureGit(["config", "status.renames", "false"], in: root)
    try runFixtureGit(["mv", "before", "after"], in: root)
    let client = GitClient(shell: .live, resolveGit: { _ in GitExecutable.xcodeGit ?? .testExecutable })
    #expect(try await client.changedFileCount(at: root) == 1)
  }
}
