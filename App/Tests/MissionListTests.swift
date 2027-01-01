import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The Missions that the sidebar gets (docs-ai 103.036).
@MainActor
struct MissionListTests {
  private struct Team {
    let fixture: MissionTeamFixture
    let mission: String
    let lead: UUID
    let list: MissionList
    let changes: Changes
    let clock: TestClock<Duration>

    var row: MissionRow? { changes.rows.last?.first { $0.id == mission } }
  }

  private final class Changes {
    var rows: [[MissionRow]] = []
  }

  private func makeTeam(
    from pane: UUID? = nil, brief: String? = "Ship it", _ fixture: MissionTeamFixture
  ) async throws -> Team {
    fixture.store.memberActivity = { [weak fixture] in
      fixture.map { [pane = $0] in $0.queue.activity(in: pane.uuidString, at: $0.now) } ?? .init()
    }
    let mission = try await fixture.start(from: pane ?? fixture.person, brief: brief).mission.id
    let clock = TestClock()
    let list = MissionList(store: fixture.store, clock: clock)
    list.pane = { [weak fixture] in
      fixture?.openPanes.contains($0) == true
        ? AgentPane(worktreeID: "/w", tabID: TerminalTabID(rawValue: $0), surfaceID: $0) : nil
    }
    list.timeToLaunchEnd = { [weak fixture] in fixture.flatMap { $0.queue.timeToLaunchEnd(at: $0.now) } }
    fixture.queue.activityChanged = { [weak list] in list?.schedule() }
    let changes = Changes()
    list.changed = { changes.rows.append($0) }
    return Team(
      fixture: fixture, mission: mission, lead: try fixture.pane(of: "lead", in: mission), list: list,
      changes: changes, clock: clock)
  }

  /// A change is read in a later turn of the main actor.
  private func settle(until condition: () -> Bool = { false }) async {
    for _ in 0..<50 where !condition() { await Task.yield() }
  }

  /// Without the switch the app does not call `start`.
  @Test func nothingIsReadBeforeTheStart() async throws {
    let team = try await makeTeam(MissionTeamFixture())
    _ = try await team.fixture.assign("dev", "Write it", from: team.lead)
    team.list.schedule()
    team.list.refresh()
    await settle()
    #expect(team.list.rows == nil && team.changes.rows.isEmpty)
  }

  @Test func theStartGivesTheListAlsoWhenItIsEmpty() throws {
    let fixture = try MissionTeamFixture()
    let list = MissionList(store: fixture.store)
    var count = 0
    list.changed = { _ in count += 1 }
    list.start()
    list.start()
    #expect(list.rows == [] && count == 1)
  }

  @Test func aRowHasTheTeamAndItsSummary() async throws {
    let team = try await makeTeam(MissionTeamFixture())
    team.list.start()
    let mission = try #require(try team.fixture.store.mission(id: team.mission))
    let row = try #require(team.row)
    #expect(row.name == mission.name && row.worktreeID == mission.worktree.id && row.leadPane?.surfaceID == team.lead)
    #expect(row.summary == (try team.fixture.store.missionSummary(of: mission, needsYou: [])))
    #expect(row.agents.map(\.name) == ["lead"])
    #expect(row.agents[0].pane?.surfaceID == team.lead && row.agents[0].state == .starting)
    #expect(row.agents[0].profileID == mission.seats[0].profileID)
  }

  @Test func aCommitAndAChangeOfAnAgentBringNewRows() async throws {
    let team = try await makeTeam(MissionTeamFixture())
    team.list.start()
    let dev = try await team.fixture.assign("dev", "Write it", from: team.lead).target.pane.id
    await settle { team.row?.agents.count == 2 }
    #expect(team.row?.agents.map(\.name) == ["lead", "dev-1"])
    team.fixture.queue.targetChanged(dev, state: .working)
    await settle { team.row?.agents.last?.state == .working }
    #expect(team.row?.agents.map(\.state) == [.starting, .working])
    #expect(team.row?.summary.reason == .working([.member("dev-1")], accepted: 0, tasks: 1))
    // The same state again is no change.
    let count = team.changes.rows.count
    team.fixture.queue.targetChanged(dev, state: .working)
    await settle()
    #expect(team.changes.rows.count == count)
    team.fixture.close(try #require(UUID(uuidString: dev)))
    await settle { team.row?.agents.last?.state == .gone }
    #expect(team.row?.agents.last?.state == .gone && team.row?.agents.last?.pane == nil)
    #expect(team.row?.summary.attention == .problem)
  }

  @Test func aRowAgreesWithTheReasonAboutWhoStarts() async throws {
    let team = try await makeTeam(MissionTeamFixture())
    team.list.start()
    let dev = try await team.fixture.assign("dev", "Write it", from: team.lead)
    team.fixture.queue.targetChanged(dev.target.pane.id, state: .idle)
    await settle { team.row?.agents.count == 2 }
    #expect(team.row?.summary.reason == .starting([.lead, .member("dev-1")]))
    #expect(team.row?.agents.map(\.state) == [.starting, .starting])
    team.fixture.queue.targetChanged(dev.target.pane.id, state: .blocked)
    await settle { team.row?.agents.last?.state == .blocked }
    #expect(team.row?.agents.last?.state == .blocked && team.row?.summary.attention == .needsYou)
  }

  /// An agent with no task can rest from the start.
  @Test func aLeadWithNoTaskDoesNotStartForAMinute() async throws {
    let team = try await makeTeam(brief: nil, MissionTeamFixture())
    team.fixture.queue.targetChanged(team.lead.uuidString, state: .idle)
    team.list.start()
    #expect(team.row?.summary.reason == .noTask(.person) && team.row?.agents.map(\.state) == [.idle])
  }

  /// Nothing else reports that no agent came.
  @Test func theEndOfALaunchBringsNewRows() async throws {
    let team = try await makeTeam(MissionTeamFixture())
    team.list.start()
    #expect(team.row?.summary.reason == .starting([.lead]))
    await settle()
    team.fixture.now += HeldMessageQueue.launchGrace
    await team.clock.advance(by: .seconds(HeldMessageQueue.launchGrace))
    await settle { team.row?.summary.reason == .unseen(.lead) }
    #expect(team.row?.summary.reason == .unseen(.lead))
  }

  @Test func theRowHasTheFirstLineOfTheQuestionOnlyInItsHelp() async throws {
    let team = try await makeTeam(MissionTeamFixture())
    _ = try team.fixture.store.reportQuestion(
      id: "q", kind: .judgment, from: (team.lead, "lead"), taskID: nil, text: "\nWhich color?\nBlue or red")
    team.list.start()
    let row = try #require(team.row)
    #expect(row.question == "Which color?" && !row.summary.text.contains("Which color?"))
    #expect(row.help == row.summary.text + "\nWhich color?")
    #expect(row.summary.attention == .needsYou)
    // A file that is gone hides only the question.
    try team.fixture.removeBodies()
    team.list.refresh()
    #expect(team.row?.question == nil && team.row?.summary == row.summary)
  }

  @Test func theLookAtTheLeadOfACompletedMissionMakesItSeen() async throws {
    let fixture = try MissionTeamFixture()
    let root = try fixture.openAgent("root")
    let team = try await makeTeam(from: root, fixture)
    var viewed: UUID? = team.lead
    var looks = 0
    team.list.isViewed = {
      looks += 1
      return $0.surfaceID == viewed
    }
    team.list.start()
    let brief = try await fixture.report("Shipped", from: team.lead).task
    await settle()
    // The look at a Mission that is not completed is not a look at its end.
    #expect(looks == 0)
    // The settings window is in front, or the pane is out of the visible part of the canvas.
    viewed = root
    try await fixture.decide(.accept, brief, assignment: 1, submission: 1, from: root)
    await settle { team.row?.summary.attention == .completed }
    // An agent that asks for the state is no look of the person.
    _ = await fixture.run(.status(id: team.mission), from: root)
    await settle()
    await team.clock.advance(by: .seconds(5))
    #expect(looks > 1 && team.row?.summary.attention == .completed)
    #expect(try fixture.store.mission(id: team.mission)?.isSeen == false)
    // The pane comes back into view, and nothing else changes.
    viewed = team.lead
    await team.clock.advance(by: .seconds(1))
    await settle { team.row?.summary.isSeen == true }
    #expect(team.row?.summary.isSeen == true && team.row?.summary.attention == nil)
    let count = looks
    await team.clock.advance(by: .seconds(5))
    #expect(looks == count)
  }

  @Test func anAgentThatRestsShowsWhatItWaitsFor() async throws {
    let fixture = try MissionTeamFixture()
    let root = try fixture.openAgent("root")
    let team = try await makeTeam(from: root, fixture)
    team.list.start()
    let dev = try await fixture.assign("dev", "Write it", from: team.lead).target.pane.id
    func work(_ states: [AgentDisplayState]) async {
      for state in states {
        for pane in [team.lead.uuidString, dev, root.uuidString] { fixture.queue.targetChanged(pane, state: state) }
      }
      await settle()
    }
    await work([.working])
    #expect(team.row?.agents.map(\.wait) == [nil, nil])
    await work([.idle])
    // The next step of dev-1 is its own, so it stopped and does not wait.
    #expect(team.row?.agents.map(\.state) == [.waiting, .idle])
    #expect(team.row?.agents.map(\.wait) == ["The lead waits for the result of dev-1.", nil])
    #expect(
      team.row?.coordinator
        == .init(surfaceID: root, reason: "It waits for the result of the Mission “\(try #require(team.row).name)”."))
    #expect(
      team.changes.rows.last?.waits.keys.sorted { $0.uuidString < $1.uuidString }
        == [team.lead, root].sorted { $0.uuidString < $1.uuidString })
    #expect(team.list.panes[team.lead] == .agent && team.list.panes[root] == .coordinator)
    #expect(team.list.panes[fixture.person] == nil)
    // A pause holds the result.
    let mission = try #require(team.row)
    let paused = "It waits for the Mission “\(mission.name)”, which"
    try fixture.store.setPaused(true, missionID: mission.id)
    await settle { team.row?.coordinator?.reason == "\(paused) you paused." }
    #expect(team.row?.coordinator?.reason == "\(paused) you paused.")
    try fixture.store.setPaused(false, missionID: mission.id)
    for _ in 0..<MissionWakes.limit {
      try fixture.store.recordWake(in: mission.id, obligations: ["item"], at: .now)
    }
    await settle { team.row?.coordinator?.reason == "\(paused) Prowl paused automatically." }
    #expect(team.row?.coordinator?.reason == "\(paused) Prowl paused automatically.")
    try fixture.store.setPaused(false, missionID: mission.id)
    // A question to the coordinator needs it.
    _ = try fixture.store.reportQuestion(
      id: "q", kind: .judgment, from: (team.lead, "lead"), taskID: nil, text: "Which color?")
    await settle { team.row?.coordinator == nil }
    #expect(team.row?.coordinator == nil && team.list.panes[root] == nil)
    #expect(team.row?.agents.first?.wait?.contains("answer") == true)
  }

  /// The pane of the coordinator can have a different agent later.
  @Test func anAgentAfterTheCoordinatorDoesNotWait() async throws {
    let fixture = try MissionTeamFixture()
    let root = try fixture.openAgent("root")
    let team = try await makeTeam(from: root, fixture)
    team.list.start()
    #expect(team.row?.coordinator?.surfaceID == root)
    fixture.endAgent(in: root)
    fixture.store.locateInbox(agentID: "root", at: nil)
    fixture.store.locateInbox(agentID: "next", at: root)
    team.list.refresh()
    #expect(team.row != nil && team.row?.coordinator == nil && team.list.panes[root] == nil)
  }

  @Test func aCoordinatorThatOneMissionNeedsDoesNotWaitForADifferentOne() async throws {
    let fixture = try MissionTeamFixture()
    let root = try fixture.openAgent("root")
    let team = try await makeTeam(from: root, fixture)
    let second = try await fixture.start(
      from: root, place: .new(.init(repository: "repo")), brief: "Test it"
    ).mission.id
    team.list.start()
    #expect(team.list.rows?.compactMap(\.coordinator?.surfaceID) == [root, root])
    _ = try fixture.store.reportQuestion(
      id: "q", kind: .judgment, from: (try fixture.pane(of: "lead", in: second), "lead"), taskID: nil, text: "Which?")
    team.list.refresh()
    #expect(team.list.rows?.count == 2 && team.list.rows?.compactMap(\.coordinator) == [])
    #expect(team.list.panes[root] == nil)
  }

  /// The pane decides if the person needs a reminder.
  @Test func eachReadReportsThePromptsOfNow() async throws {
    let fixture = try MissionTeamFixture()
    let root = try fixture.openAgent("root")
    let team = try await makeTeam(from: root, fixture)
    var reported: [MissionPrompt] = []
    team.list.prompted = { reported.append($1) }
    team.list.start()
    func show(_ state: AgentDisplayState, in pane: UUID) async -> [MissionPrompt] {
      fixture.queue.targetChanged(pane.uuidString, state: state)
      await settle()
      reported = []
      team.list.refresh()
      #expect(Set(reported.map(\.surfaceID)) == team.list.prompts)
      return reported
    }
    let lead = MissionPrompt(surfaceID: team.lead, agent: "lead")
    let coordinator = MissionPrompt(surfaceID: root, agent: nil)
    #expect(await show(.blocked, in: team.lead) == [lead])
    #expect(await show(.blocked, in: root) == [lead, coordinator])
    #expect(await show(.working, in: team.lead) == [coordinator])
  }

  /// The answer and the next prompt can come before the list reads the Missions again.
  @Test func aPromptSoonAfterAnAnswerIsReported() async throws {
    let fixture = try MissionTeamFixture()
    let team = try await makeTeam(fixture)
    var prompts = 0
    team.list.prompted = { _, _ in prompts += 1 }
    team.list.start()
    fixture.queue.targetChanged(team.lead.uuidString, state: .blocked)
    await settle()
    let count = prompts
    fixture.queue.targetChanged(team.lead.uuidString, state: .working)
    fixture.queue.targetChanged(team.lead.uuidString, state: .blocked)
    await settle()
    #expect(count > 0 && prompts > count)
  }

  @Test func aRunOfAMemberBelongsToItsMissionWhileItIsOpen() async throws {
    let team = try await makeTeam(MissionTeamFixture())
    let role = UUID()
    let launch = try #require(
      try team.fixture.store.reserve(
        MissionWorkflowPane(runID: UUID(), role: "reviewer"), startedBy: .init(surfaceID: team.lead, agentID: nil)))
    try team.fixture.store.bind(launch, to: role, agentID: nil)
    func isMember(_ pane: UUID) -> Bool { team.list.hasMember(.init(surfaceID: pane, agentID: nil)) }
    #expect(!isMember(team.lead))
    team.list.start()
    #expect(isMember(team.lead) && isMember(role) && !isMember(team.fixture.person))
    try team.fixture.store.database.run("UPDATE missions SET state = 'closed' WHERE id = ?", [team.mission])
    team.list.refresh()
    #expect(!isMember(team.lead))
  }

  /// Two runs can have a role with one name, which can also be the name of a member.
  @Test func theReasonKeepsThePaneOfItsRole() async throws {
    let team = try await makeTeam(MissionTeamFixture())
    let store = team.fixture.store
    let (first, second) = (UUID(), UUID())
    for pane in [first, second] {
      let run = UUID()
      try store.saveWorkflowRun(
        .init(
          id: run, name: "Pair", worktreeID: "wt", root: "/w",
          status: .init(state: "running", step: nil, dependent: nil, attention: nil), startedAt: .now, updatedAt: .now,
          finishedAt: nil, directory: "pair", sourcePaneID: team.lead, participants: [:], sessions: [:]))
      let launch = try #require(
        try store.reserve(
          MissionWorkflowPane(runID: run, role: "lead"), startedBy: .init(surfaceID: team.lead, agentID: "lead")))
      try store.bind(launch, to: pane, agentID: nil)
    }
    var open: Set<UUID> = [team.lead, first, second]
    team.list.pane = {
      open.contains($0) ? AgentPane(worktreeID: "/w", tabID: TerminalTabID(rawValue: $0), surfaceID: $0) : nil
    }
    team.list.start()
    for activity in [MemberActivity(failed: true), .init(isBlocked: true), .init(launch: .unseen)] {
      for pane in [first, second] {
        open = [team.lead, first, second]
        store.memberActivity = { $0 == pane ? activity : .init() }
        team.list.refresh()
        #expect(team.row?.reasonPane?.surfaceID == pane)
        open.remove(pane)
        team.list.refresh()
        #expect(team.row != nil && team.row?.reasonPane == nil)
      }
    }
  }

  /// The pane of a role can stay open after its run.
  @Test func aRoleStartsOnlyWhileItsRunIsOpen() async throws {
    let team = try await makeTeam(MissionTeamFixture())
    let (store, run, reviewer) = (team.fixture.store, UUID(), UUID())
    func save(_ state: String, finished: Date? = nil) throws {
      try store.saveWorkflowRun(
        .init(
          id: run, name: "Pair", worktreeID: "wt", root: "/w",
          status: .init(state: state, step: nil, dependent: nil, attention: nil), startedAt: .now, updatedAt: .now,
          finishedAt: finished, directory: "pair", sourcePaneID: team.lead, participants: [:], sessions: [:]))
    }
    try save("running")
    let launch = try #require(
      try store.reserve(
        MissionWorkflowPane(runID: run, role: "reviewer"), startedBy: .init(surfaceID: team.lead, agentID: "lead")))
    try store.bind(launch, to: reviewer, agentID: nil)
    team.list.pane = { AgentPane(worktreeID: "/w", tabID: TerminalTabID(rawValue: $0), surfaceID: $0) }
    team.list.start()
    func state(_ activity: MemberActivity) -> MissionRowAgent.State? {
      store.memberActivity = { $0 == reviewer ? activity : .init() }
      team.list.refresh()
      return team.row?.agents.first { $0.name == "reviewer" }?.state
    }
    #expect(state(.init(launch: .opening)) == .starting && state(.init(launch: .ready)) == .starting)
    try save("completed", finished: .now)
    for isDeleted in [false, true] {
      if isDeleted { try store.deleteWorkflowRuns([run]) }
      #expect(state(.init(launch: .opening)) == .idle && state(.init(launch: .ready)) == .idle)
      #expect(state(.init(isWorking: true)) == .working)
    }
  }

  @Test func aDismissedMemberHasNoRow() async throws {
    let team = try await makeTeam(MissionTeamFixture())
    team.list.start()
    let task = try await team.fixture.assignTask("dev", "Write it", from: team.lead)
    await settle { team.row?.agents.count == 2 }
    let input = MissionDismissInput(member: "dev-1", force: true)
    _ = try await team.fixture.run(.dismiss(input), from: team.lead).get(MissionDismissPayload.self)
    await settle { team.row?.agents.count == 1 }
    #expect(team.row?.agents.map(\.name) == ["lead"])
    #expect(team.row?.summary.attention != .problem, "\(task)")
  }

  @Test func aClosedMissionHasNoRow() async throws {
    let team = try await makeTeam(MissionTeamFixture())
    try team.fixture.store.database.run("UPDATE missions SET state = 'closed' WHERE id = ?", [team.mission])
    team.list.start()
    #expect(team.list.rows == [])
  }

  @Test(arguments: [
    ("One\nTwo", "One"), ("\n  \r\n\tOne  ", "One"), ("One\u{2028}Two", "One"), ("a\tb", "a b"),
    ("\u{1B}[31mRed\u{7}", "[31mRed"), ("a\u{202E}b\u{200B}c", "abc"), (" \n\u{7}\n", nil), ("", nil),
  ])
  func aQuestionGivesOneCleanLine(text: String, line: String?) {
    #expect(MissionRow.firstLine(of: text) == line)
  }

  @Test func aLongQuestionIsCut() {
    let limit = MissionRow.questionLimit
    let text = String(repeating: "喵", count: limit)
    #expect(MissionRow.firstLine(of: text) == text)
    #expect(MissionRow.firstLine(of: text + "喵") == text.dropLast() + "…")
  }

  // MARK: - The Missions page (docs-ai 103.045)

  @Test func aRowHasTheTimeOfTheLastEventOfItsMission() async throws {
    let fixture = try MissionTeamFixture()
    let team = try await makeTeam(fixture)
    let other = try await fixture.start(from: fixture.person, place: .new(.init(repository: "repo"))).mission.id
    team.list.start()
    func order() -> [String] { MissionPage(missions: team.list.rows ?? []).groups.map(\.id) }
    func time() -> MissionLastEvent? { team.list.rows?.first { $0.id == team.mission }?.lastEvent }
    #expect(order() == [other, team.mission])
    let start = try #require(time())
    // A turn is no event.
    fixture.queue.targetChanged(team.lead.uuidString, state: .working)
    team.list.refresh()
    #expect(time() == start && team.list.rows?.first { $0.id == team.mission }?.isLeadWorking == true)
    let dev = try await fixture.assign("dev", "Write it", from: team.lead).target.pane.id
    team.list.refresh()
    let assign = try #require(time())
    #expect(assign.sequence > start.sequence && order() == [team.mission, other])
    _ = try fixture.store.reportQuestion(
      id: "q", kind: .judgment, from: (try fixture.pane(of: "lead", in: other), "lead"), taskID: nil, text: "Which?")
    team.list.refresh()
    #expect(time() == assign && order() == [other, team.mission])
    // The event of a member belongs to its Mission.
    fixture.close(try #require(UUID(uuidString: dev)))
    team.list.refresh()
    #expect(try #require(time()).sequence > assign.sequence)
    #expect(try fixture.store.missionEvents(of: team.mission, after: 0, limit: 100).last?.sequence == time()?.sequence)
  }

  /// A question between two members names only its asker.
  @Test func aQuestionIsAnEventOfTheMissionOfItsAsker() async throws {
    let fixture = try MissionTeamFixture()
    let team = try await makeTeam(fixture)
    let dev = try await fixture.assign("dev", "Write it", from: team.lead).target.pane.id
    team.list.start()
    let before = try #require(team.list.rows?.first?.lastEvent)
    let pane = try #require(UUID(uuidString: dev))
    let (asker, receiver) = (try #require(fixture.agentID(pane)), try #require(fixture.agentID(team.lead)))
    let item = InboxItem(id: "q", kind: .question, sender: "dev-1", senderAgentID: asker, wake: true)
    _ = try fixture.store.openQuestion(item, from: asker, to: receiver, text: "Which color?")
    team.list.refresh()
    let asked = try #require(team.list.rows?.first?.lastEvent)
    #expect(asked.sequence > before.sequence)
    // Prowl repeats the question.
    _ = try fixture.store.remindQuestion("q") { _ in }
    team.list.refresh()
    #expect(team.list.rows?.first?.lastEvent == asked)
  }

  /// The first read after a start takes the whole log. The events of the quit itself are the same for all Missions.
  @Test func aRestartKeepsTheTimeAndTheOrder() async throws {
    let fixture = try MissionTeamFixture()
    let other: String
    let first: String
    let events: [MissionLastEvent?]
    // A list keeps the store, and the next start needs the store alone.
    do {
      let team = try await makeTeam(fixture)
      first = team.mission
      other = try await fixture.start(from: fixture.person, place: .new(.init(repository: "repo"))).mission.id
      _ = try await fixture.assign("dev", "Write it", from: team.lead)
      team.list.start()
      events = try #require(team.list.rows).map(\.lastEvent)
    }
    #expect(events.count == 2 && events.allSatisfy { $0 != nil })
    try fixture.restart()
    let list = MissionList(store: fixture.store)
    list.start()
    let rows = try #require(list.rows)
    #expect(rows.map(\.lastEvent) == events && rows.allSatisfy { $0.summary.reason == .interrupted })
    #expect(MissionPage(missions: rows).groups.map(\.id) == [first, other])
    // The next read takes only the new events, and a different Mission keeps its time.
    try fixture.store.setPaused(true, missionID: other)
    list.refresh()
    #expect(list.rows?.first { $0.id == first }?.lastEvent == events[0])
    // The pause is an event, so its Mission is the latest one now.
    #expect(MissionPage(missions: list.rows ?? []).groups.map(\.id) == [other, first])
    let (before, now) = (try #require(events[1]), try #require(list.rows?.first { $0.id == other }?.lastEvent))
    #expect(now.sequence > before.sequence)
  }

  /// The list can read the task before its delivery fails.
  @Test func aTaskThatDidNotReachItsMemberIsNoEvent() async throws {
    let fixture = try MissionTeamFixture()
    let team = try await makeTeam(fixture)
    _ = try await fixture.assign("dev", "Write it", from: team.lead)
    let other = try await fixture.start(from: fixture.person, place: .new(.init(repository: "repo"))).mission.id
    team.list.start()
    let before = try #require(team.list.rows).map(\.lastEvent)
    func order() -> [String] { MissionPage(missions: team.list.rows ?? []).groups.map(\.id) }
    #expect(order() == [other, team.mission])
    let task = try await fixture.assignTask("dev-1", "Test it", from: team.lead)
    team.list.refresh()
    #expect(order() == [team.mission, other])
    fixture.dispatches.cancelIssuance(dispatchID: task)
    team.list.refresh()
    #expect(order() == [other, team.mission] && team.list.rows?.map(\.lastEvent) == before)
    let next = MissionList(store: fixture.store)
    next.start()
    #expect(next.rows?.map(\.lastEvent) == before)
  }

  @Test func aCoordinatorOfTodayIsTheRootOfItsMissions() async throws {
    let fixture = try MissionTeamFixture()
    let root = try fixture.openAgent("root")
    let team = try await makeTeam(from: root, fixture)
    let second = try await fixture.start(from: root, place: .new(.init(repository: "repo")), brief: "Test it").mission
      .id
    team.list.start()
    let coordinator = try #require(team.list.coordinators.first)
    #expect(team.list.coordinators.count == 1 && coordinator.state == .waiting)
    #expect(
      coordinator.pane?.surfaceID == root && coordinator.runtime == AgentProfileRuntime.stub.rawValue
        && coordinator.profileID != nil)
    #expect(coordinator.lastEvent == team.list.rows?.last?.lastEvent)
    func page() -> MissionPage {
      .init(missions: team.list.rows ?? [], coordinators: team.list.coordinators)
    }
    #expect(page().groups.map(\.id) == [coordinator.id])
    #expect(page().groups[0].children.map(\.id) == [second, team.mission])
    // Its turn changes no Mission.
    let count = team.changes.rows.count
    fixture.queue.targetChanged(root.uuidString, state: .working)
    await settle { team.list.coordinators.first?.state == .running }
    #expect(team.list.coordinators.first?.state == .running && team.changes.rows.count > count)
    fixture.endAgent(in: root)
    fixture.store.locateInbox(agentID: "root", at: nil)
    team.list.refresh()
    #expect(team.list.coordinators.first?.state == .problem && team.list.coordinators.first?.pane == nil)
    // With no open Mission it has no row.
    try fixture.store.database.run("UPDATE missions SET state = 'closed' WHERE kind = 'team'")
    team.list.refresh()
    #expect(team.list.rows == [] && team.list.coordinators.isEmpty)
  }
}
