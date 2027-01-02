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

  @Test func thePaneLimitExplainsGateCleanup() {
    let message = MissionCommandHandler.failure(MissionRefusal.liveLimit).error.message
    #expect(message.contains("Gates close their own role panes"))
    #expect(message.contains("prowl mission status"))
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
    let error = try #require(await team.run(accept, from: lead).error)
    #expect(error.code == CLIErrorCode.taskInvalidDecision)
    #expect(error.message.contains("prowl task gate \(second) --assignment 1 --submission 1 --attempt 1 --cancel"))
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
    let handler = TaskCommandHandler(store: team.dispatches, resolveCaller: { _ in nil })
    let response = await handler.handle(envelope: .init(output: .json, command: .task(control(first, .cancel))))
    #expect(response.error?.code == CLIErrorCode.missionsDisabled)
    #expect(response.error?.message.contains("Settings > Advanced") == true)
    #expect(response.error?.message.contains("PROWL_MISSIONS") == false)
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

extension GateAttemptTests {
  private func review(_ outcome: String, end: String = "A") async throws -> GateAttempt {
    let store = team.store
    try store.database.run(
      "UPDATE missions SET body = json_set(body, '$.submitGates.dev', ?) WHERE id = ?",
      [MissionStartInput.reviewLoop, mission])
    #expect(await answer(first) == nil)
    let gate = try #require(try store.latestGate(first))
    let evidence = GateEvidence(
      state: ["outcome": .string(outcome)], summary: "Reviewed.",
      review: TaskFacts(head: "A", changedFiles: 0), end: TaskFacts(head: end, changedFiles: 0))
    try store.finishGate(gate, outcome: .completed, evidence: evidence.encoded())
    return try #require(try store.latestGate(first))
  }

  @Test(arguments: ["needs_attention", "running", "completed"], [true, false])
  func retryOnlyTheCurrentGateNotice(_ state: String, failLookup: Bool) async throws {
    let store = team.store
    #expect(await answer(first) == nil)
    let gate = try #require(try store.latestGate(first))
    let id = UUID()
    let date = Date()
    func row(_ value: String) -> WorkflowHistoryIndex {
      WorkflowHistoryIndex(
        id: id, name: "Review", worktreeID: "tree", root: "/project",
        status: .init(state: value, step: "review", dependent: nil, attention: nil),
        startedAt: date, updatedAt: date, finishedAt: value == "completed" ? date : nil,
        directory: "missing", sourcePaneID: dev, participants: [:], sessions: [:])
    }
    try store.saveWorkflowRun(row("running"), gate: gate)
    // Shadow the gate table on this connection so the first query fails before any write.
    if failLookup {
      try store.database.run("CREATE TEMP TABLE gate_attempts(unavailable TEXT)")
    } else {
      try store.database.run(
        "CREATE TRIGGER refuse BEFORE INSERT ON inbox_items BEGIN SELECT RAISE(ABORT, 'full'); END")
    }
    var scheduled = false
    store.gatesChanged = { scheduled = true }
    #expect(throws: (any Error).self) { try store.saveWorkflowRun(row("needs_attention")) }
    #expect(scheduled)
    #expect(try store.workflowRun(id: id)?.state == "running")
    #expect(!store.retryGateProgress { _ in row("needs_attention") })
    try store.database.run(failLookup ? "DROP TABLE temp.gate_attempts" : "DROP TRIGGER refuse")
    #expect(store.retryGateProgress { _ in row(state) })
    #expect(store.retryGateProgress { _ in row("needs_attention") })
    let notices = try store.unreadInbox(for: gate.giver).filter { $0.task?.id == first }
    #expect(notices.count == (state == "needs_attention" ? 1 : 0))
    let payload = try await team.run(TaskInput(action: .read, id: first), from: lead).get(TaskReadPayload.self)
    #expect((payload.gate?.attention != nil) == (state == "needs_attention"))
  }

  @Test func attentionExplainsTheCauseAndAvailableAction() {
    let reason = "The reviewer is blocked."
    func explanation(_ actions: [WorkflowAttentionAction]) -> String {
      let attention = WorkflowRunRecord.Attention(
        reason: "blocked", message: reason, actions: actions, step: "review", role: "reviewer", ordinal: 2, issues: nil)
      return CoordinationStore.gateAttention(
        WorkflowHistoryIndex(
          id: UUID(), name: "Review", worktreeID: "tree", root: "/project",
          status: .init(state: "needs_attention", step: nil, dependent: nil, attention: attention),
          startedAt: Date(), updatedAt: Date(), finishedAt: nil, directory: "missing", sourcePaneID: dev,
          participants: [:], sessions: [:]))
    }
    let text = explanation([.focusPane, .retry, .cancel])
    #expect(text.contains(reason) && text.contains("Retry") && text.contains("panel"))
    #expect(!explanation([.focusPane, .cancel]).contains("Retry"))
  }

  @Test(arguments: [true, false])
  func gateAttentionNotifiesOnceAndRetractsOnResume(paneFirst: Bool) async throws {
    let store = team.store
    #expect(await answer(first) == nil)
    let gate = try #require(try store.latestGate(first))
    let id = UUID()
    func row(_ state: String) -> WorkflowHistoryIndex {
      WorkflowHistoryIndex(
        id: id, name: "Review", worktreeID: "tree", root: "/project",
        status: .init(state: state, step: "review", dependent: nil, attention: nil),
        startedAt: Date(), updatedAt: Date(), finishedAt: nil, directory: "missing", sourcePaneID: dev,
        participants: [:], sessions: [:])
    }
    try store.saveWorkflowRun(row("running"), gate: gate)
    let launch = try #require(
      try store.reserve(
        MissionWorkflowPane(runID: id, role: "reviewer"),
        startedBy: PaneMaker(surfaceID: dev, agentID: team.agentID(dev))))
    let reviewer = UUID()
    try store.bind(launch, to: reviewer, agentID: nil)
    try store.setPaused(true, missionID: mission)
    let record = try #require(try store.mission(id: mission))
    if paneFirst { try store.notifyLeadOfPermission(at: reviewer, id: "permission") }
    try store.saveWorkflowRun(row("needs_attention"))
    if !paneFirst { try store.notifyLeadOfPermission(at: reviewer, id: "permission") }
    try store.saveWorkflowRun(row("needs_attention"))
    let notices = try store.unreadInbox(for: gate.giver)
    #expect(notices.map(\.kind) == [.message])
    #expect(notices.first?.wake == false)
    #expect(try store.pauseStatus(of: record)?.waitingReports == 0)
    #expect(try store.pauseStatus(of: record)?.waitingInbox == 1)
    let payload = try await team.run(TaskInput(action: .read, id: first), from: lead).get(TaskReadPayload.self)
    #expect(payload.gate?.attention?.contains("review") == true)
    #expect(payload.awaitingDecision == false)
    try store.saveWorkflowRun(row("running"))
    #expect(try store.pauseStatus(of: record)?.waitingInbox == nil)
    #expect(try store.unreadInbox(for: gate.giver).allSatisfy { $0.task?.id != first })
    let active = try #require(try store.latestGate(first))
    try store.finishGate(active, outcome: .interrupted)
    #expect(try store.pauseStatus(of: record)?.waitingReports == 0)
    #expect(try store.pauseStatus(of: record)?.waitingInbox == 1)
    let notice = try #require(try store.unreadInbox(for: gate.giver).first { $0.kind == .submission })
    let body = try #require(try store.readInbox(id: notice.id, for: gate.giver)?.body)
    #expect(body.contains("prowl task gate \(first) --assignment 1 --submission 1 --attempt 1 --retry"))
    #expect(body.contains("Prowl stopped"))
    #expect(try store.pauseStatus(of: record)?.waitingInbox == nil)
  }

  private func run(
    _ id: UUID, stop reason: String?, role: String = "reviewer", participants: [String: [UUID]] = [:]
  ) -> WorkflowHistoryIndex {
    let attention = reason.map { reason in
      WorkflowRunRecord.Attention(
        reason: reason, message: "\(role) (Codex) stopped.",
        actions: reason == "needs_input" ? [.focusPane] : [.focusPane, .retry],
        step: "review", role: role, ordinal: 1, issues: nil)
    }
    return WorkflowHistoryIndex(
      id: id, name: "Review", worktreeID: "tree", root: "/project",
      status: .init(
        state: reason == nil ? "running" : "needs_attention", step: "review", dependent: nil, attention: attention),
      startedAt: Date(), updatedAt: Date(), finishedAt: nil, directory: "missing", sourcePaneID: dev,
      participants: participants, sessions: [:])
  }

  private func startReviewer(_ run: UUID) throws -> UUID {
    let launch = try #require(
      try team.store.reserve(
        MissionWorkflowPane(runID: run, role: "reviewer"),
        startedBy: PaneMaker(surfaceID: dev, agentID: team.agentID(dev))))
    let pane = UUID()
    try team.store.bind(launch, to: pane, agentID: nil)
    return pane
  }

  /// Only the person can answer the prompt or choose Retry, so each stop of the workflow is one item.
  @Test(arguments: ["needs_input", "turn_failed"])
  func eachStopOfAGateIsOneItemForThePerson(reason: String) async throws {
    let store = team.store
    #expect(await answer(first) == nil)
    let gate = try #require(try store.latestGate(first))
    let id = UUID()
    let isPrompt = reason == "needs_input"
    func save(isStopped: Bool, gate: GateAttempt? = nil) throws {
      try store.saveWorkflowRun(run(id, stop: isStopped ? reason : nil), gate: gate)
    }
    try save(isStopped: false, gate: gate)
    let reviewer = try startReviewer(id)
    let list = NeedsYouList(store: store)
    var new: [String] = []
    list.changed = { new += $1.map(\.id) }
    list.refresh()
    #expect(list.items.isEmpty)
    // The person paused all Missions, so the reminder waits for the end of the pause.
    try store.setPaused(true)
    try save(isStopped: true)
    list.refresh()
    let item = try #require(list.items.first)
    #expect(list.items.count == 1 && new.isEmpty)
    #expect(item.kind == .gate(gate.workflow, isPrompt: isPrompt) && item.answers.isEmpty)
    #expect(item.surfaceID == reviewer && item.agentID == team.agentID(dev) && item.missionID == mission)
    #expect(item.text.contains("reviewer (Codex) stopped.") && item.text.contains("Retry") != isPrompt)
    try store.setPaused(false)
    // A Retry that changes nothing saves the same state again.
    for _ in 1...2 {
      try save(isStopped: true)
      list.refresh()
    }
    #expect(new == [item.id])
    #expect(try store.needsYouWithoutText(in: mission).isEmpty)
    try save(isStopped: false)
    list.refresh()
    #expect(list.items.isEmpty)
    try save(isStopped: true)
    list.refresh()
    #expect(new.count == 2 && list.items.map(\.id) == [new[1]] && new[1] != item.id)
    try store.finishGate(#require(try store.latestGate(first)), outcome: .interrupted)
    list.refresh()
    #expect(list.items.isEmpty && new.count == 2)
  }

  /// A Retry can leave the old pane of the role open, and Open Pane must not go there.
  @Test func theItemOfAGateHasTheNewestPaneOfTheRole() async throws {
    let store = team.store
    #expect(await answer(first) == nil)
    let id = UUID()
    try store.saveWorkflowRun(run(id, stop: nil), gate: #require(try store.latestGate(first)))
    let old = try startReviewer(id)
    let new = try startReviewer(id)
    let panes = ["reviewer": [old, new]]
    try store.saveWorkflowRun(run(id, stop: "turn_failed", participants: panes))
    #expect(try store.needsYou().map(\.surfaceID) == [new])
    // With a closed pane, Open Pane goes to the member.
    store.endMissionLaunch(at: new, reason: .paneClosed, pendingWrites: team.dispatches.pendingWrites)
    let item = try #require(try store.needsYou().first)
    #expect(item.surfaceID == new && item.agentID == team.agentID(dev))
  }

  /// The member can be a role of its own gate. Prowl did not start that role.
  @Test func theItemOfAGateHasThePaneOfTheMember() async throws {
    let store = team.store
    #expect(await answer(first) == nil)
    let id = UUID()
    let panes = ["main": [dev]]
    try store.saveWorkflowRun(
      run(id, stop: nil, participants: panes), gate: #require(try store.latestGate(first)))
    try store.saveWorkflowRun(run(id, stop: "needs_input", role: "main", participants: panes))
    #expect(try store.needsYou().map(\.surfaceID) == [dev])
  }

  /// The Mission and the gate report the same prompt, so both reminders wait for the end of the last pause.
  @Test(arguments: ["reviewer", "main"], [true, false])
  func aPromptOfAGateDuringAPauseHasItsReminderAfterIt(role: String, isGateFirst: Bool) async throws {
    let store = team.store
    #expect(await answer(first) == nil)
    let id = UUID()
    let panes = ["main": [dev]]
    try store.saveWorkflowRun(run(id, stop: nil, participants: panes), gate: #require(try store.latestGate(first)))
    let reviewer = try startReviewer(id)
    let pane = role == "main" ? dev : reviewer
    var blocked: Set<UUID> = []
    store.memberActivity = { MemberActivity(isWorking: true, isBlocked: blocked.contains($0)) }
    let missions = MissionList(store: store)
    missions.pane = { AgentPane(worktreeID: "/w", tabID: TerminalTabID(rawValue: $0), surfaceID: $0) }
    let needsYou = NeedsYouList(store: store)
    var reminders: [UUID?] = []
    missions.prompted = { reminders.append($1.surfaceID) }
    needsYou.changed = { reminders += $1.map(\.surfaceID) }
    missions.start()
    needsYou.refresh()
    try store.setPaused(true)
    try store.setPaused(true, missionID: mission)
    func stop() throws {
      try store.saveWorkflowRun(run(id, stop: "needs_input", role: role, participants: panes))
      needsYou.refresh()
    }
    if isGateFirst { try stop() }
    blocked = [pane]
    missions.refresh()
    if !isGateFirst { try stop() }
    try store.setPaused(false)
    missions.refresh()
    needsYou.refresh()
    #expect(reminders.isEmpty && missions.prompts == [pane] && needsYou.items.map(\.surfaceID) == [pane])
    // The prompt of a pane outside of the gate does not wait.
    blocked = [pane, lead]
    missions.refresh()
    #expect(reminders == [lead])
    blocked = [pane]
    reminders = []
    try store.setPaused(false, missionID: mission)
    missions.refresh()
    needsYou.refresh()
    // The pane of the prompt drops the second one.
    #expect(reminders == [pane, pane])
  }

  /// The person answered the prompt during the pause, but the gate still waits for Retry and gave no reminder yet.
  @Test(arguments: [true, false])
  func onlyAGateThatStillWaitsHasItsReminderAfterThePause(isRetried: Bool) async throws {
    let store = team.store
    #expect(await answer(first) == nil)
    let id = UUID()
    try store.saveWorkflowRun(run(id, stop: nil), gate: #require(try store.latestGate(first)))
    let reviewer = try startReviewer(id)
    let needsYou = NeedsYouList(store: store)
    var reminders: [UUID?] = []
    needsYou.changed = { reminders += $1.map(\.surfaceID) }
    needsYou.refresh()
    try store.setPaused(true)
    try store.saveWorkflowRun(run(id, stop: "injection_failed:role_blocked"))
    needsYou.refresh()
    #expect(reminders.isEmpty && needsYou.items.count == 1)
    if isRetried { try store.saveWorkflowRun(run(id, stop: nil)) }
    try store.setPaused(false)
    for _ in 1...2 { needsYou.refresh() }
    #expect(reminders == (isRetried ? [] : [reviewer]))
  }

  @Test func refusalIncludesTheReasonAndRequiresAnExplanationToAccept() async throws {
    let store = team.store
    try store.database.run(
      "UPDATE missions SET body = json_set(body, '$.submitGates.dev', ?) WHERE id = ?",
      [MissionStartInput.reviewLoop, mission])
    #expect(await answer(first) == nil)
    let gate = try #require(try store.latestGate(first))
    team.close(dev)
    let record = try #require(try store.mission(id: mission))
    #expect(try store.missionSummary(of: record, needsYou: [])?.reason == .gateMemberGone("dev-1", gate.workflow))
    try store.finishGate(gate, outcome: .refused, evidence: "No pane available.")
    let notice = try #require(try store.unreadInbox(for: gate.giver).first { $0.kind == .submission })
    let body = try #require(try store.readInbox(id: notice.id, for: gate.giver)?.body)
    #expect(body.contains("No pane available."))
    #expect(body.contains("--attempt 1 --reason -"))
    #expect(!body.contains("If correct, accept it"))
    let payload = try await team.run(TaskInput(action: .read, id: first), from: lead).get(TaskReadPayload.self)
    #expect(payload.gate?.detail == "No pane available.")
    let ended = try #require(try store.latestGate(first))
    #expect(try store.gateStatus(ended).description.contains("No pane available."))
  }

  @Test func aQuestionReplacesTheNoticeAndRetryWithdrawsIt() async throws {
    let gate = try await review("needs user decision")
    let store = team.store
    let inbox = try store.unreadInbox(for: gate.giver)
    let item = try #require(inbox.first { $0.kind == .question })
    #expect(try store.question(id: item.id).receiver == gate.giver)
    #expect(!inbox.contains { $0.kind == .submission })
    #expect(try store.obligations(of: gate.giver, hasBackgroundWork: false).allSatisfy { $0.record != first })
    let body = try #require(try store.readInbox(id: item.id, for: gate.giver)?.body)
    #expect(body.hasPrefix("Question for the lead"))
    #expect(body.contains("answer"))
    #expect(body.contains("--attempt 1 --reason -"))
    #expect(!body.contains("After checking the work, accept it"))
    #expect(body.components(separatedBy: "Reviewed.").last?.contains("Report") == true)
    #expect(await team.run(control(first, .retry), from: lead).error == nil)
    #expect(try store.question(id: item.id).state == .withdrawn)
    let updated = try #require(try store.readInbox(id: item.id, for: gate.giver)?.body)
    #expect(updated.contains("attempt 2: queued"))
  }

  @Test func anAcceptedGateQuestionNoLongerAsksForADecision() async throws {
    let gate = try await review("needs user decision")
    let store = team.store
    let item = try #require(try store.unreadInbox(for: gate.giver).first { $0.kind == .question })
    let accept = TaskInput(
      action: .accept, id: first, assignment: 1, submission: 1, reason: "Checked", attempt: 1)
    #expect(await team.run(accept, from: lead).error == nil)
    let read = try #require(try store.readInbox(id: item.id, for: gate.giver))
    #expect(read.item.historical == true)
    #expect(read.body.contains("No decision required"))
    #expect(!read.body.contains("--retry"))
  }

  @Test func acceptanceKeepsTheVersionsAndTheReason() async throws {
    let gate = try await review("clean", end: "B")
    let accept = TaskInput(action: .accept, id: first, assignment: 1, submission: 1, attempt: 1)
    let refusal = await team.run(accept, from: lead).error
    #expect(refusal?.message.contains("At review: A. At gate end: B.") == true)
    let confirmed = TaskInput(
      action: .accept, id: first, assignment: 1, submission: 1, reason: "Checked B", attempt: 1)
    #expect(await team.run(confirmed, from: lead).error == nil)
    let decision = try #require(try team.store.dispatch(id: first)?.binding?.task?.gateAcceptance)
    #expect(decision.reason == "Checked B")
    #expect(decision.actor == gate.giver)
    let read = TaskInput(action: .read, id: first)
    let payload = try await team.run(read, from: lead).get(TaskReadPayload.self)
    var shown = try #require(payload.gate?.acceptance)
    #expect(shown.actorAgent == .init(agentID: gate.giver, paneID: lead.uuidString))
    #expect(
      try team.store.openMissions().first.map { try MissionCommandHandler.status(of: $0, in: team.store) }?
        .tasks.first { $0.id == first }?.acceptance == shown)
    shown.actorAgent = nil
    #expect(shown == decision)
    #expect(payload.gate?.description.contains("Checked B") == true)
  }

  @Test(arguments: ["not clean", "needs user decision"])
  func aVerifiedVersionStillNeedsAReasonForAnAdverseVerdict(_ outcome: String) async throws {
    let gate = try await review(outcome)
    let current = TaskFacts(head: "A", changedFiles: 0)
    let store = team.store
    #expect(try store.gatePayload(gate).review?.covers(current) == true)
    #expect(throws: (any Error).self) {
      try store.acceptance(gate, actor: gate.giver, reason: nil, at: current)
    }
    let decision = try store.acceptance(gate, actor: gate.giver, reason: "Resolved", at: current)
    #expect(decision.actor == gate.giver)
    #expect(decision.description.contains("Accepted by lead at A."))
  }

  @Test func onlyTheReviewedCleanVersionIsVerified() async throws {
    let gate = try await review("clean")
    let clean = TaskFacts(head: "A", changedFiles: 0)
    let dirty = TaskFacts(head: "A", changedFiles: 1)
    let review = try #require(try team.store.gatePayload(gate).review)
    #expect(review.covers(clean))
    #expect(!review.covers(dirty))
    #expect(!review.covers(.init(head: "B", changedFiles: 0)))
    #expect(!review.covers(nil))
    var evidence = GateEvidence(state: ["outcome": .string("not clean")], summary: "Fix", review: dirty, end: dirty)
    #expect(!evidence.verdict().covers(dirty))
    #expect(evidence.verdict().problem == nil)
    for value in ["", "new value"] {
      evidence.state = ["outcome": .string(value)]
      #expect(evidence.verdict().verdict == .notClean)
      #expect(evidence.verdict().problem != nil)
    }
    evidence.state = nil
    #expect(evidence.verdict().headline(at: nil).contains("missing"))
    evidence.state = ["outcome": .string("clean")]
    evidence.summary = " "
    #expect(evidence.verdict().verdict == .notClean)
    #expect(evidence.verdict().headline(at: nil).contains("Missing summary"))
  }
}
