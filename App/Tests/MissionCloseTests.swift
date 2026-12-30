import Clocks
import ConcurrencyExtras
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// `prowl mission close` and the forced close of the person, with a real store.
@MainActor
struct MissionCloseTests {
  /// `root` started a Mission whose lead gave `dev-1` a task.
  private struct Team {
    let fixture: MissionTeamFixture
    let root: UUID
    let lead: UUID
    let dev: UUID
    let mission: String
    let brief: String
    let task: String

    @MainActor
    init() async throws {
      fixture = try MissionTeamFixture()
      root = try fixture.openAgent("root")
      let started = try await fixture.start(from: root)
      (mission, brief) = (started.mission.id, try #require(started.brief))
      lead = try fixture.pane(of: "lead", in: mission)
      task = try await fixture.assignTask("dev", "Write", from: lead)
      dev = try fixture.pane(of: "dev-1", in: mission)
    }

    @MainActor
    func close(from pane: UUID?) async -> CommandResponse { await fixture.run(.close(id: mission), from: pane) }

    /// The brief is accepted and no work is open.
    @MainActor
    func finish() async throws {
      try await fixture.decideTask(task, by: dev, giver: lead)
      _ = try await fixture.report("Done", from: lead)
      try await fixture.decide(.accept, brief, assignment: 1, submission: 1, from: root)
    }

    @MainActor
    func forceClose() throws {
      let store = fixture.store
      let missions = try store.missionTrees(of: [#require(try store.mission(id: mission))])
      try #require(fixture.closer).forceClose(missions)
    }
  }

  private func openWork(_ response: CommandResponse) throws -> [MissionOpenWorkItem] {
    #expect(response.error?.code == CLIErrorCode.missionOpenWork)
    let details = try #require(response.error?.details).decode(as: [String: [MissionOpenWorkItem]].self)
    return try #require(details["open_work"])
  }

  private func run(source: UUID? = nil, maker: PaneMaker? = nil) throws -> WorkflowRunSession {
    let definition = try #require(WorkflowDocumentParser.parse(WorkflowRunMachineTests.adversarialReview).definition)
    let started = try WorkflowRunMachine.start(
      WorkflowRunStartRequest(
        definition: definition, runID: UUID(),
        context: WorkflowRunContext(
          scope: .user, definitionPath: nil,
          worktree: WorkflowRunWorktree(id: "wt", name: "wt", branch: "b", path: "/w"), sourcePaneID: source),
        bindings: [
          "author": .current(WorkflowRunMachineTests.authorPane),
          "reviewer": .launch(WorkflowRunMachineTests.reviewerProfile, pane: nil),
        ]),
      now: { Date(timeIntervalSince1970: 0) }, makeToken: { "T" })
    let folder = URL(filePath: "/w")
    var session = WorkflowRunSession(
      run: started.machine.run,
      worktree: Worktree(id: "wt", name: "wt", detail: "", workingDirectory: folder, repositoryRootURL: folder),
      launchPlans: [:])
    session.maker = maker
    return session
  }

  // MARK: - A plain close

  @Test func theParentClosesASettledMissionAndItsPanes() async throws {
    let team = try await Team()
    try await team.finish()
    let shell = team.fixture.openShell(by: team.dev)
    let other = team.fixture.openShell(by: team.root)
    let closed = try await team.close(from: team.root).get(MissionClosePayload.self)
    #expect(closed.panes == [team.lead, team.dev, shell].map(\.uuidString) && !closed.replayed)
    #expect(team.fixture.ended == [team.lead, team.dev, shell] && !team.fixture.ended.contains(other))
    #expect(try team.fixture.store.mission(id: team.mission)?.state == .closed)
    // The parent closed it itself, so it needs no item.
    #expect(try team.fixture.store.unreadInbox(for: "root").allSatisfy { $0.kind != .missionClosed })
    let again = try await team.close(from: team.root).get(MissionClosePayload.self)
    #expect(again.replayed && again.panes.isEmpty)
    // The worktree is free.
    _ = try await team.fixture.start(from: team.root)
  }

  @Test func aDismissedMemberStaysDismissed() async throws {
    let team = try await Team()
    try await team.finish()
    #expect(await team.fixture.run(.dismiss(.init(member: "dev-1")), from: team.lead).error == nil)
    let closed = try await team.close(from: team.root).get(MissionClosePayload.self)
    #expect(closed.panes == [team.lead.uuidString])
    #expect(try team.fixture.store.missionMembers(of: team.mission).map(\.state) == [.gone, .dismissed])
  }

  @Test func onlyTheParentAndThePersonClose() async throws {
    let team = try await Team()
    try await team.finish()
    let stranger = try team.fixture.openAgent("stranger")
    for pane in [team.lead, team.dev, stranger] {
      #expect(await team.close(from: pane).error?.code == CLIErrorCode.missionNotPermitted)
    }
    #expect(await team.close(from: nil).error?.code == CLIErrorCode.missionContextRequired)
    let shell = team.fixture.openShell(by: team.lead)
    #expect(await team.close(from: shell).error?.code == CLIErrorCode.missionBoundary)
    #expect(
      await team.fixture.run(.close(id: "none"), from: team.root).error?.code == CLIErrorCode.missionNotFound)
    #expect(team.fixture.ended.isEmpty)

    _ = try await team.close(from: team.fixture.person).get(MissionClosePayload.self)
    let item = try #require(try team.fixture.store.unreadInbox(for: "root").last)
    #expect(item.kind == .missionClosed && item.missionID == team.mission && item.wake)
    #expect(try team.fixture.store.readInbox(id: item.id, for: "root")?.body == "")
  }

  @Test(arguments: [false, true])
  func aCloseNoticeWaitsOnlyForTheParentPause(recover: Bool) async throws {
    let team = try MissionTeamFixture()
    let parent = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: parent)
    let child = try await team.start(from: lead, place: .new(.init(repository: "repo")))
    let id = child.mission.id
    let sender = try team.pane(of: "lead", in: id)
    let recipient = try #require(child.mission.parent.agentID)
    _ = try await team.report("Done", from: sender)
    try await team.decide(.accept, #require(child.brief), assignment: 1, submission: 1, from: lead)
    try team.store.setPaused(true, missionID: id)
    try team.store.setPaused(true, missionID: parent)
    var visible: [String] = []
    team.store.missionListChanged = { [weak store = team.store] in
      visible = MissionPauseCommand.commands(in: store).map(\.id)
    }
    _ = try await team.run(.close(id: id), from: team.person).get(MissionClosePayload.self)
    #expect(visible == ["mission.pause.all", "mission.continue.one." + parent])
    let closed = try #require(try team.store.mission(id: id))
    #expect(try team.store.pauseStatus(of: closed) == nil)
    let notice = try #require(try team.store.unreadInbox(for: recipient).first { $0.kind == .missionClosed })
    if recover { try team.queue.restoreInbox(recipient, at: lead, moved: []) }
    func lines() -> [String] { team.typed.filter { $0.pane == lead && $0.line.contains(notice.id) }.map(\.line) }
    await team.queue.flushAll()
    #expect(lines().isEmpty)
    #expect(try team.store.inboxEntry(id: notice.id, for: recipient)?.0.state == .queued)
    try team.store.setPaused(false, missionID: parent)
    await team.queue.flushAll()
    await team.queue.flushAll()
    #expect(lines().count == 1)
    #expect(try team.store.inboxEntry(id: notice.id, for: recipient)?.0.state == .delivered)
    try team.restart()
    #expect(team.store.pauses.individual == [id])
  }

  @Test func aRefusedCloseListsAllOpenWorkAndChangesNothing() async throws {
    let team = try await Team()
    let fixture = team.fixture
    let child = try await fixture.start(from: team.lead, place: .new(.init(repository: "repo"))).mission.id
    let question = try fixture.store.ask(
      id: "q", from: (team.lead, "Lead"), to: "dev", taskID: nil, text: "Which one?")
    let asked = try fixture.store.reportQuestion(
      id: "up", kind: .judgment, from: (team.lead, "Lead"), taskID: nil, text: "Which one?")
    let session = try run(maker: PaneMaker(surfaceID: team.dev, agentID: "dev"))
    fixture.workflowRuns = [session, try run()]
    let shell = fixture.openShell(by: team.dev)
    fixture.protected = [team.lead: [.agentActive], shell: [.longRunningCommand], team.root: [.agentActive]]

    let response = await team.close(from: team.root)
    #expect(
      try openWork(response) == [
        .init(kind: .task, id: team.brief, assignment: 1), .init(kind: .task, id: team.task, assignment: 1),
        .init(kind: .question, member: "dev-1", id: question.id), .init(kind: .question, id: asked.receipt.id),
        .init(kind: .child, id: child), .init(kind: .workflow, id: session.run.id.uuidString),
        .init(kind: .pane, member: "lead", id: team.lead.uuidString, reasons: [.agentActive]),
        .init(kind: .pane, member: "dev-1", id: shell.uuidString, reasons: [.longRunningCommand]),
      ])
    let message = try #require(response.error?.message)
    #expect(message.contains("prowl task accept") && message.contains("Only the person can close"))
    #expect(try fixture.store.mission(id: team.mission)?.state == .running && fixture.ended.isEmpty)
    #expect(try fixture.store.question(id: "q").state == .open)
  }

  /// The person often types the decision into the pane of the lead and then closes the Mission.
  @Test(arguments: [[WorktreeProtectedPane.Reason.agentActive], [.recentInput], [.agentActive, .recentInput]])
  func aCloseWaitsForATurnAndForInput(reasons: [WorktreeProtectedPane.Reason]) async throws {
    let team = try await Team()
    try await team.finish()
    team.fixture.protected = [team.lead: reasons]
    let closing = Task { await team.close(from: team.root) }
    for _ in 0..<3 {
      await Task.megaYield()
      await team.fixture.clock.advance(by: MissionOpenWork.turnPollInterval)
    }
    #expect(team.fixture.ended.isEmpty)
    team.fixture.protected = [:]
    await team.fixture.clock.advance(by: MissionOpenWork.turnPollInterval)
    #expect(await closing.value.error == nil)
    #expect(team.fixture.ended == [team.lead, team.dev])
  }

  @Test func aRefusalForRecentInputSaysHowLongToWait() async throws {
    let team = try await Team()
    try await team.finish()
    // No wait: a command can run for a long time.
    team.fixture.protected = [team.dev: [.longRunningCommand], team.lead: [.recentInput]]
    #expect(await team.close(from: team.root).error?.code == CLIErrorCode.missionOpenWork)
    team.fixture.protected = [team.dev: [.longRunningCommand]]
    #expect(await team.close(from: team.root).error?.message.contains("10 seconds") == false)
    team.fixture.protected = [team.lead: [.recentInput]]
    for pane in [team.root, team.fixture.person] {
      let closing = Task { await team.close(from: pane) }
      await team.fixture.clock.advance(by: MissionOpenWork.turnTimeout)
      let message = try #require(await closing.value.error?.message)
      #expect(message.contains("10 seconds after the last input") && message.contains("input method"))
    }
  }

  // MARK: - A forced close

  @Test func aForcedCloseEndsTheTreeWithItsWork() async throws {
    let team = try await Team()
    let fixture = team.fixture
    let childStart = try await fixture.start(from: team.lead, place: .new(.init(repository: "repo")))
    let child = childStart.mission.id
    let childLead = try fixture.pane(of: "lead", in: child)
    _ = try fixture.store.reportQuestion(
      id: "up", kind: .judgment, from: (team.lead, "Lead"), taskID: nil, text: "Which one?")
    let runs = [try run(source: childLead), try run(maker: PaneMaker(surfaceID: team.dev, agentID: "dev"))]
    fixture.workflowRuns = runs
    fixture.protected = [team.dev: [.agentActive]]
    _ = try await fixture.report("Done", from: childLead)
    let lines = fixture.typed.count

    try team.forceClose()
    #expect(fixture.ended == runs.map(\.run.id) + [childLead, team.lead, team.dev])
    #expect(fixture.openPanes == [team.root])
    for id in [team.mission, child] {
      #expect(try fixture.store.mission(id: id)?.state == .closed)
      #expect(try fixture.tasks(id).allSatisfy { $0.decision == .cancelled })
    }
    // A result stays the record of its task.
    let states = try fixture.tasks(child).map(\.state) + fixture.tasks(team.mission).map(\.state)
    #expect(states == [.completed, .abandoned, .abandoned])
    #expect(fixture.dispatches.snapshot(dispatchID: team.task)?.binding?.task?.decision == .cancelled)
    #expect(try fixture.store.question(id: "up").state == .withdrawn)
    // The parent agent gets one item, and nothing goes to a member that closed.
    await fixture.queue.flushAll()
    #expect(try fixture.store.unreadInbox(for: "root").map(\.kind) == [.missionClosed])
    #expect(fixture.typed.dropFirst(lines).allSatisfy { $0.pane == team.root })
    // The closed records stay after a restart.
    try fixture.restart()
    #expect(try fixture.store.dispatch(id: team.task)?.binding?.task?.decision == .cancelled)
  }

  @Test func aCloseWithdrawsTheReturnQuestionOfACoordinator() async throws {
    let team = try await Team()
    let fixture = team.fixture
    try await fixture.decideTask(team.task, by: team.dev, giver: team.lead)
    for number in 1...3 {
      _ = try await fixture.report("Try \(number)", from: team.lead)
      try await fixture.decide(.return, team.brief, assignment: number, submission: number, from: team.root)
    }
    let asked = try #require(try fixture.store.needsYou().first)
    #expect(asked.kind == .question(.returnLimit) && asked.agentID == "root")
    // The question is open work, and nobody in the Mission must answer it.
    fixture.protected = [:]
    #expect(try openWork(await team.close(from: team.root)).contains(.init(kind: .question, id: asked.id)))
    try team.forceClose()
    #expect(try fixture.store.needsYou().isEmpty)
    #expect(try fixture.store.question(id: asked.id).state == .withdrawn)
  }

  @Test func aLaunchInProgressCannotOpenAPaneAfterAForcedClose() async throws {
    let team = try MissionTeamFixture()
    let started = try await team.start(from: team.person)
    let lead = try team.pane(of: "lead", in: started.mission.id)
    team.holdsPreparations = true
    let assigning = await team.runToPreparation(.assign(.init(target: "dev", prompt: "Write")), from: lead)
    try #require(team.closer).forceClose([#require(try team.store.mission(id: started.mission.id))])
    let launches = team.launches.count
    team.finishPreparation(succeeds: true)
    #expect(await assigning.value.error != nil)
    #expect(team.openPanes.isEmpty && team.launches.count == launches)
  }

  @Test func aLeadWithNoBriefDoesNotStartAfterAForcedClose() async throws {
    let team = try MissionTeamFixture()
    team.holdsPreparations = true
    let starting = await team.runToPreparation(.start(team.request(brief: nil)), from: team.person)
    let mission = try #require(try team.store.openMissions().first)
    try #require(team.closer).forceClose([mission])
    team.finishPreparation(succeeds: true)
    #expect(await starting.value.error != nil)
    // Not only its pane must go away: the agent must never run.
    #expect(team.openPanes.isEmpty && team.launches.isEmpty)
  }

  @Test(arguments: [false, true])
  func aWorkflowRoleRechecksThePauseAfterPreparation(global: Bool) async throws {
    let team = try await Team()
    let store = team.fixture.store
    let role = MissionWorkflowPane(runID: UUID(), role: "reviewer")
    let maker = PaneMaker(surfaceID: team.dev, agentID: "dev")
    let launch = try #require(try store.reserve(role, startedBy: maker))
    let place = MissionWorkflowPlace(store: store, launch: launch)
    #expect(place.launchFailure() == nil)
    try store.setPaused(true, missionID: global ? nil : team.mission)
    guard case .failed(let message) = place.launchFailure() else {
      Issue.record("A paused Mission must refuse the launch.")
      return
    }
    #expect(message.contains("Active Agents") && message.contains("Retry"))
    #expect(!message.contains("Ask the person"))
    place.release(pendingWrites: team.fixture.dispatches.pendingWrites)
    try store.setPaused(false, missionID: global ? nil : team.mission)
    #expect(place.launchFailure() != nil)
  }

  @Test func aWorkflowRoleDoesNotStartAfterAForcedClose() async throws {
    let team = try await Team()
    let role = MissionWorkflowPane(runID: UUID(), role: "reviewer")
    let maker = PaneMaker(surfaceID: team.dev, agentID: "dev")
    let launch = try #require(try team.fixture.store.reserve(role, startedBy: maker))
    let place = MissionWorkflowPlace(store: team.fixture.store, launch: launch)
    #expect(place.launchFailure() == nil)
    try team.forceClose()
    #expect(place.launchFailure() != nil)
  }

  // MARK: - The list of the person

  @Test func onlyNewWorkNeedsANewConfirmation() async throws {
    let team = try await Team()
    let fixture = team.fixture
    let guardClient = try MissionWorktreeGuard.checking(#require(fixture.closer))
    let worktree = try #require(try fixture.store.mission(id: team.mission)).worktree.id
    fixture.protected = [team.lead: [.agentActive]]
    var seen = try #require(try guardClient.protection(for: [worktree]))
    #expect(
      seen.panes == [team.mission: [.init(id: team.lead, member: "lead"), .init(id: team.dev, member: "dev-1")]])
    #expect(!seen.isUpdated)
    seen.isRequested = true

    let shell = fixture.openShell(by: team.dev, title: "npm run build")
    fixture.protected[shell] = [.longRunningCommand]
    let updated = try #require(try guardClient.close(seen))
    #expect(updated.isUpdated && updated.isRequested && fixture.ended.isEmpty)
    #expect(updated.openWork[team.mission]?.last?.member == "dev-1")
    #expect(
      updated.panes[team.mission]?.last == .init(id: shell, kind: .shell, member: "dev-1", title: "npm run build"))

    // The same pane runs something new.
    fixture.protected[shell] = [.longRunningCommand, .agentActive]
    let busier = try #require(try guardClient.close(updated))
    #expect(busier.isUpdated && fixture.ended.isEmpty)

    // Work that ended, or less protection of the same pane, is no surprise.
    fixture.protected = [shell: [.recentInput]]
    #expect(try guardClient.close(busier) == nil)
    #expect(fixture.ended == [team.lead, team.dev, shell])
    #expect(try guardClient.protection(for: [worktree]) == nil)
  }

  @Test func theListNamesThePaneOfAWorkflowRole() async throws {
    let team = try await Team()
    let store = team.fixture.store
    let role = MissionWorkflowPane(runID: UUID(), role: "reviewer")
    let launch = try #require(
      try store.reserve(role, startedBy: PaneMaker(surfaceID: team.dev, agentID: team.fixture.agentID(team.dev))))
    let pane = team.fixture.openShell(by: team.dev)
    try store.bind(launch, to: pane, agentID: nil)
    let worktree = try #require(try store.mission(id: team.mission)).worktree.id
    let list = try MissionWorktreeGuard.checking(#require(team.fixture.closer)).protection(for: [worktree])
    #expect(
      list?.panes[team.mission]?.last == .init(id: pane, kind: .workflowRole("reviewer"), member: "dev-1"))
  }

  @Test func aTaskThatMovedIsNewWork() {
    func list(_ assignment: Int) -> MissionProtection {
      .init(openWork: ["m": [.init(kind: .task, id: "t", assignment: assignment)]])
    }
    #expect(list(1).isCovered(by: list(1)) && !list(2).isCovered(by: list(1)))
  }
}

extension MissionTeamFixture {
  /// The holder answers its first assignment and the giver accepts.
  fileprivate func decideTask(_ task: String, by holder: UUID, giver: UUID) async throws {
    _ = try await run(TaskInput(action: .done, id: task, assignment: 1, summary: "Done"), from: holder)
      .get(DispatchCompleteCommandPayload.self)
    try await decide(.accept, task, assignment: 1, submission: 1, from: giver)
  }
}
