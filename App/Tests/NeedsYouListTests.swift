import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The answers that the person gives in the app (docs-ai 103.032).
@MainActor
struct NeedsYouListTests {
  private struct Team {
    let fixture: MissionTeamFixture
    let mission: String
    let lead: UUID
    let list: NeedsYouList
  }

  private final class Changes {
    var items: [[NeedsYouItem]] = []
    var new: [[String]] = []
  }

  private func makeTeam() async throws -> Team {
    let fixture = try MissionTeamFixture()
    let started = try await fixture.start(from: fixture.person)
    let lead = try fixture.pane(of: "lead", in: started.mission.id)
    return Team(fixture: fixture, mission: started.mission.id, lead: lead, list: makeList(fixture))
  }

  private func makeList(_ fixture: MissionTeamFixture) -> NeedsYouList {
    let list = NeedsYouList(store: fixture.store)
    list.decide = { [unowned fixture] in await fixture.taskHandler?.decideInApp($0, about: $1) ?? nil }
    return list
  }

  private func ask(_ kind: MissionQuestionKind, _ team: Team, id: String, text: String = "Which one?") throws {
    _ = try team.fixture.store.reportQuestion(
      id: id, kind: kind, from: (team.lead, "lead"), taskID: nil, text: text)
  }

  private func answer(_ answer: NeedsYouAnswer, _ text: String = "", _ team: Team) async throws -> NeedsYouFailure? {
    let item = try #require(team.list.items.first)
    return await team.list.answer(try #require(NeedsYouDecision(answer, to: item, text: text)))
  }

  private func leadWait(_ team: Team) throws -> MissionSummary.Reason? {
    let mission = try #require(try team.fixture.store.mission(id: team.mission))
    return try team.fixture.store.missionFacts(of: mission, needsYou: []).wait(of: .lead)
  }

  @Test func aCommitBringsTheNewItemsOnce() async throws {
    let team = try await makeTeam()
    try ask(.judgment, team, id: "old")
    let changes = Changes()
    team.list.changed = { items, new in
      changes.items.append(items)
      changes.new.append(new.map(\.id))
    }
    team.list.start()
    try ask(.approval, team, id: "q")
    for _ in 0..<20 where changes.items.count < 2 { await Task.yield() }
    _ = try team.fixture.store.reportProgress(from: (team.lead, "lead"), text: "Half")
    for _ in 0..<20 { await Task.yield() }
    // The first read shows the item of the last launch, and it is not new. Progress is no item.
    #expect(changes.items.map { $0.map(\.id) } == [["old"], ["old", "q"]])
    #expect(changes.new == [[], ["q"]])
  }

  @Test func aReplyReachesTheAgentThatAsked() async throws {
    let team = try await makeTeam()
    try ask(.judgment, team, id: "q")
    team.list.refresh()
    #expect(team.list.items.first?.answers == [.reply])
    #expect(team.list.items.first?.missionName == (try team.fixture.store.mission(id: team.mission)?.name))
    #expect(try await answer(.reply, " Blue\n", team) == nil)
    let reply = try #require(try team.fixture.store.unreadInbox(for: "lead").first { $0.kind == .reply })
    #expect(reply.sender == "person" && reply.senderAgentID == nil)
    #expect(try team.fixture.store.readInbox(id: reply.id, for: "lead")?.body == "Blue")
    team.list.refresh()
    #expect(team.list.items.isEmpty)
  }

  @Test(arguments: [(NeedsYouAnswer.approve, "Approved.\nOnly today"), (.decline, "Not approved.\nOnly today")])
  func anApprovalSaysWhatThePersonDecided(decision: NeedsYouAnswer, text: String) async throws {
    let team = try await makeTeam()
    try ask(.approval, team, id: "q")
    team.list.refresh()
    #expect(try await answer(decision, "Only today", team) == nil)
    let reply = try #require(try team.fixture.store.unreadInbox(for: "lead").first { $0.kind == .reply })
    #expect(try team.fixture.store.readInbox(id: reply.id, for: "lead")?.body == text)
  }

  /// A late text is a message for the CLI. But the person decided about something that the list no longer has.
  @Test func anApprovalOfAQuestionThatEndedSendsNothing() async throws {
    let team = try await makeTeam()
    try ask(.approval, team, id: "q")
    team.list.refresh()
    _ = try team.fixture.store.withdrawQuestion(id: "q", by: "lead")
    #expect(try await answer(.approve, "", team) == .changed)
    #expect(try team.fixture.store.unreadInbox(for: "lead").isEmpty)
  }

  /// The limits of `prowl message` and of `prowl task return`.
  @Test func aTextThatTheAgentCannotGetIsRefused() async throws {
    let team = try await makeTeam()
    try ask(.judgment, team, id: "q")
    team.list.refresh()
    for text in [String(repeating: "a", count: MessageInput.maximumCharacterCount + 1), "\u{1B}[2J"] {
      #expect(try await answer(.reply, text, team) == .invalidText)
    }
    // The refused answers did not end the question.
    #expect(try await answer(.reply, "Blue", team) == nil)
    for item in try team.fixture.store.unreadInbox(for: "lead") {
      _ = try team.fixture.store.readInbox(id: item.id, for: "lead")
    }
    let brief = try await team.fixture.report("Shipped", from: team.lead).task
    team.list.refresh()
    #expect(try await answer(.return, String(repeating: "a", count: 32769), team) == .invalidText)
    #expect(try team.fixture.store.dispatch(id: brief)?.binding?.task?.assignment == 1)
  }

  @Test func aResultGoesBackAndThenEndsTheMission() async throws {
    let team = try await makeTeam()
    let changes = Changes()
    team.list.refresh()
    team.list.changed = { changes.new.append($1.map(\.version)) }
    let brief = try await team.fixture.report("Shipped", from: team.lead).task
    team.list.refresh()
    #expect(team.list.items.first?.answers == [.return, .accept])
    #expect(try await answer(.return, "Add a test", team) == nil)
    team.list.refresh()
    #expect(team.list.items.isEmpty)
    // The line of the new assignment is in the pane of the lead.
    #expect(team.fixture.typed.last?.pane == team.lead && team.fixture.typed.last?.line.contains(brief) == true)
    _ = try await team.fixture.report("Shipped again", from: team.lead)
    team.list.refresh()
    // Each submission is a new item for the person.
    #expect(changes.new == [["\(brief).1.1"], [], ["\(brief).2.2"]])
    #expect(try await answer(.accept, "", team) == nil)
    #expect(try team.fixture.store.mission(id: team.mission)?.state == .completed)
  }

  @Test func anAnswerToAnOldVersionChangesNothing() async throws {
    let team = try await makeTeam()
    let brief = try await team.fixture.report("Shipped", from: team.lead).task
    team.list.refresh()
    try await team.fixture.decide(.return, brief, assignment: 1, submission: 1, from: team.fixture.person)
    _ = try await team.fixture.report("Shipped again", from: team.lead)
    #expect(try await answer(.accept, "", team) == .changed)
    #expect(try team.fixture.store.dispatch(id: brief)?.binding?.task?.decision == nil)
  }

  @Test func openWorkRefusesTheAccept() async throws {
    let team = try await makeTeam()
    let task = try await team.fixture.assignTask("dev", "Write it", from: team.lead)
    let forced = MissionReportInput(kind: .result, outcome: .succeeded, summary: "Shipped", force: true)
    #expect(await team.fixture.run(.report(forced), from: team.lead).ok)
    team.list.refresh()
    guard case .openWork(let items) = try await answer(.accept, "", team) else {
      Issue.record("The accept must name the open work.")
      return
    }
    #expect(items.count == 1 && items[0].contains(task))
  }

  /// A task whose last result the lead does not accept after the limit, so the person got a question.
  private func reachReturnLimit(
    _ team: Team, hasGate: Bool = false, review: GateEvidence? = nil, beforeTheQuestion: () throws -> Void = {}
  ) async throws -> (task: String, dev: UUID) {
    let store = team.fixture.store
    if hasGate {
      try store.database.run(
        """
        UPDATE missions SET body = json_set(body, '$.submitGates', json_object('dev', ?))
        WHERE id = ?
        """, [review == nil ? "stub-review" : MissionStartInput.reviewLoop, team.mission])
    }
    let task = try await team.fixture.assignTask("dev", "Write it", from: team.lead)
    let dev = try team.fixture.pane(of: "dev-1", in: team.mission)
    for number in 1...3 {
      let done = TaskInput(action: .done, id: task, assignment: number, summary: "Try \(number)")
      #expect(await team.fixture.run(done, from: dev).ok)
      let gate = try store.latestGate(task, submission: number)
      #expect((gate != nil) == hasGate)
      if let gate { try store.finishGate(gate, outcome: .completed, evidence: review?.encoded() ?? "") }
      if number == 3 { try beforeTheQuestion() }
      try await team.fixture.decide(
        .return, task, assignment: number, submission: number, attempt: gate?.attempt, from: team.lead)
    }
    team.list.refresh()
    return (task, dev)
  }

  /// The person is asked when the giver has no other party above it.
  @Test func thePersonDecidesAboutATaskAtTheReturnLimit() async throws {
    let team = try await makeTeam()
    let (task, dev) = try await reachReturnLimit(team)
    let item = try #require(team.list.items.first)
    #expect(item.kind == .question(.returnLimit) && item.answers == [.cancel, .return, .accept])
    #expect(try await answer(.return, "One more time", team) == nil)
    #expect(try team.fixture.store.dispatch(id: task)?.binding?.task?.assignment == 4)
    #expect(team.fixture.typed.last?.pane == dev)
    team.list.refresh()
    #expect(team.list.items.isEmpty)
  }

  /// The version of the task is the same in both questions, so only the ID of the question tells them apart.
  @Test(arguments: [NeedsYouAnswer.cancel, .return, .accept])
  func anAnswerToAWithdrawnQuestionDoesNotDecideTheNextOne(decision: NeedsYouAnswer) async throws {
    let team = try await makeTeam()
    let store = team.fixture.store
    let (task, _) = try await reachReturnLimit(team)
    let old = try #require(team.list.items.first)
    let before = try store.dispatch(id: task)
    _ = try store.withdrawQuestion(id: old.id, by: "lead")
    try await team.fixture.decide(.return, task, assignment: 3, submission: 3, from: team.lead)
    let new = try #require(try store.needsYou().first)
    #expect(new.id != old.id && new.task == old.task)

    // The list still shows the first question.
    #expect(try await answer(decision, "Stop", team) == .changed)
    #expect(try store.question(id: new.id).state == .open)
    #expect(try store.dispatch(id: task) == before)
    team.list.refresh()
    #expect(try await answer(decision, "Stop", team) == nil)
    #expect(try store.needsYou().isEmpty)
  }

  @Test(arguments: [NeedsYouAnswer.cancel, .return, .accept])
  func anAnswerNamesTheGateAttemptThatThePersonSaw(decision: NeedsYouAnswer) async throws {
    let team = try await makeTeam()
    let store = team.fixture.store
    let (task, _) = try await reachReturnLimit(team, hasGate: true)
    let changes = Changes()
    team.list.changed = { changes.new.append($1.map(\.version)) }
    let old = try #require(team.list.items.first)
    let oldAnswer = try #require(NeedsYouDecision(decision, to: old, text: "Stop"))
    let retry = TaskInput(action: .gate, id: task, assignment: 3, submission: 3, gate: .retry, attempt: 1)
    #expect(try leadWait(team) == .returnLimit(.init(id: task, holder: .member("dev-1")), receiver: .person))
    #expect(await team.fixture.run(retry, from: team.lead).ok)

    // Nobody can decide while the gate checks the submission again.
    let gate = try #require(try store.latestGate(task))
    #expect(try leadWait(team) == .gatePending(gate.workflow))
    #expect(await team.list.answer(oldAnswer) == .changed)
    team.list.refresh()
    #expect(team.list.items.isEmpty)
    #expect(try store.needsYouWithoutText(in: team.mission).isEmpty)

    // The answer must not go to the attempt that the person did not see.
    try store.finishGate(gate, outcome: .completed)
    #expect(try leadWait(team) == .returnLimit(.init(id: task, holder: .member("dev-1")), receiver: .person))
    let before = try store.dispatch(id: task)
    #expect(await team.list.answer(oldAnswer) == .changed)
    #expect(try store.dispatch(id: task) == before)
    team.list.refresh()
    team.list.refresh()
    let new = try #require(team.list.items.first)
    #expect(new.id == old.id && new.version != old.version)
    #expect(changes.new == [[], [new.version]])
    #expect(try await answer(decision, "Stop", team) == nil)
    #expect(try store.needsYou().isEmpty)
  }

  @Test func aRetryHidesOnlyTheQuestionAboutItsTask() async throws {
    let team = try await makeTeam()
    let (task, _) = try await reachReturnLimit(team, hasGate: true)
    try ask(.judgment, team, id: "other")
    let retry = TaskInput(action: .gate, id: task, assignment: 3, submission: 3, gate: .retry, attempt: 1)
    #expect(await team.fixture.run(retry, from: team.lead).ok)
    #expect(try team.fixture.store.needsYouWithoutText(in: team.mission).map(\.id) == ["other"])
    #expect(try leadWait(team) == .answer(asker: .lead, receiver: .person))
  }

  /// The person can also decide about the first attempt.
  @Test(arguments: [NeedsYouAnswer.cancel, .return, .accept])
  func thePersonDecidesAboutATaskWithAGate(decision: NeedsYouAnswer) async throws {
    let team = try await makeTeam()
    _ = try await reachReturnLimit(team, hasGate: true)
    #expect(try await answer(decision, "Stop", team) == nil)
    #expect(try team.fixture.store.needsYou().isEmpty)
  }

  @Test(arguments: ["clean", "not clean"], ["A", "B"])
  func acceptingInTheBellChecksTheCurrentVersionAndKeepsTheReason(verdict: String, head: String) async throws {
    let team = try await makeTeam()
    let store = team.fixture.store
    let reviewed = TaskFacts(head: "A", changedFiles: 0)
    let review = GateEvidence(
      state: ["outcome": .string(verdict)], summary: "Reviewed.", review: reviewed, end: reviewed)
    let (task, _) = try await reachReturnLimit(team, hasGate: true, review: review)
    team.fixture.currentFacts = TaskFacts(head: head, changedFiles: 0)
    let refusal = try await answer(.accept, "  ", team)
    let needsReason = head != "A" || verdict != "clean"
    if needsReason {
      #expect(refusal == .gateReason(head == "A" ? .notClean : nil))
      #expect(try store.needsYou().count == 1)
      #expect(try store.dispatch(id: task)?.binding?.task?.gateAcceptance == nil)
      #expect(try await answer(.accept, " Checked by hand ", team) == nil)
    } else {
      #expect(refusal == nil)
    }
    let decision = try #require(try store.dispatch(id: task)?.binding?.task?.gateAcceptance)
    #expect(decision.reason == (needsReason ? "Checked by hand" : nil))
    #expect(decision.actor == TaskParty.person.stored)
    #expect(decision.facts == team.fixture.currentFacts)
    #expect(try store.needsYou().isEmpty)
  }

  // MARK: - A pause

  private enum Pause: CaseIterable { case none, all, mission, both }

  /// The person sees the item during the pause, and gets one reminder after it.
  @Test(arguments: Pause.allCases, [true, false])
  private func aPauseHoldsOnlyTheReminder(pause: Pause, isResult: Bool) async throws {
    let team = try await makeTeam()
    let store = team.fixture.store
    team.list.refresh()
    var new: [String] = []
    team.list.changed = { new += $1.map(\.version) }
    if pause == .all || pause == .both { try store.setPaused(true) }
    if pause == .mission || pause == .both { try store.setPaused(true, missionID: team.mission) }
    if isResult {
      _ = try await team.fixture.report("Shipped", from: team.lead)
    } else {
      try ask(.judgment, team, id: "q")
    }
    team.list.refresh()
    let item = try #require(team.list.items.first)
    #expect(new == (pause == .none ? [item.version] : []))

    try store.setPaused(false)
    team.list.refresh()
    #expect(new.isEmpty == (pause == .mission || pause == .both))
    try store.setPaused(false, missionID: team.mission)
    for _ in 1...2 { team.list.refresh() }
    #expect(new == [item.version])
  }

  @Test func anItemThatThePersonSettledDuringThePauseMakesNoReminder() async throws {
    let team = try await makeTeam()
    team.list.refresh()
    var new: [String] = []
    team.list.changed = { new += $1.map(\.version) }
    try team.fixture.store.setPaused(true)
    _ = try await team.fixture.report("Shipped", from: team.lead)
    team.list.refresh()
    #expect(try await answer(.accept, "", team) == nil)
    try team.fixture.store.setPaused(false)
    team.list.refresh()
    #expect(new.isEmpty && team.list.items.isEmpty)
  }

  @Test func onlyTheLastGateAttemptMakesAReminderAfterThePause() async throws {
    let team = try await makeTeam()
    let store = team.fixture.store
    team.list.refresh()
    var new: [String] = []
    team.list.changed = { new += $1.map(\.version) }
    let (task, _) = try await reachReturnLimit(team, hasGate: true) {
      try store.setPaused(true, missionID: team.mission)
    }
    let old = try #require(team.list.items.first)
    let retry = TaskInput(action: .gate, id: task, assignment: 3, submission: 3, gate: .retry, attempt: 1)
    #expect(await team.fixture.run(retry, from: team.lead).ok)
    try store.finishGate(try #require(try store.latestGate(task)), outcome: .completed)
    try store.setPaused(false, missionID: team.mission)
    for _ in 1...2 { team.list.refresh() }
    let item = try #require(team.list.items.first)
    #expect(item.version != old.version && new == [item.version])
  }

  // MARK: - A Mission that stopped

  private func notices(_ team: Team) -> () -> [MissionNotice] {
    let store = team.fixture.store
    let received = Received()
    store.offerQuestion = { received.notices.append($0) }
    return { received.notices.compactMap { try? store.missionNotice($0) } }
  }

  private final class Received { var notices: [TaskNotice] = [] }

  private func makeStoppedTeam(brief: String? = "Ship it") async throws -> (team: Team, name: String) {
    let fixture = try MissionTeamFixture()
    let started = try await fixture.start(from: fixture.person, brief: brief)
    let team = Team(
      fixture: fixture, mission: started.mission.id, lead: try fixture.pane(of: "lead", in: started.mission.id),
      list: makeList(fixture))
    return (team, try #require(try fixture.store.mission(id: team.mission)?.name))
  }

  private enum Work: CaseIterable { case none, brief, result, accepted }

  /// A Mission without its lead stands still, also when no task is open. A result has its own item.
  @Test(arguments: Work.allCases)
  private func thePersonLearnsOnceThatTheLeadIsGone(work: Work) async throws {
    let (team, name) = try await makeStoppedTeam(brief: work == .none ? nil : "Ship it")
    if work == .result || work == .accepted {
      _ = try await team.fixture.report("Shipped", from: team.lead)
    }
    if work == .accepted {
      team.list.refresh()
      #expect(try await answer(.accept, "", team) == nil)
    }
    let received = notices(team)
    var new: [NeedsYouItem] = []
    team.list.refresh()
    team.list.changed = { new += $1 }
    team.fixture.endAgent(in: team.lead)
    team.list.refresh()
    team.fixture.close(team.lead)
    team.list.refresh()
    let isStopped = work == .none || work == .brief
    #expect(received().isEmpty && new.map(\.title) == (isStopped ? ["The lead of \(name) is gone"] : []))
    #expect(team.list.items.contains { $0.id == team.mission } == isStopped)
    #expect(team.list.items.count == (work == .accepted ? 0 : 1))
  }

  /// The Needs You list shows the lead that is gone, so the notice must not stay in the queue.
  @Test func aNoticeThatThePersonGotIsDelivered() async throws {
    let (team, _) = try await makeStoppedTeam()
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(), agentDispatchStore: team.fixture.dispatches, skipsSurfaceCreationForTesting: true)
    let events = manager.eventStream()
    team.fixture.close(team.lead)
    // A new stream ends the first one.
    _ = manager.eventStream()
    var notices: [MissionNotice] = []
    for await case .missionNotice(let notice) in events { notices.append(notice) }
    #expect(notices.isEmpty)
    let states = try team.fixture.store.database.run(
      "SELECT json_extract(header, '$.state') FROM inbox_items WHERE agent_id = ?", [CoordinationStore.personID])
    #expect(states == [["delivered"]])
  }

  /// A stop with an error and a stop without a result are the same for the person.
  @Test(arguments: [
    [AgentTurnEnd.finished, .finished, .finished, .finished], [.finished, .failed, .finished, .failed],
    [.failed, .finished, .finished, .failed], [.failed, .failed],
  ])
  func thePersonLearnsOnceThatTheLeadStopped(ends: [AgentTurnEnd]) async throws {
    let (team, name) = try await makeStoppedTeam()
    let store = team.fixture.store
    let received = notices(team)
    for end in ends {
      try store.turnEnded(for: "lead", end)
      for item in try store.unreadInbox(for: "lead") { _ = try store.readInbox(id: item.id, for: "lead") }
    }
    #expect(received() == [.init(kind: .noResult, missionName: name, agentID: "lead")])
  }

  /// Each result without a decision makes its own report about the same brief.
  @Test func thePersonLearnsOnceAboutTheResultsThatTheLeadLeaves() async throws {
    let (team, name) = try await makeStoppedTeam()
    let store = team.fixture.store
    var tasks: [String] = []
    for _ in 1...3 { tasks.append(try await team.fixture.assignTask("dev", "Write it", from: team.lead)) }
    func submit(_ index: Int) async throws {
      let done = TaskInput(action: .done, id: tasks[index], assignment: 1, summary: "Done")
      let dev = try #require(try store.dispatch(id: tasks[index])?.binding?.surfaceID)
      #expect(await team.fixture.run(done, from: dev).ok)
    }
    func leadStops() throws {
      for _ in 1...3 {
        for item in try store.unreadInbox(for: "lead") { _ = try store.readInbox(id: item.id, for: "lead") }
        try store.turnEnded(for: "lead")
      }
    }
    let received = notices(team)
    let notice = MissionNotice(kind: .noResult, missionName: name, agentID: "lead")
    func count() -> Int { received().count { $0 == notice } }

    // The last task is open, so the brief itself makes no report.
    try await submit(0)
    try await submit(1)
    try leadStops()
    #expect(count() == 1)
    // The lead gave more work and stops again. This is a new fact.
    tasks.append(try await team.fixture.assignTask("dev", "Test it", from: team.lead))
    try await submit(3)
    try leadStops()
    #expect(count() == 2)
    #expect(try store.obligations(of: "lead", hasBackgroundWork: false).count { $0.progress?.isReported == true } == 3)
  }
}
