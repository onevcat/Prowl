import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// A coordinator asks the person with a command (docs-ai 103.045).
@MainActor
struct CoordinatorQuestionTests {
  private let team: MissionTeamFixture

  init() throws { team = try MissionTeamFixture() }

  private var store: CoordinationStore { team.store }

  private func startCoordinator(_ text: String = "Fix the bug") async throws -> (id: String, pane: UUID) {
    let launcher = try #require(team.coordinators)
    let coordinator = try await launcher.start(.init(text: text, profileID: team.profile.id.uuidString))
    let pane = try #require(team.openPanes.last)
    try team.startSession(in: pane)
    return (coordinator.id, pane)
  }

  private func startMission(from pane: UUID) async throws -> String {
    try await team.start(from: pane, place: .new(.init(repository: "repo"))).mission.id
  }

  private func ask(
    _ text: String = "Blue or red?", approval: Bool = false, from pane: UUID
  ) async throws -> MissionMessagePayload {
    try await team.run(.message(.init(kind: .question, approval: approval, text: text)), from: pane)
      .get(MissionMessagePayload.self)
  }

  private func askPerson(_ text: String = "Blue or red?", from pane: UUID) async throws -> String {
    try #require(try await ask(text, from: pane).question?.id)
  }

  private func answer(_ question: String, _ text: String = "Blue") async -> NeedsYouFailure? {
    let list = NeedsYouList(store: store, clock: TestClock())
    return await list.answer(.text(question: question, text))
  }

  private func row(of id: String) -> MissionCoordinator? {
    let list = MissionList(store: store, clock: TestClock())
    list.canResume = { [store] in (try? store.agent(id: $0))?.sessionID != nil }
    list.start()
    return list.coordinators.first { $0.id == id }
  }

  private func setMissions(_ state: MissionState) throws {
    try store.database.run("UPDATE missions SET state = ? WHERE kind = 'team'", [state.rawValue])
  }

  @Test func closingTheFailedPaneLeavesTheNewAgentAndItsQuestionAlone() async throws {
    let launcher = try #require(team.coordinators)
    let request = NewMissionRequest(text: "Fix it", profileID: team.profile.id.uuidString)
    let first = try await launcher.start(request)
    let old = try #require(team.openPanes.first)
    team.endAgent(in: old)
    let saved = try launcher.save(request, retrying: first.id)
    let next = await launcher.launch(saved.row, inBackground: true)
    let pane = try #require(team.openPanes.first { $0 != old })
    #expect(saved.replacing == old && team.openPanes.contains(old))
    #expect(next.agentID != first.agentID)
    try team.startSession(in: pane)
    let question = try await askPerson(from: pane)

    team.close(old)
    let row = try store.coordinator(id: first.id)
    #expect(row.agentID == next.agentID && row.state == .running)
    #expect(team.openPanes == [pane])
    #expect(try store.needsYou().map(\.id) == [question])
    #expect(await answer(question) == nil)
  }

  @Test func aQuestionBeforeTheFirstMissionKeepsBothWaysOfAnswering() async throws {
    let (id, pane) = try await startCoordinator()
    let first = try await askPerson(from: pane)
    #expect(await answer(first) == nil)
    let second = try await askPerson(from: pane)
    team.personText[pane] = .now
    let response = await team.run(.reply(.init(id: second, text: "Red", fromPerson: true)), from: pane)
    #expect(response.error == nil)
    let rows = try store.database.run(
      """
      SELECT e.kind, e.actor, i.body FROM coordinator_events h JOIN events e USING(sequence)
        JOIN questions q ON q.id = e.record_id
        JOIN inbox_items i ON i.id = CASE WHEN e.kind = 'question.asked' THEN q.id ELSE q.reply_id END
      WHERE h.coordinator_id = ? ORDER BY sequence
      """, [id])
    #expect(rows.map { $0[0] } == ["question.asked", "question.answered", "question.asked", "question.answered"])
    #expect(try rows.map { try store.readBody($0[2]) } == ["Blue or red?", "Blue", "Blue or red?", "Red"])
    #expect(rows.filter { $0[0] == "question.answered" }.map { $0[1] } == ["person", TaskParty.person(through: pane)])
  }

  @Test func aQuestionCallsThePersonWhileAMissionRuns() async throws {
    let (id, pane) = try await startCoordinator()
    let mission = try await startMission(from: pane)
    #expect(row(of: id)?.status == .waiting)
    let asked = try await ask("\nBlue or red?\nBoth work.", from: pane)
    #expect(asked.mission == nil && asked.kind == .question && asked.personAnswersIn == .pane)

    let item = try #require(try store.needsYou().first)
    #expect(item.id == asked.question?.id && item.kind == .question(.judgment) && item.missionID == nil)
    #expect(item.coordinatorID == id && item.title == "The coordinator of “Fix the bug” has a question")
    #expect(row(of: id)?.status == .question("Blue or red?") && row(of: id)?.rank == .needsYou)
    // It is no work of the Mission.
    #expect(try store.needsYouWithoutText(in: mission).isEmpty)
    #expect(try !store.openWorkBeforeClose(of: mission).contains { $0.kind == .question })
  }

  @Test func theAnswerInTheAppWakesTheCoordinator() async throws {
    let (id, pane) = try await startCoordinator()
    _ = try await startMission(from: pane)
    let first = try await askPerson("First?", from: pane)
    let second = try await askPerson("Second?", from: pane)
    #expect(try store.needsYou().map(\.id) == [first, second])
    #expect(row(of: id)?.status == .question("First?"))
    let lines = team.typed.count
    #expect(await answer(first) == nil)
    await team.queue.flushAll()
    #expect(team.typed.dropFirst(lines).contains { $0.pane == pane })
    #expect(row(of: id)?.status == .question("Second?"))
    #expect(await answer(second) == nil)
    #expect(try store.needsYou().isEmpty && row(of: id)?.status == .waiting)
    #expect(await answer(second) == .changed)
  }

  @Test func theCoordinatorPassesOnTheAnswerFromItsPane() async throws {
    let (_, pane) = try await startCoordinator()
    let question = try await askPerson(from: pane)
    func reply(from pane: UUID) async -> CommandResponse {
      await team.run(.reply(.init(id: question, text: "Blue", fromPerson: true)), from: pane)
    }
    #expect(await reply(from: pane).error?.message == PersonAnswerRefusal.noText)
    let other = try await startCoordinator("Other").pane
    team.personText = [pane: .now, other: .now]
    #expect(await reply(from: other).error?.message == PersonAnswerRefusal.notAsker)
    // The lead of a Mission of the person asked it.
    let mission = try await team.start(from: team.person, brief: "Ship it").mission.id
    let lead = try team.pane(of: "lead", in: mission)
    team.personText[lead] = .now
    #expect(await reply(from: lead).error?.message == PersonAnswerRefusal.notAsker)
    let ofLead = try await askPerson(from: lead)
    team.personText[pane] = .now
    let refused = await team.run(.reply(.init(id: ofLead, text: "Blue", fromPerson: true)), from: pane)
    #expect(refused.error?.message == PersonAnswerRefusal.notAsker)
    #expect(try store.needsYou().map(\.id) == [question, ofLead])
    let lines = team.typed.count
    #expect(try await reply(from: pane).get(QuestionReceipt.self).state == .answered)
    await team.queue.flushAll()
    #expect(team.typed.count == lines)
    #expect(try store.needsYou().map(\.id) == [ofLead])
  }

  @Test func aLongRequestGivesAShortTitle() async throws {
    let (_, pane) = try await startCoordinator(String(repeating: "word ", count: 40))
    _ = try await ask(from: pane)
    let title = try #require(try store.needsYou().first?.title)
    #expect(title.count < 110 && title.contains("…”"))
  }

  @Test func anApprovalIsAnsweredOnlyInTheApp() async throws {
    let (_, pane) = try await startCoordinator()
    let asked = try await ask(approval: true, from: pane)
    #expect(asked.personAnswersIn == .app)
    #expect(try store.needsYou().map(\.kind) == [.question(.approval)])
  }

  @Test func anAgentThatThePersonStartedAsksWhenItHasAMission() async throws {
    let pane = try team.openAgent("outsider")
    let input = MissionInput.message(.init(kind: .question, text: "Blue or red?"))
    #expect(await team.run(input, from: pane).error?.code == CLIErrorCode.missionContextRequired)
    #expect(await team.run(input, from: team.person).error?.code == CLIErrorCode.missionContextRequired)
    _ = try await startMission(from: pane)
    let question = try await askPerson(from: pane)
    let item = try #require(try store.needsYou().first)
    #expect(item.title == "A coordinator has a question")
    // It has a row while a Mission of it is open. Later the person answers in Needs You or in the pane.
    let id = try #require(item.coordinatorID)
    #expect(row(of: id)?.status == .question("Blue or red?") && row(of: id)?.questionCount == 1)
    try setMissions(.closed)
    #expect(row(of: id) == nil)
    #expect(try store.needsYou().map(\.id) == [question])
    #expect(await answer(question) == nil)
    #expect(try store.needsYou().isEmpty)
    let second = try await askPerson(from: pane)
    team.personText[pane] = .now
    let reply = await team.run(.reply(.init(id: second, text: "Blue", fromPerson: true)), from: pane)
    #expect(reply.ok)
    #expect(try store.needsYou().isEmpty)
  }

  @Test func aMemberAndAProgressAreRefused() async throws {
    let (_, pane) = try await startCoordinator()
    let mission = try await startMission(from: pane)
    let lead = try team.pane(of: "lead", in: mission)
    _ = try await team.assignTask("dev", "Write it", from: lead)
    let dev = try team.pane(of: "dev-1", in: mission)
    #expect(await team.run(.message(.init(kind: .question, text: "?")), from: dev).ok == false)
    #expect(await team.run(.message(.init(kind: .progress, text: "Half")), from: pane).ok == false)
    #expect(try store.needsYou().isEmpty)
  }

  @Test func aQuestionCannotNameATaskOfAMission() async throws {
    let (_, pane) = try await startCoordinator()
    let mission = try await startMission(from: pane)
    let brief = try #require(try team.tasks(mission).first?.id)
    let response = await team.run(.message(.init(kind: .question, task: brief, text: "?")), from: pane)
    #expect(response.error?.code == CLIErrorCode.invalidArgument)
    #expect(try store.needsYou().isEmpty)
  }

  @Test func theAnswerWaitsForACoordinatorThatIsGone() async throws {
    let (id, pane) = try await startCoordinator()
    _ = try await startMission(from: pane)
    let agentID = try #require(team.agentID(pane))
    let question = try await askPerson(from: pane)
    team.endAgent(in: pane)
    #expect(try store.needsYou().map(\.id) == [question] && row(of: id)?.status == .gone)
    try setMissions(.completed)
    #expect(row(of: id)?.status == .question("Blue or red?"))
    #expect(row(of: id)?.actions.contains(.resume(agentID: agentID)) == true)
    #expect(await answer(question) == nil)
    #expect(row(of: id)?.status == .completed)
    #expect(try store.unreadInbox(for: agentID).map(\.kind) == [.reply])
  }

  /// The confirmation of the close promises this.
  @Test func anAnswerAfterTheCloseReachesTheResumedCoordinator() async throws {
    let (id, pane) = try await startCoordinator()
    _ = try await startMission(from: pane)
    let agentID = try #require(team.agentID(pane))
    let question = try await askPerson(from: pane)
    team.close(pane)
    #expect(row(of: id)?.questionCount == 1)
    #expect(await answer(question) == nil)
    #expect(row(of: id)?.questionCount == 0)
    let resumed = try team.resumeOutside(agentID)
    try team.queue.restoreInbox(agentID, at: resumed, moved: [])
    await team.queue.flushAll()
    #expect(team.typed.contains { $0.pane == resumed })
    #expect(try store.unreadInbox(for: agentID).map(\.kind) == [.reply])
  }

  @Test func theQuestionGoesAwayWithTheRow() async throws {
    let (id, pane) = try await startCoordinator()
    let agentID = try #require(team.agentID(pane))
    let question = try await askPerson(from: pane)
    team.close(pane)
    #expect(row(of: id) == nil)
    #expect(try store.needsYou().isEmpty)
    func events() throws -> [String] {
      try store.database.run("SELECT kind FROM events WHERE record_id = ? ORDER BY sequence", [question]).map { $0[0] }
    }
    #expect(try events().last == "question.asker_pane_closed")
    // A resume from the list of ended agents brings both back.
    _ = try team.resumeOutside(agentID)
    #expect(row(of: id) != nil)
    #expect(try store.needsYou().map(\.id) == [question])
    try #require(team.coordinators).remove(id)
    #expect(try store.needsYou().isEmpty && store.question(id: question).state == .withdrawn)
    #expect(try events().last == "question.withdrawn")
  }

  /// What the person loses with this pane, for the confirmation of the close.
  @Test func aPaneKnowsItsOpenQuestions() async throws {
    let (_, pane) = try await startCoordinator()
    #expect(try store.coordinatorQuestions(at: pane) == nil)
    let mission = try await startMission(from: pane)
    let lead = try team.pane(of: "lead", in: mission)
    _ = try await askPerson(from: lead)
    #expect(try store.coordinatorQuestions(at: pane) == nil && store.coordinatorQuestions(at: lead) == nil)

    let first = try await askPerson("First?", from: pane)
    _ = try await askPerson("Second?", from: pane)
    #expect(try store.coordinatorQuestions(at: pane) == .init(count: 2, row: .stays))
    try setMissions(.closed)
    #expect(await answer(first) == nil)
    #expect(try store.coordinatorQuestions(at: pane) == .init(count: 1, row: .goesAway))

    // The agent can end before the pane closes. After a resume, only the new pane counts.
    let agentID = try #require(team.agentID(pane))
    team.endAgent(in: pane)
    #expect(try store.coordinatorQuestions(at: pane) == .init(count: 1, row: .goesAway))
    let current = try team.resumeOutside(agentID)
    #expect(try store.coordinatorQuestions(at: pane) == nil)
    #expect(try store.coordinatorQuestions(at: current) == .init(count: 1, row: .goesAway))
  }

  @Test func theTerminalReadsTheQuestionsOfItsPane() async throws {
    let (_, pane) = try await startCoordinator()
    _ = try await askPerson(from: pane)
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(), agentDispatchStore: AgentDispatchStore(coordination: store),
      skipsSurfaceCreationForTesting: true)
    let state = manager.state(for: team.worktrees[0])
    #expect(state.coordinatorQuestions(pane) == .init(count: 1, row: .goesAway))
    #expect(state.coordinatorQuestions(UUID()) == nil)
  }

  /// The agent ends first, and then the person closes the pane.
  @Test func theQuestionOfAHandStartedCoordinatorGoesAwayWithItsPane() async throws {
    let pane = try team.openAgent("outsider")
    _ = try await startMission(from: pane)
    let question = try await askPerson(from: pane)
    #expect(try store.coordinatorQuestions(at: pane) == .init(count: 1, row: .stays))
    try setMissions(.closed)
    // It has no row now, so the confirmation of the close must not name one.
    #expect(try store.coordinatorQuestions(at: pane) == .init(count: 1, row: .notListed))
    team.endAgent(in: pane)
    #expect(try store.needsYou().map(\.id) == [question])
    team.close(pane)
    #expect(try store.needsYou().isEmpty)
    let events = try store.database.run("SELECT kind FROM events WHERE record_id = ? ORDER BY sequence", [question])
    #expect(events.last?.first == "question.asker_pane_closed")
    _ = try team.resumeOutside("outsider")
    #expect(try store.needsYou().map(\.id) == [question])
    #expect(await answer(question) == nil)
  }

  @Test func aRemovedCoordinatorCannotAsk() async throws {
    let (id, pane) = try await startCoordinator()
    let agentID = try #require(team.agentID(pane))
    try #require(team.coordinators).remove(id)
    let resumed = try team.resumeOutside(agentID)
    let refused = await team.run(.message(.init(kind: .question, text: "Blue or red?")), from: resumed)
    #expect(refused.error?.message == MissionReportFailure.removedCoordinator.commandError.message)
    #expect(try store.needsYou().isEmpty)
  }

  @Test func aQuestionSurvivesARestart() async throws {
    let (id, pane) = try await startCoordinator()
    _ = try await startMission(from: pane)
    let question = try await askPerson(from: pane)
    try team.restart()
    #expect(try store.needsYou().map(\.id) == [question] && store.needsYou().first?.coordinatorID == id)
    #expect(await answer(question) == nil)
    #expect(try store.needsYou().isEmpty)
  }
}
