import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The `result` report of a lead, and its accept, while the Mission has open work.
@MainActor
struct MissionResultTests {
  private struct Team {
    let fixture: MissionTeamFixture
    let mission: String
    let brief: String
    let root: UUID
    let lead: UUID
    let dev: UUID
    /// The open task of `dev`.
    let task: String
  }

  private func makeTeam() async throws -> Team {
    let fixture = try MissionTeamFixture()
    return try await makeTeam(in: fixture, from: fixture.openAgent("root"))
  }

  private func makeTeam(in fixture: MissionTeamFixture, from root: UUID) async throws -> Team {
    let started = try await fixture.start(
      from: root, place: fixture.launches.isEmpty ? .current : .new(.init(repository: "repo")))
    let lead = try fixture.pane(of: "lead", in: started.mission.id)
    let task = try await fixture.assign("dev", "Write it", from: lead).task
    return Team(
      fixture: fixture, mission: started.mission.id, brief: try #require(started.brief), root: root, lead: lead,
      dev: try fixture.pane(of: "dev-1", in: started.mission.id), task: task)
  }

  private func finish(_ team: Team, _ task: String, assignment: Int = 1) async throws {
    let done = TaskInput(action: .done, id: task, assignment: assignment, summary: "Written")
    _ = try await team.fixture.run(done, from: team.dev).get(DispatchCompleteCommandPayload.self)
  }

  private func settle(_ team: Team, _ task: String) async throws {
    try await finish(team, task)
    try await team.fixture.decide(.accept, task, assignment: 1, submission: 1, from: team.lead)
  }

  private func report(_ team: Team, force: Bool = false) async -> CommandResponse {
    await team.fixture.run(
      .report(.init(kind: .result, outcome: .succeeded, summary: "Shipped", force: force)), from: team.lead)
  }

  private func accept(_ team: Team, assignment: Int = 1, submission: Int = 1, from pane: UUID? = nil) async
    -> CommandResponse
  {
    await team.fixture.run(
      TaskInput(action: .accept, id: team.brief, assignment: assignment, submission: submission),
      from: pane ?? team.root)
  }

  private func openWork(_ response: CommandResponse) throws -> [MissionOpenWorkItem]? {
    #expect(response.error?.code == CLIErrorCode.missionOpenWork)
    return try response.error?.details?.decode(as: [String: [MissionOpenWorkItem]].self)["open_work"]
  }

  // MARK: - The report

  @Test func aResultNeedsADecisionForEachTask() async throws {
    let team = try await makeTeam()
    #expect(try openWork(await report(team)) == [.init(kind: .task, id: team.task, assignment: 1)])
    try await finish(team, team.task)
    #expect(try openWork(await report(team)) == [.init(kind: .task, id: team.task, assignment: 1, submission: 1)])
    #expect(try team.fixture.store.dispatch(id: team.brief)?.record.state == .pending)
    try await team.fixture.decide(.accept, team.task, assignment: 1, submission: 1, from: team.lead)
    let sent = try await report(team).get(MissionReportPayload.self)
    #expect(sent.submission == 1 && sent.openWork == nil)
    _ = try await accept(team).get(TaskReadPayload.self)
    #expect(try team.fixture.store.mission(id: team.mission)?.state == .completed)
  }

  @Test func anUnreadMessageAndAnOpenQuestionAreOpenWork() async throws {
    let team = try await makeTeam()
    try await settle(team, team.task)
    let store = team.fixture.store
    try store.enqueueInbox(.init(id: "m", kind: .message, sender: "lead", wake: true), for: "dev", body: "Look")
    _ = try store.ask(id: "q", from: (team.dev, "dev"), to: "lead", taskID: nil, text: "Which one?")
    #expect(
      try openWork(await report(team)) == [
        .init(kind: .question, member: "lead", id: "q"), .init(kind: .unread, member: "dev-1", id: "m"),
      ])
    _ = try store.readInbox(id: "m", for: "dev")
    _ = try store.replyToQuestion(id: "q", by: "lead", sender: "lead", text: "Blue")
    // The reply is one more item that `dev` must read.
    let reply = try #require(try store.unreadInbox(for: "dev").first { $0.kind == .reply })
    #expect(try openWork(await report(team)) == [.init(kind: .unread, member: "dev-1", id: reply.id)])
    _ = try store.readInbox(id: reply.id, for: "dev")
    #expect(await report(team).ok)
  }

  /// The lead can still answer it. A question to the party above is not open work.
  @Test func aQuestionOfAMemberThatIsGoneStaysOpenWork() async throws {
    let team = try await makeTeam()
    try await settle(team, team.task)
    let store = team.fixture.store
    _ = try store.ask(id: "q", from: (team.dev, "dev"), to: "lead", taskID: nil, text: "Which one?")
    _ = try store.ask(id: "up", from: (team.lead, "lead"), to: "root", taskID: nil, text: "Which place?")
    team.fixture.close(team.dev)
    let open = [MissionOpenWorkItem(kind: .question, member: "lead", id: "q")]
    let refused = await report(team)
    #expect(try openWork(refused) == open)
    #expect(refused.error?.message.contains("prowl message --withdraw <question-id>") == true)
    #expect(try await report(team, force: true).get(MissionReportPayload.self).openWork == open)
    #expect(try openWork(await accept(team)) == open)
    _ = try store.replyToQuestion(id: "q", by: "lead", sender: "lead", text: "Blue")
    #expect(await accept(team).ok)
  }

  @Test func aReportWaitsForTheEndOfTheLastTurn() async throws {
    let team = try await makeTeam()
    try await settle(team, team.task)
    var working: Set<UUID> = [team.dev, team.lead]
    team.fixture.store.memberActivity = { .init(isWorking: working.contains($0)) }
    let sent = Task { await report(team) }
    await team.fixture.clock.advance(by: .seconds(2))
    #expect(try team.fixture.store.dispatch(id: team.brief)?.record.state == .pending)
    working = [team.lead]
    await team.fixture.clock.advance(by: MissionOpenWork.turnPollInterval)
    #expect(await sent.value.ok)
  }

  @Test func aReportIsRefusedWhenAMemberWorksTooLong() async throws {
    let team = try await makeTeam()
    try await settle(team, team.task)
    team.fixture.store.memberActivity = { .init(isWorking: $0 == team.dev) }
    let refused = Task { await report(team) }
    await team.fixture.clock.advance(by: MissionOpenWork.turnTimeout)
    #expect(try openWork(await refused.value) == [.init(kind: .working, member: "dev-1")])
    // A background job can take long, so there is no wait.
    team.fixture.store.memberActivity = { .init(hasBackgroundWork: $0 == team.lead) }
    #expect(try openWork(await report(team)) == [.init(kind: .background, member: "lead")])
  }

  // MARK: - Force

  @Test func aForcedReportListsTheOpenWorkAndIsNotAccepted() async throws {
    let team = try await makeTeam()
    team.fixture.store.memberActivity = { .init(isWorking: $0 == team.dev || $0 == team.lead) }
    let open = [MissionOpenWorkItem(kind: .task, id: team.task, assignment: 1), .init(kind: .working, member: "dev-1")]
    let sent = try await report(team, force: true).get(MissionReportPayload.self)
    #expect(sent.openWork == open)
    let facts = try await team.fixture.read(team.brief, from: team.root).facts
    #expect(facts?.openWork == open && facts?.working == ["dev-1"])
    let item = try #require(try team.fixture.store.unreadInbox(for: "root").first)
    let body = try #require(try team.fixture.store.readInbox(id: item.id, for: "root")?.body)
    #expect(body.contains("The lead forced this report") && body.contains("task \(team.task) has no result"))
    #expect(body.contains("These members worked at the submission: dev-1."))
    for pane in [team.root, team.fixture.person] {
      #expect(try openWork(await accept(team, from: pane)) == open)
    }
    team.fixture.store.memberActivity = { _ in .init() }
    try await settle(team, team.task)
    #expect(await accept(team).ok)
  }

  @Test func aSubmissionNamesTheOtherMembersThatWork() async throws {
    let team = try await makeTeam()
    team.fixture.store.memberActivity = { _ in .init(isWorking: true) }
    try await finish(team, team.task)
    #expect(try await team.fixture.read(team.task, from: team.lead).facts?.working == ["lead"])
  }

  // MARK: - A new task after the report

  @Test func aNewTaskMakesTheResultVoid() async throws {
    let team = try await makeTeam()
    try await settle(team, team.task)
    _ = try await report(team).get(MissionReportPayload.self)
    let next = try await team.fixture.assign("dev", "One more", from: team.lead).task
    // The old command changes nothing, and the parent has one notice that does not wake it.
    let stale = await accept(team).error
    #expect(stale?.code == CLIErrorCode.taskStaleAssignment)
    #expect(stale?.message.contains("This result is void") == true)
    let brief = try #require(try team.fixture.store.dispatch(id: team.brief))
    #expect(brief.record.state == .pending && brief.binding?.task?.assignment == 2)
    #expect(brief.binding?.task?.returns == 0)
    let notices = try team.fixture.store.unreadInbox(for: "root").filter { $0.kind == .resultVoid }
    #expect(notices.count == 1 && notices.first?.wake == false)
    #expect(notices.first?.task == .init(id: team.brief, assignment: 1, submission: 1))
    #expect(try team.fixture.store.readInbox(id: try #require(notices.first?.id), for: "root")?.body == "")
    #expect(try team.fixture.log(team.mission).contains("dispatch.voided"))

    try await settle(team, next)
    let second = try await report(team).get(MissionReportPayload.self)
    #expect(second.assignment == 2 && second.submission == 2)
    #expect(await accept(team).error?.message.contains("This result is void") == true)
    // A result that the parent returned is old, but not void.
    try await team.fixture.decide(.return, team.brief, assignment: 2, submission: 2, from: team.root)
    #expect(await accept(team, assignment: 2, submission: 2).error?.message.contains("void") == false)
    _ = try await report(team).get(MissionReportPayload.self)
    #expect(await accept(team, assignment: 3, submission: 3).ok)
  }

  @Test func aTaskThatDoesNotStartKeepsTheResult() async throws {
    let team = try await makeTeam()
    try await settle(team, team.task)
    _ = try await report(team).get(MissionReportPayload.self)
    struct Refusal: Error {}
    team.fixture.store.willAssign = { _ in throw Refusal() }
    #expect(
      await team.fixture.run(.assign(.init(target: "dev", prompt: "One more")), from: team.lead).error != nil)
    #expect(try team.fixture.store.dispatch(id: team.brief)?.record.state == .completed)
    #expect(await accept(team).ok)
  }

  /// The task is saved, and then its delivery or the start of its member fails.
  @Test(arguments: [MissionTeamFixture.Fault.deliver, .bindTask, .noRecord])
  func aTaskThatFailsAfterItsBindingKeepsTheResult(fault: MissionTeamFixture.Fault) async throws {
    let fixture = try MissionTeamFixture()
    let root = try fixture.openAgent("root")
    let started = try await fixture.start(from: root)
    let (mission, brief) = (started.mission.id, try #require(started.brief))
    let lead = try fixture.pane(of: "lead", in: mission)
    if fault == .deliver {
      let task = try await fixture.assign("dev", "Write it", from: lead).task
      let dev = try fixture.pane(of: "dev-1", in: mission)
      #expect(await fixture.run(TaskInput(action: .done, id: task, assignment: 1, summary: "Written"), from: dev).ok)
      try await fixture.decide(.accept, task, assignment: 1, submission: 1, from: lead)
    }
    _ = try await fixture.report("Shipped", from: lead)
    fixture.fault = fault
    let assign = MissionAssignInput(target: "dev", prompt: "One more")
    #expect(await fixture.run(.assign(assign), from: lead).error != nil)
    #expect(try fixture.store.unreadInbox(for: "root").allSatisfy { $0.kind != .resultVoid })
    #expect(try !fixture.log(mission).contains("dispatch.voided"))

    // A later failure does not bring back a result that other work made void.
    fixture.fault = nil
    _ = try await fixture.assign("dev", "One more", from: lead)
    fixture.fault = .deliver
    #expect(await fixture.run(.assign(assign), from: lead).error != nil)
    let current = try #require(try fixture.store.dispatch(id: brief))
    #expect(current.record.state == .pending && current.binding?.task?.assignment == 2)
  }

  @Test func aFailedTaskLeavesTheResultForTheAccept() async throws {
    let team = try await makeTeam()
    try await settle(team, team.task)
    _ = try await report(team).get(MissionReportPayload.self)
    team.fixture.fault = .deliver
    #expect(await team.fixture.run(.assign(.init(target: "dev", prompt: "More")), from: team.lead).error != nil)
    #expect(await accept(team).ok)
  }

  @Test func aQueuedTaskMakesTheResultVoidAtItsDelivery() async throws {
    let team = try await makeTeam()
    try await settle(team, team.task)
    _ = try await report(team).get(MissionReportPayload.self)
    team.fixture.undetected = [team.dev]
    let next = try await team.fixture.assign("dev", "One more", from: team.lead)
    #expect(next.status == .queued)
    #expect(try team.fixture.store.dispatch(id: team.brief)?.record.state == .completed)
    #expect(try openWork(await accept(team)) == [.init(kind: .task, id: next.task, assignment: 1)])
    team.fixture.undetected = []
    await team.fixture.queue.flushAll()
    #expect(try team.fixture.store.dispatch(id: team.brief)?.record.state == .pending)
  }

  /// The report listed this task as open work, so its later delivery is not new work.
  @Test func theDeliveryOfAnOlderTaskKeepsAForcedResult() async throws {
    let team = try await makeTeam()
    try await settle(team, team.task)
    team.fixture.undetected = [team.dev]
    let queued = try await team.fixture.assign("dev", "One more", from: team.lead)
    #expect(queued.status == .queued)
    _ = try await report(team, force: true).get(MissionReportPayload.self)
    team.fixture.undetected = []
    await team.fixture.queue.flushAll()
    #expect(try team.fixture.log(team.mission).filter { $0 == "task.delivered" }.count == 3)
    #expect(try team.fixture.store.dispatch(id: team.brief)?.record.state == .completed)
  }

  @Test func newWorkWithdrawsTheQuestionAboutTheOldResult() async throws {
    let parent = try await makeTeam()
    let child = try await makeTeam(in: parent.fixture, from: parent.lead)
    let (fixture, store) = (parent.fixture, parent.fixture.store)
    try await settle(child, child.task)
    for number in 1...3 {
      _ = try await report(child).get(MissionReportPayload.self)
      guard number < 3 else { break }
      try await fixture.decide(.return, child.brief, assignment: number, submission: number, from: child.root)
    }
    func decide(_ action: TaskInput.Action, _ number: Int, from pane: UUID) async -> CommandResponse {
      let input = TaskInput(
        action: action, id: child.brief, assignment: number, submission: action == .cancel && number > 3 ? 3 : number,
        reason: action == .return ? "Still wrong" : nil)
      return await fixture.run(input, from: pane)
    }
    let asked = try await decide(.return, 3, from: child.root).get(TaskReadPayload.self).question
    let first = try #require(asked)
    let second = try store.forwardQuestion(id: first.id, by: "root", sender: "root")
    #expect(try store.needsYou().map(\.id) == [second.id])

    let task = try await fixture.assign("dev", "One more", from: child.lead).task
    #expect(try [first.id, second.id].map { try store.question(id: $0).state } == [.withdrawn, .withdrawn])
    #expect(try store.needsYou().isEmpty)
    #expect(try store.unreadInbox(for: "lead").allSatisfy { $0.kind != .withdrawal })
    #expect(await decide(.cancel, 4, from: parent.root).error?.code == CLIErrorCode.dispatchSourceMismatch)
    try await settle(child, task)
    _ = try await report(child).get(MissionReportPayload.self)
    #expect(await decide(.accept, 4, from: parent.root).error?.code == CLIErrorCode.dispatchSourceMismatch)
    #expect(await decide(.accept, 4, from: child.root).ok)
  }

  // MARK: - The return limit

  /// `dev` submits, and `lead` returns the submission two times. The third submission waits.
  private func reachLimit(_ team: Team) async throws {
    for number in 1...2 {
      try await finish(team, team.task, assignment: number)
      try await team.fixture.decide(.return, team.task, assignment: number, submission: number, from: team.lead)
    }
    try await finish(team, team.task, assignment: 3)
  }

  private func returnAgain(_ team: Team, _ number: Int, from pane: UUID) async -> CommandResponse {
    await team.fixture.run(
      TaskInput(action: .return, id: team.task, assignment: number, submission: number, reason: "Still wrong"),
      from: pane)
  }

  private func body(of item: InboxItem, for agent: String, in team: Team) throws -> String {
    try #require(try team.fixture.store.readInbox(id: item.id, for: agent)).body
  }

  @Test func theThirdReturnAsksThePartyAbove() async throws {
    let team = try await makeTeam()
    let store = team.fixture.store
    try await reachLimit(team)
    let asked = try await returnAgain(team, 3, from: team.lead).get(TaskReadPayload.self)
    let question = try #require(asked.question)
    #expect(asked.state == .completed && asked.assignment == 3 && asked.awaitingDecision == true)
    // A retry asks nothing new.
    let retry = try await returnAgain(team, 3, from: team.lead).get(TaskReadPayload.self)
    #expect(retry.question == question && retry.replayed == true)
    #expect(try store.needsYou().isEmpty)
    let item = try #require(try store.unreadInbox(for: "root").first { $0.kind == .question })
    #expect(item.id == question.id && item.questionKind == .returnLimit && item.missionID == team.mission)
    let text = try body(of: item, for: "root", in: team)
    #expect(text.contains("Still wrong") && text.contains("Submission 3 (succeeded)") && text.contains("Add a test"))
    #expect(text.contains("prowl task return \(team.task) --assignment 3 --submission 3 --reason -"))
    #expect(throws: QuestionFailure.needsDecision(taskID: team.task)) {
      try store.replyToQuestion(id: question.id, by: "root", sender: "root", text: "Yes")
    }

    // The parent can answer the question, and it cannot give the task to a different agent.
    let move = TaskInput(
      action: .move, id: team.task, assignment: 3, submission: 3,
      destination: try team.fixture.openAgent("other").uuidString)
    #expect(await team.fixture.run(move, from: team.root).error?.code == CLIErrorCode.dispatchSourceMismatch)
    #expect(try store.question(id: question.id).state == .open)

    // The parent did not give the task. It decides only because the question is open.
    let returned = try await returnAgain(team, 3, from: team.root).get(TaskReadPayload.self)
    #expect(returned.state == .pending && returned.assignment == 4)
    #expect(try store.question(id: question.id).state == .answered)
    let reply = try #require(try store.unreadInbox(for: "lead").first { $0.kind == .reply })
    #expect(try body(of: reply, for: "lead", in: team).contains("one more time.\nReason: Still wrong"))
    #expect(await returnAgain(team, 4, from: team.root).error?.code == CLIErrorCode.dispatchSourceMismatch)
    try await finish(team, team.task, assignment: 4)
    #expect(try await returnAgain(team, 4, from: team.lead).get(TaskReadPayload.self).question?.state == .open)
  }

  @Test func theThirdReturnInAChildMissionAsksTheLeadOfItsParent() async throws {
    let parent = try await makeTeam()
    let child = try await makeTeam(in: parent.fixture, from: parent.lead)
    let store = parent.fixture.store
    try await reachLimit(child)
    let question = try #require(try await returnAgain(child, 3, from: child.lead).get(TaskReadPayload.self).question)
    let item = try #require(try store.unreadInbox(for: "lead").first { $0.kind == .question })
    #expect(item.id == question.id && item.missionID == child.mission)
    #expect(try store.unreadInbox(for: "root").isEmpty && store.needsYou().isEmpty)
    // The root is not the party above the child.
    #expect(await returnAgain(child, 3, from: parent.root).error?.code == CLIErrorCode.dispatchSourceMismatch)
    #expect(await returnAgain(child, 3, from: parent.lead).ok)
  }

  @Test func onlyTheAppGivesTheAnswerOfThePersonAfterTheLimit() async throws {
    let team = try await makeTeam()
    let store = team.fixture.store
    try await reachLimit(team)
    let first = try #require(try await returnAgain(team, 3, from: team.lead).get(TaskReadPayload.self).question)
    let second = try store.forwardQuestion(id: first.id, by: "root", sender: "root")
    let item = try #require(try store.needsYou().first)
    #expect(item.id == second.id && item.kind == .question(.returnLimit))
    #expect(item.task == .init(id: team.task, assignment: 3, submission: 3) && !item.text.contains("prowl task"))
    let accept = TaskInput(action: .accept, id: team.task, assignment: 3, submission: 3)
    #expect(await team.fixture.run(accept, from: team.fixture.person).error?.code == CLIErrorCode.missionNotPermitted)

    _ = try team.fixture.dispatches.reviewTask(
      accept, party: .person, inApp: .question(second.id), checkReturn: { _ in })
    #expect(try store.dispatch(id: team.task)?.binding?.task?.decision == .accepted)
    #expect(try [first.id, second.id].map { try store.question(id: $0).state } == [.answered, .answered])
    for agent in ["root", "lead"] {
      let reply = try #require(try store.unreadInbox(for: agent).first { $0.kind == .reply })
      #expect(try body(of: reply, for: agent, in: team).contains("is accepted"))
    }
    #expect(try store.needsYou().isEmpty)
  }

  @Test func aDecisionBelowThePersonWithdrawsTheQuestionToThePerson() async throws {
    let team = try await makeTeam()
    let store = team.fixture.store
    try await reachLimit(team)
    let first = try #require(try await returnAgain(team, 3, from: team.lead).get(TaskReadPayload.self).question)
    let second = try store.forwardQuestion(id: first.id, by: "root", sender: "root")
    let cancel = TaskInput(action: .cancel, id: team.task, assignment: 3, submission: 3)
    #expect(await team.fixture.run(cancel, from: team.root).ok)
    #expect(try store.question(id: first.id).state == .answered)
    #expect(try store.question(id: second.id).state == .withdrawn && store.needsYou().isEmpty)
    #expect(try store.unreadInbox(for: "root").allSatisfy { $0.kind != .withdrawal })
  }

  @Test func aDecisionOfTheGiverWithdrawsTheQuestion() async throws {
    let team = try await makeTeam()
    try await reachLimit(team)
    let question = try #require(try await returnAgain(team, 3, from: team.lead).get(TaskReadPayload.self).question)
    try await team.fixture.decide(.accept, team.task, assignment: 3, submission: 3, from: team.lead)
    #expect(try team.fixture.store.question(id: question.id).state == .withdrawn)
    #expect(try team.fixture.store.unreadInbox(for: "root").allSatisfy { $0.kind != .question })
  }

  // MARK: - The person as the parent

  @Test func thePersonHasNoReturnLimitAndSeesEachResult() async throws {
    let fixture = try MissionTeamFixture()
    let started = try await fixture.start(from: fixture.person)
    let lead = try fixture.pane(of: "lead", in: started.mission.id)
    var brief = ""
    for number in 1...4 {
      brief = try await fixture.report("Try \(number)", from: lead).task
      let item = try #require(try fixture.store.needsYou().first)
      #expect(item.kind == .result(.succeeded) && item.id == brief && item.text == "Try \(number)")
      #expect(item.task == .init(id: brief, assignment: number, submission: number))
      if number < 4 {
        try await fixture.decide(.return, brief, assignment: number, submission: number, from: fixture.person)
        #expect(try fixture.store.needsYou().isEmpty)
      }
    }
    try await fixture.decide(.accept, brief, assignment: 4, submission: 4, from: fixture.person)
    #expect(try fixture.store.needsYou().isEmpty)
  }
}
