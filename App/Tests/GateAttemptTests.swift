import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct GateAttemptTests {
  let team: MissionTeamFixture
  let mission: String
  let lead: UUID
  let dev: UUID
  let first: String

  init() async throws {
    let fixture = try MissionTeamFixture()
    team = fixture
    let id = try await fixture.start(from: fixture.person).mission.id
    mission = id
    let pane = try fixture.pane(of: "lead", in: id)
    lead = pane
    first = try await fixture.assignTask("dev", "First", from: pane)
    dev = try fixture.pane(of: "dev-1", in: id)
    try fixture.store.database.run(
      """
      UPDATE missions SET body = json_set(body, '$.submitGates', json_object('dev', 'stub-review'))
      WHERE id = ?
      """, [id])
  }

  private func answer(_ id: String, success: Bool = true) async -> CommandError? {
    await team.run(TaskInput(action: success ? .done : .fail, id: id, assignment: 1, summary: "Report"), from: dev)
      .error
  }

  @Test func queueIsAtomicAndOrdered() async throws {
    let store = team.store
    let second = try await team.assignTask("dev-1", "Second", from: lead)
    try store.database.run(
      "CREATE TRIGGER refuse BEFORE INSERT ON gate_attempts BEGIN SELECT RAISE(ABORT, 'full'); END")
    #expect(await answer(second) != nil)
    #expect(try store.dispatch(id: second)?.record.state == .pending)
    try store.database.run("DROP TRIGGER refuse")
    #expect(await answer(second) == nil)
    #expect(await answer(first) == nil)
    #expect(await answer(second) == nil)
    let giver = try #require(store.inboxOwner(at: lead))
    #expect(try store.unreadInbox(for: giver).allSatisfy { $0.kind != .submission })
    #expect(try store.obligations(of: giver, hasBackgroundWork: false).allSatisfy { $0.record != first })
    #expect(try store.readyGates().map(\.task) == [second])
    let accept = TaskInput(action: .accept, id: second, assignment: 1, submission: 1)
    #expect(await team.run(accept, from: lead).error?.code == CLIErrorCode.taskInvalidDecision)
    let gate = try #require(try store.latestGate(second))
    try store.finishGate(gate, outcome: .refused)
    try store.finishGate(gate, outcome: .refused)
    #expect(try store.unreadInbox(for: giver).filter { $0.kind == .submission }.count == 1)
    #expect(try store.readyGates().map(\.task) == [first])
  }

  @Test func failedAnswerSkipsGate() async throws {
    #expect(await answer(first, success: false) == nil)
    #expect(try team.store.latestGate(first) == nil)
    let noGate = await team.run(control(first, .retry), from: lead).error
    #expect(noGate?.message.contains("has no gate attempt") == true)
    let giver = try #require(team.store.inboxOwner(at: lead))
    #expect(try team.store.unreadInbox(for: giver).contains { $0.kind == .submission })
  }
}

extension GateAttemptTests {
  private func control(_ id: String, _ action: TaskInput.GateAction, attempt: Int = 1) -> TaskInput {
    TaskInput(action: .gate, id: id, assignment: 1, submission: 1, gate: action, attempt: attempt)
  }

  @Test func aDisabledMissionCannotChangeAnAttempt() async throws {
    #expect(await answer(first) == nil)
    let handler = TaskCommandHandler(store: team.dispatches, resolveCaller: { _ in nil }, missionsEnabled: false)
    let response = await handler.handle(envelope: .init(output: .json, command: .task(control(first, .cancel))))
    #expect(response.error?.code == CLIErrorCode.missionsDisabled)
    #expect(try team.store.latestGate(first)?.isOpen == true)
  }

  @Test func onlyGiverOrPersonCanChangeTheCurrentAttempt() async throws {
    #expect(await answer(first) == nil)
    let store = team.store
    let member = try #require(store.inboxOwner(at: dev))
    let giver = try #require(store.inboxOwner(at: lead))
    let ownAnswer = TaskInput(action: .accept, id: first, assignment: 1, submission: 1, attempt: 1)
    let refusal = try #require(await team.run(ownAnswer, from: dev).error)
    #expect(refusal.code == CLIErrorCode.dispatchSourceMismatch)
    #expect(!refusal.message.contains("cancel"))
    let cancel = control(first, .cancel)
    #expect(await team.run(cancel, from: dev).error != nil)
    #expect(try store.latestGate(first)?.state == .queued)
    let cancelled = try await team.run(cancel, from: team.person).get(TaskReadPayload.self)
    #expect(cancelled.awaitingDecision == true && cancelled.gate?.state == .cancelled)
    let old = try #require(try store.unreadInbox(for: giver).first { $0.kind == .submission })
    let retry = try await team.run(control(first, .retry), from: lead).get(TaskReadPayload.self)
    #expect(retry.gate?.attempt == 2 && retry.awaitingDecision == false)
    #expect(try store.readyGates().first?.member == member)
    let before = try store.lastEvent()
    for input in [
      cancel, control(first, .retry),
      TaskInput(action: .gate, id: first, assignment: 2, submission: 1, gate: .cancel, attempt: 2),
      TaskInput(action: .gate, id: first, assignment: 1, submission: 2, gate: .cancel, attempt: 2),
    ] {
      #expect(await team.run(input, from: lead).error != nil)
    }
    #expect(try store.lastEvent() == before)
    #expect(try store.unreadInbox(for: giver, forDelivery: true).allSatisfy { $0.id != old.id })
    let body = try #require(try store.readInbox(id: old.id, for: giver)?.body)
    #expect(body.contains("attempt 2: queued") && !body.contains("task accept"))
    #expect(await team.run(control(first, .cancel, attempt: 2), from: lead).error == nil)
    #expect(try store.database.run("SELECT count(*) FROM gate_attempts") == [["2"]])
    for action in [TaskInput.Action.accept, .return, .move, .cancel] {
      for attempt in [nil, 1] {
        let stale = TaskInput(
          action: action, id: first, assignment: 1, submission: 1, reason: action == .return ? "Fix" : nil,
          destination: action == .move ? "dev" : nil, attempt: attempt)
        let error = await team.run(stale, from: lead).error
        #expect(error?.code == CLIErrorCode.taskStaleSubmission)
        #expect(error?.message.contains("attempt: 2") == true)
      }
    }
    let accept = TaskInput(action: .accept, id: first, assignment: 1, submission: 1, attempt: 2)
    #expect(await team.run(accept, from: lead).error == nil)
    #expect(await team.run(control(first, .retry, attempt: 2), from: lead).error != nil)
  }

  @Test func aMissingHolderOffersCommandsForTheCurrentAttempt() async throws {
    #expect(await answer(first) == nil)
    #expect(await team.run(control(first, .cancel), from: lead).error == nil)
    team.close(dev)
    let back = TaskInput(action: .return, id: first, assignment: 1, submission: 1, reason: "Fix", attempt: 1)
    let error = try #require(await team.run(back, from: lead).error)
    #expect(error.code == CLIErrorCode.taskHolderGone)
    let version = "\(first) --assignment 1 --submission 1 --attempt 1"
    #expect(error.message.contains("prowl task move \(version) --to <member>"))
    #expect(error.message.hasSuffix("prowl task cancel \(version)"))
    let cancel = TaskInput(action: .cancel, id: first, assignment: 1, submission: 1, attempt: 1)
    #expect(await team.run(cancel, from: lead).error == nil)
  }

  @Test func theAttemptBelongsOnlyToTheSubmittedVersion() async throws {
    #expect(await answer(first) == nil)
    #expect(await team.run(control(first, .cancel), from: lead).error == nil)
    let retry = TaskInput(action: .return, id: first, assignment: 1, submission: 1, reason: "Fix", attempt: 1)
    #expect(await team.run(retry, from: lead).error == nil)
    let repeated = try await team.run(retry, from: lead).get(TaskReadPayload.self)
    #expect(repeated.replayed == true)
    #expect(await team.run(TaskInput(action: .cancel, id: first, assignment: 2), from: lead).error == nil)
  }

  @Test func onlyTheNewestNoticeCanWakeTheGiver() async throws {
    #expect(await answer(first) == nil)
    let store = team.store
    let giver = try #require(store.inboxOwner(at: lead))
    let gate = try #require(try store.latestGate(first))
    try store.finishGate(gate, outcome: .refused)
    let old = try #require(try store.unreadInbox(for: giver).first { $0.kind == .submission })
    #expect(await team.run(control(first, .retry), from: lead).error == nil)
    let retry = try #require(try store.latestGate(first))
    try store.finishGate(retry, outcome: .completed)
    let active = try store.unreadInbox(for: giver, forDelivery: true).filter { $0.kind == .submission }
    #expect(active.count == 1 && active.first?.id != old.id)
    #expect(try store.readInbox(id: old.id, for: giver)?.body.contains("attempt 2: completed") == true)
  }

  @Test func pauseAndCloseOwnTheQueue() async throws {
    let store = team.store
    try store.setPaused(true, missionID: mission)
    #expect(await answer(first) == nil)
    try store.setPaused(true, missionID: nil)
    try store.setPaused(false, missionID: mission)
    #expect(try store.readyGates().isEmpty)
    try store.setPaused(false, missionID: nil)
    let attempt = try #require(try store.readyGates().first)
    #expect(try store.openWorkBeforeClose(of: mission).contains(attempt.item))
    #expect(try store.openWorkItems(of: mission).contains(attempt.item))
    try team.dispatches.closeMissions([mission], by: .person, actor: "person")
    try store.finishGate(attempt, outcome: .completed)
    #expect(try store.latestGate(first)?.state == .cancelled)
    let refused = try #require(await team.run(control(first, .retry), from: team.person).error)
    #expect(refused.message.contains("already been cancelled"))
    #expect(try store.readyGates().isEmpty)
  }

  @Test func queuedGateWaitsUntilResumeSettles() async throws {
    #expect(await answer(first) == nil)
    let store = team.store
    let records = AgentRecordBook(store: store)
    let id = try #require(store.inboxOwner(at: dev))
    let record = try #require(try store.agent(id: id))
    #expect(records.beginResume(record, agent: .claude, worktree: record.worktree, actor: "test"))
    records.resumeLaunched(agentID: id, surfaceID: dev)
    #expect(try store.readyGates().isEmpty)
    var requests = 0
    store.gatesChanged = { requests += 1 }
    records.endResume(agentID: id)
    #expect(requests == 1)
    #expect(try store.readyGates().map(\.task) == [first])
  }

  @Test func aFailedTerminalWriteCanBeCollectedWithoutRestart() async throws {
    #expect(await answer(first) == nil)
    let store = team.store
    let id = UUID()
    let date = Date()
    func row(_ completed: Bool) -> WorkflowHistoryIndex {
      WorkflowHistoryIndex(
        id: id, name: "Review", worktreeID: "tree", root: "/project",
        status: .init(state: completed ? "completed" : "running", step: nil, dependent: nil, attention: nil),
        startedAt: date, updatedAt: date, finishedAt: completed ? date : nil, directory: "missing", sourcePaneID: dev,
        participants: [:], sessions: [:])
    }
    let gate = try #require(try store.latestGate(first))
    try store.saveWorkflowRun(row(false), gate: gate)
    try store.database.run(
      """
      CREATE TRIGGER block_end BEFORE UPDATE ON workflow_runs WHEN NEW.state='completed'
      BEGIN SELECT RAISE(ABORT, 'full'); END
      """)
    let client = WorkflowRunIndexClient.store(store)
    client.deferGateResult(row(true))
    #expect(try !store.collectFinishedGates())
    #expect(try store.latestGate(first)?.state == .running)
    try store.database.run("DROP TRIGGER block_end")
    #expect(try store.collectFinishedGates(excluding: [id]))
    #expect(try store.workflowRun(id: id)?.finishedAt == nil)
    #expect(try store.collectFinishedGates())
    #expect(try store.workflowRun(id: id)?.state == "completed")
    #expect(try store.latestGate(first)?.state == .missing)
    #expect(try store.collectFinishedGates())
    #expect(try store.unreadInbox(for: gate.giver).filter { $0.kind == .submission }.count == 1)
  }

  @Test func missingHistoryCannotReplayAnAttempt() async throws {
    #expect(await answer(first) == nil)
    let id = UUID()
    let date = Date()
    let row = WorkflowHistoryIndex(
      id: id, name: "Review", worktreeID: "tree", root: "/project",
      status: .init(state: "running", step: nil, dependent: nil, attention: nil),
      startedAt: date, updatedAt: date, finishedAt: nil, directory: "missing", sourcePaneID: dev,
      participants: [:], sessions: [:])
    let giver = try #require(team.store.inboxOwner(at: lead))
    let gate = try #require(try team.store.latestGate(first))
    try team.store.saveWorkflowRun(row, gate: gate)
    let record = try #require(try team.store.mission(id: mission))
    #expect(try team.store.missionSummary(of: record, needsYou: [])?.reason == .gatePending(gate.workflow))
    let facts = try team.store.missionFacts(of: record, needsYou: [])
    #expect([.lead, .member("dev-1")].allSatisfy { facts.wait(of: $0) == .gatePending(gate.workflow) })
    let maker = PaneMaker(surfaceID: dev, agentID: team.agentID(dev))
    let launch = try #require(
      try team.store.reserve(MissionWorkflowPane(runID: id, role: "reviewer"), startedBy: maker))
    let reviewer = UUID()
    try team.store.bind(launch, to: reviewer, agentID: nil)
    team.store.memberActivity = { .init(isWorking: $0 == reviewer) }
    let working = try team.store.missionFacts(of: record, needsYou: [])
    #expect(working.members.contains { $0.activity.hasBackgroundWork })
    #expect([.lead, .member("dev-1")].allSatisfy { working.wait(of: $0) == .gatePending(gate.workflow) })
    try team.store.database.run("UPDATE workflow_runs SET state = 'needs_attention' WHERE id = ?", [id.uuidString])
    #expect(try team.store.missionSummary(of: record, needsYou: [])?.reason == .gateAttention(gate.workflow))
    #expect(try team.store.readyGates().isEmpty)
    #expect(throws: WorkflowHistoryError.self) { try team.store.deleteWorkflowRuns([id]) }
    try team.store.database.run(
      "CREATE TRIGGER fail_notice BEFORE INSERT ON inbox_items BEGIN SELECT RAISE(ABORT, 'full'); END")
    try team.restart()
    #expect(try team.store.latestGate(first)?.state == .running)
    #expect(throws: WorkflowHistoryError.self) { try team.store.deleteWorkflowRuns([id]) }
    try team.store.database.run("DROP TRIGGER fail_notice")
    #expect(try team.store.collectFinishedGates())
    #expect(try team.store.latestGate(first)?.state == .missing)
    try team.store.deleteWorkflowRuns([id])
    try team.restart()
    #expect(try team.store.unreadInbox(for: giver).filter { $0.kind == .submission }.count == 1)
    #expect(try team.store.readyGates().isEmpty)
  }
}
