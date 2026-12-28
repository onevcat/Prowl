import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The one state and the one line of a Mission (docs-ai 103.036).
@MainActor
struct MissionSummaryTests {
  private typealias Reason = MissionSummary.Reason

  private static let working = MemberActivity(isWorking: true)

  private static func summary(
    _ change: (inout MissionFacts) -> Void = { _ in }
  ) throws -> (state: MissionSummaryState, reason: MissionSummary.Reason) {
    var facts = MissionFacts(
      members: [.init(party: .lead), .init(party: .member("dev-1"))], tasks: [.init(isBrief: true, holder: .lead)])
    change(&facts)
    let summary = try #require(MissionSummary(facts))
    return (summary.state, summary.reason)
  }

  /// Each step takes the most urgent cause away.
  @Test func theMostUrgentStateWins() throws {
    var facts = MissionFacts(
      state: .interrupted,
      members: [
        .init(party: .lead, activity: .init(isWorking: true, isBlocked: true)),
        .init(party: .member("dev-1"), state: .gone),
      ],
      tasks: [.init(isBrief: true, holder: .lead), .init(holder: .member("dev-1"))],
      items: [.question(.judgment)])
    func state() -> MissionSummaryState? { MissionSummary(facts)?.state }
    #expect(MissionSummary(facts)?.reason == .item(.question(.judgment), others: 0))
    facts.items = []
    #expect(MissionSummary(facts)?.reason == .prompt([.lead]))
    facts.members[0].activity.isBlocked = false
    #expect(MissionSummary(facts)?.reason == .interrupted)
    facts.state = .running
    #expect(MissionSummary(facts)?.reason == .memberGone(.member("dev-1"), tasks: 1))
    facts.tasks[1].state = .accepted
    #expect(state() == .running)
    facts.members[0].activity.isWorking = false
    #expect(state() == .waiting)
    facts.state = .completed
    #expect(state() == .completed)
    facts.items = [.result(.succeeded)]
    #expect(state() == .needsYou)
    facts.state = .closed
    #expect(state() == nil)
  }

  @Test func theOldestItemIsTheReason() throws {
    let result = try Self.summary { $0.items = [.question(.approval), .result(.failed), .question(.judgment)] }
    #expect(result.state == .needsYou && result.reason == .item(.question(.approval), others: 2))
    #expect(result.reason.text == "The lead asks for your approval. 2 more items wait for you.")
  }

  @Test func aProblemNamesWhatCannotContinue() throws {
    var result = try Self.summary { $0.members[0].state = .gone }
    #expect(result.state == .problem && result.reason == .leadGone)
    // The parent can still decide about a result that is there.
    result = try Self.summary {
      $0.parent = .parent
      $0.members[0].state = .gone
      $0.tasks[0].state = .submitted(.succeeded)
    }
    #expect(result.state == .waiting && result.reason == .resultDecision(.parent, .succeeded))
    result = try Self.summary {
      $0.members[1].state = .gone
      $0.members[0].activity = Self.working
      $0.questions = [.init(asker: .lead, receiver: .member("dev-1"))]
    }
    #expect(result.reason == .memberGoneWithQuestion(.member("dev-1"), asker: .lead))
    result = try Self.summary { $0.tasks.append(.init(holder: .member("dev-1"), state: .interrupted)) }
    #expect(result.reason == .taskInterrupted(.member("dev-1")))
    // A member with no open work can go.
    result = try Self.summary {
      $0.members[1].state = .gone
      $0.members[0].activity = Self.working
      $0.tasks.append(.init(holder: .member("dev-1"), state: .submitted(.succeeded)))
    }
    #expect(result.state == .running)
  }

  @Test func aRunningMissionNamesTheOnesThatWork() throws {
    var result = try Self.summary {
      $0.members[1].activity = Self.working
      $0.tasks += [
        .init(holder: .member("dev-1"), state: .accepted), .init(holder: .member("dev-1")),
        .init(holder: .mission("Child")),
      ]
    }
    #expect(result.state == .running && result.reason.text == "dev-1 works. 1 of 2 tasks are accepted.")
    result = try Self.summary {
      $0.members[0].activity = Self.working
      $0.members[1].activity = Self.working
    }
    #expect(result.reason.text == "The lead and dev-1 work.")
    result = try Self.summary { $0.members[1].state = .starting }
    #expect(result.state == .running && result.reason.text == "dev-1 starts.")
    result = try Self.summary { $0.members[1].activity.hasBackgroundWork = true }
    #expect(result.state == .running && result.reason.text == "dev-1 waits for its background job.")
  }

  /// Each step takes the first cause away. The last one is a lead that stopped.
  @Test func aWaitNamesThePartyThatIsNext() throws {
    let dev = MissionSummary.Party.member("dev-1")
    let parent = MissionSummary.Party.outside(member: "lead", mission: "Release")
    var facts = MissionFacts(
      parent: parent,
      members: [.init(party: .lead), .init(party: dev, activity: .init(heldMessages: 2))],
      tasks: [
        .init(isBrief: true, holder: .lead), .init(holder: dev, state: .submitted(.succeeded)), .init(holder: dev),
        .init(holder: .mission("Docs")),
      ],
      questions: [.init(asker: .lead, receiver: parent), .init(asker: .lead, receiver: parent, isReturnLimit: true)])
    func expect(_ text: String, line: Int = #line) {
      let summary = MissionSummary(facts)
      #expect(summary?.state == .waiting)
      #expect(summary?.text == text)
    }
    expect("2 messages for dev-1 wait. If its input field has text, send or delete that text.")
    facts.members[1].activity.heldMessages = 0
    expect("The lead asked a question and waits for the answer of the lead of the Mission “Release”.")
    facts.questions.removeFirst()
    expect("A task was returned too many times. The lead of the Mission “Release” must decide what to do with it.")
    facts.questions = []
    expect("dev-1 sent its result. The lead must accept or return it.")
    facts.tasks[1].state = .accepted
    expect("dev-1 stopped and did not send its result. The Mission waits for it.")
    facts.tasks[2].state = .accepted
    expect("The lead waits for the result of the Mission “Docs”.")
    facts.tasks.removeLast()
    expect("The lead stopped and did not send its result. The Mission waits for it.")
    facts.tasks[0].state = .submitted(.succeeded)
    facts.parent = .parent
    expect("The lead sent the result. The agent that started this Mission must accept or return it.")
    facts.tasks = []
    expect("The lead has no task. It waits for work from the agent that started this Mission.")
    facts.parent = .person
    expect("The lead has no task. Type your request into its pane.")
  }

  // MARK: - From the store

  private func summary(_ fixture: MissionTeamFixture, _ mission: String) throws -> MissionSummary {
    let record = try #require(try fixture.store.mission(id: mission))
    return try #require(try fixture.store.missionSummary(of: record, needsYou: fixture.store.needsYou()))
  }

  @Test func theStoreGivesTheFactsOfATeam() async throws {
    let fixture = try MissionTeamFixture()
    let root = try fixture.openAgent("root")
    let mission = try await fixture.start(from: root).mission.id
    let lead = try fixture.pane(of: "lead", in: mission)
    var activity: [UUID: MemberActivity] = [lead: Self.working]
    fixture.store.memberActivity = { activity[$0] ?? .init() }
    #expect(try summary(fixture, mission).reason == .working([.lead], accepted: 0, tasks: 0))

    let task = try await fixture.assign("dev", "Write it", from: lead).task
    let dev = try fixture.pane(of: "dev-1", in: mission)
    activity = [:]
    #expect(try summary(fixture, mission).reason == .result(.member("dev-1")))
    #expect(await fixture.run(TaskInput(action: .done, id: task, assignment: 1, summary: "Done"), from: dev).ok)
    #expect(try summary(fixture, mission).reason == .decision(holder: .member("dev-1"), giver: .lead, .succeeded))
    for number in 1...2 {
      try await fixture.decide(.return, task, assignment: number, submission: number, from: lead)
      let done = TaskInput(action: .done, id: task, assignment: number + 1, summary: "Try \(number)")
      #expect(await fixture.run(done, from: dev).ok)
    }
    // The party above decides about the third return: first the parent, and then the person.
    try await fixture.decide(.return, task, assignment: 3, submission: 3, from: lead)
    #expect(try summary(fixture, mission).reason == .returnLimit(.parent))
    let question = try #require(try fixture.store.returnQuestions(about: task).first)
    _ = try fixture.store.forwardQuestion(id: question.id, by: "root", sender: "root")
    #expect(try summary(fixture, mission).reason == .item(.question(.returnLimit), others: 0))
    try await fixture.decide(.accept, task, assignment: 3, submission: 3, from: root)

    _ = try fixture.store.reportQuestion(
      id: "q", kind: .judgment, from: (lead, "lead"), taskID: nil, text: "Which one?")
    #expect(try summary(fixture, mission).reason == .answer(asker: .lead, receiver: .parent))
    // An unread item is open work, and Prowl refuses the result.
    for item in try fixture.store.unreadInbox(for: "lead") { _ = try fixture.store.readInbox(id: item.id, for: "lead") }
    _ = try await fixture.report("Shipped", from: lead)
    #expect(try summary(fixture, mission).reason == .resultDecision(.parent, .succeeded))
  }

  /// Prowl does not accept a failed result, so the line must not ask for it.
  @Test func aFailedResultCanOnlyBeReturnedOrCancelled() async throws {
    let fixture = try MissionTeamFixture()
    let root = try fixture.openAgent("root")
    let mission = try await fixture.start(from: root).mission.id
    let lead = try fixture.pane(of: "lead", in: mission)
    let task = try await fixture.assign("dev", "Write it", from: lead).task
    let dev = try fixture.pane(of: "dev-1", in: mission)
    #expect(await fixture.run(TaskInput(action: .fail, id: task, assignment: 1, summary: "No access"), from: dev).ok)
    #expect(
      try summary(fixture, mission).text == "dev-1 could not do its task. The lead must return or cancel it.")
    try await fixture.decide(.cancel, task, assignment: 1, submission: 1, from: lead)
    #expect(await fixture.run(.report(.init(kind: .result, outcome: .failed, summary: "No")), from: lead).ok)
    #expect(
      try summary(fixture, mission).text
        == "The lead could not do the work. The agent that started this Mission must return or cancel it.")
  }

  /// A Mission that a lead started is a part of its work.
  @Test func aLeadWaitsForItsChildMission() async throws {
    let fixture = try MissionTeamFixture()
    let parent = try await fixture.start(from: fixture.person).mission
    let lead = try fixture.pane(of: "lead", in: parent.id)
    let child = try await fixture.start(from: lead, place: .new(.init(repository: "repo"))).mission
    #expect(try summary(fixture, parent.id).reason == .child(.lead, mission: .mission(child.name)))
    let childLead = try fixture.pane(of: "lead", in: child.id)
    let brief = try await fixture.report("Done", from: childLead).task
    #expect(
      try summary(fixture, child.id).text
        == "The lead sent the result. The lead of the Mission “\(parent.name)” must accept or return it.")
    // The result stops the lead, and not the member that has more to do.
    _ = try await fixture.assign("dev", "Write it", from: lead)
    #expect(
      try summary(fixture, parent.id).text
        == "The Mission “\(child.name)” sent its result. The lead must accept or return it.")
    try await fixture.decide(.return, brief, assignment: 1, submission: 1, from: lead)
    #expect(await fixture.run(.report(.init(kind: .result, outcome: .failed, summary: "No")), from: childLead).ok)
    #expect(
      try summary(fixture, parent.id).text
        == "The Mission “\(child.name)” could not do its task. The lead must return or cancel it.")
  }

  /// Each Mission on the way names the party that must answer now, also when that party is in none of its panes.
  @Test func aQuestionThatLeavesItsMissionWaitsForTheLastParty() async throws {
    let fixture = try MissionTeamFixture()
    let parent = try await fixture.start(from: fixture.person).mission
    let lead = try fixture.pane(of: "lead", in: parent.id)
    let child = try await fixture.start(from: lead, place: .new(.init(repository: "repo"))).mission
    let childLead = try fixture.pane(of: "lead", in: child.id)
    _ = try await fixture.assign("dev", "Write it", from: childLead)
    let dev = try fixture.pane(of: "dev-1", in: child.id)
    func agentID(_ pane: UUID) throws -> String { try #require(fixture.store.inboxOwner(at: pane)) }

    _ = try fixture.store.ask(
      id: "q", from: (dev, "dev"), to: agentID(childLead), taskID: nil, text: "Which one?")
    #expect(
      try summary(fixture, child.id).text == "dev-1 asked a question and waits for the answer of the lead.")
    let second = try fixture.store.forwardQuestion(id: "q", by: agentID(childLead), sender: "lead")
    #expect(
      try summary(fixture, child.id).text
        == "The lead asked a question and waits for the answer of the lead of the Mission “\(parent.name)”.")
    #expect(
      try summary(fixture, parent.id).text
        == "The lead of the Mission “\(child.name)” asked a question and waits for the answer of the lead.")
    let third = try fixture.store.forwardQuestion(id: second.id, by: agentID(lead), sender: "lead")
    #expect(try summary(fixture, child.id).text == "The lead asked a question and waits for your answer.")
    #expect(try summary(fixture, parent.id).state == .needsYou)
    // The answer goes back one step at a time.
    _ = try fixture.store.replyToQuestion(
      id: third.id, by: CoordinationStore.personID, sender: "The person", text: "Blue")
    #expect(try summary(fixture, parent.id).state == .waiting)
    #expect(
      try summary(fixture, child.id).text
        == "The lead asked a question and waits for the answer of the lead of the Mission “\(parent.name)”.")
  }

  /// The lead sent its result with force, and its child Mission still asks it.
  @Test func aQuestionToAMemberThatIsGoneIsAProblemOfItsMission() async throws {
    let fixture = try MissionTeamFixture()
    let root = try fixture.openAgent("root")
    let parent = try await fixture.start(from: root).mission
    let lead = try fixture.pane(of: "lead", in: parent.id)
    let child = try await fixture.start(from: lead, place: .new(.init(repository: "repo"))).mission
    let childLead = try fixture.pane(of: "lead", in: child.id)
    let leadID = try #require(fixture.store.inboxOwner(at: lead))
    _ = try fixture.store.ask(
      id: "q", from: (childLead, "lead"), to: leadID, taskID: nil, text: "Which one?")
    let result = MissionReportInput(kind: .result, outcome: .succeeded, summary: "Done", force: true)
    #expect(await fixture.run(.report(result), from: lead).ok)
    fixture.close(lead)
    let asker = MissionSummary.Party.outside(member: "lead", mission: child.name)
    #expect(try summary(fixture, parent.id).reason == .memberGoneWithQuestion(.lead, asker: asker))
  }

  /// The mark is the most useful after a quit: the Mission was completed while the person was away.
  @Test func onlyThePersonMakesACompletedMissionSeen() async throws {
    let fixture = try MissionTeamFixture()
    let root = try fixture.openAgent("root")
    let mission = try await fixture.start(from: root).mission.id
    let lead = try fixture.pane(of: "lead", in: mission)
    let brief = try await fixture.report("Shipped", from: lead).task
    try fixture.store.markMissionSeen(mission)
    try await fixture.decide(.accept, brief, assignment: 1, submission: 1, from: root)
    #expect(try summary(fixture, mission) == .completed(isSeen: false))
    try fixture.restart()
    #expect(try summary(fixture, mission) == .completed(isSeen: false))
    try fixture.store.markMissionSeen(mission)
    try fixture.restart()
    #expect(try summary(fixture, mission) == .completed(isSeen: true))
  }

  @Test func theAcceptOfThePersonIsSeenAndTheNextOneOfAnAgentIsNot() async throws {
    let fixture = try MissionTeamFixture()
    let root = try fixture.openAgent("root")
    let mission = try await fixture.start(from: root).mission.id
    let lead = try fixture.pane(of: "lead", in: mission)
    let first = try await fixture.report("Shipped", from: lead).task
    try await fixture.decide(.accept, first, assignment: 1, submission: 1, from: fixture.person)
    #expect(try summary(fixture, mission) == .completed(isSeen: true))
    _ = try await fixture.run(.assign(.init(target: "lead", mission: mission, prompt: "More")), from: root)
      .get(MissionAssignPayload.self)
    let second = try await fixture.report("Shipped again", from: lead).task
    try await fixture.decide(.accept, second, assignment: 1, submission: 1, from: root)
    #expect(try summary(fixture, mission) == .completed(isSeen: false))
  }
}

extension MissionSummary {
  fileprivate static func completed(isSeen: Bool) -> MissionSummary? {
    MissionSummary(MissionFacts(state: .completed, isSeen: isSeen))
  }
}
