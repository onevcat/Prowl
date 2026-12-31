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
      items: [.question("q", from: .lead)])
    func state() -> MissionSummaryState? { MissionSummary(facts)?.state }
    #expect(MissionSummary(facts)?.reason == .question("q", from: .lead))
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
    facts.items = [.result]
    #expect(state() == .needsYou)
    facts.state = .closed
    #expect(state() == nil)
  }

  @Test func theOldestItemIsTheReason() throws {
    var result = try Self.summary {
      $0.items = [.approval("a", from: .lead), .result, .question("q", from: .lead)]
    }
    #expect(result.state == .needsYou && result.reason == .several(.approval("a", from: .lead), others: 2))
    #expect(
      result.reason.text
        == "The lead asks for your approval. Read it in Needs You. 2 more items wait for you.")
    // The person cannot accept a result with open work yet, so an item that can end now is first.
    result = try Self.summary {
      $0.tasks[0].state = .submitted(.blocked)
      $0.items = [.result, .question("q", from: .member("dev-1"))]
    }
    #expect(result.reason == .several(.question("q", from: .member("dev-1")), others: 1))
    result = try Self.summary {
      $0.members[0].state = .gone
      $0.items = [.question("q", from: .lead)]
    }
    #expect(
      result.reason.text
        == "The lead asks you a question. Read it in Needs You. "
        + "The lead is gone, and gets your answer when it is back."
    )
    result = try Self.summary { $0.items = [.question("q", from: .parent)] }
    #expect(
      result.reason.text == "The agent that started this Mission asks you a question. Read it in Needs You.")
  }

  /// The same check as the accept, so the line never asks for an accept that Prowl refuses.
  @Test func aResultThatCannotBeAcceptedNamesWhatStopsIt() throws {
    let dev = MissionSummary.Party.member("dev-1")
    var facts = MissionFacts(
      members: [.init(agentID: "lead", party: .lead), .init(agentID: "dev", party: dev)],
      tasks: [.init(id: "b", isBrief: true, holder: .lead, state: .submitted(.blocked)), .init(id: "t", holder: dev)],
      items: [.result],
      openWork: [.task(id: "t", assignment: 1, submission: nil), .unread(itemID: "m", agentID: "dev")])
    func expect(_ cause: String, line: Int = #line) {
      let summary = MissionSummary(facts)
      #expect(summary?.state == .needsYou)
      #expect(summary?.text == "The lead sent the result, but you cannot accept it yet. " + cause)
    }
    expect("dev-1 stopped and did not send its result. The Mission waits for it.")
    facts.members[1].activity.isWorking = true
    expect("dev-1 is working. 0 of 1 tasks accepted.")
    facts.members[1].activity = .init(hasBackgroundWork: true)
    expect("dev-1 waits for its background job.")
    facts.members[1].state = .gone
    expect("dev-1 is gone and did not finish its task.")
    facts.members[1] = .init(agentID: "dev", party: dev)
    facts.tasks[1].state = .submitted(.acceptable)
    expect("dev-1 sent its result. The lead must accept or return it.")
    facts.openWork = [.question(id: "q", receiver: "lead")]
    expect("The lead did not answer a question of another member.")
    facts.openWork = [.unread(itemID: "m", agentID: "dev")]
    expect("dev-1 did not read a message.")
    facts.openWork = [.working(agentID: "dev")]
    expect("dev-1 is working. 0 of 1 tasks accepted.")
  }

  @Test func anInterruptedMissionSaysWhyAndWhatToDo() throws {
    var facts = MissionFacts(state: .interrupted, members: [.init(party: .lead, state: .gone)])
    func text() -> String? { MissionSummary(facts)?.text }
    #expect(text() == "Prowl quit while the Mission ran. Resume the Mission to continue.")
    facts.interruption = .resume
    #expect(
      text() == "The lead started again, but its pane closed or its agent ended. Resume the Mission to continue.")
    facts.interruption = .reopen
    #expect(text() == "The Mission opened again, but its lead did not start. Resume the lead to continue.")
    facts.members[0].state = .starting
    #expect(MissionSummary(facts)?.state == .running && text() == "The lead is starting.")
    // The same is true for a resume after a quit.
    facts.interruption = .quit
    #expect(MissionSummary(facts)?.state == .running && text() == "The lead is starting.")
    // The lead was gone before the quit. A reopen after that is the newer cause.
    facts.members[0].state = .gone
    facts.wasLeadGone = true
    #expect(facts.recoveries == [.newSession, .resumeMission])
    #expect(text() == "The lead is gone. Resume the Mission to continue.")
    facts.tasks = [.init(isBrief: true, holder: .lead)]
    #expect(text() == "The lead is gone, and its work is not finished. Resume the Mission to continue.")
    facts.interruption = .reopen
    #expect(text() == "The Mission opened again, but its lead did not start. Resume the lead to continue.")
    facts = MissionFacts(members: [.init(party: .lead, state: .gone)], tasks: [.init(isBrief: true, holder: .lead)])
    #expect(text() == "The lead is gone, and its work is not finished. Resume the lead to continue.")
    facts.tasks = []
    #expect(text() == "The lead is gone. Resume the lead to continue.")
    // The Mission opened again after an accepted result.
    facts.tasks = [.init(isBrief: true, holder: .lead, state: .accepted)]
    #expect(text() == "The lead is gone. Resume the lead to continue.")
  }

  @Test func aLeadWithNoTaskSaysWhoGivesTheNextOne() {
    var facts = MissionFacts(parent: .parent, members: [.init(party: .lead)])
    func text() -> String? { MissionSummary(facts)?.text }
    #expect(text() == "The lead has no task. It waits for work from the agent that started this Mission.")
    facts.isParentGone = true
    #expect(
      text() == "The lead has no task, and the agent that started this Mission is gone. Type your request into the "
        + "pane of the lead.")
    facts.parent = .person
    facts.isParentGone = false
    #expect(text() == "The lead has no task. Type your request into its pane.")
  }

  @Test func aProblemNamesWhatCannotContinue() throws {
    var result = try Self.summary { $0.members[0].state = .gone }
    #expect(result.state == .problem && result.reason == .leadGone(.resumeLead))
    // The parent can still decide about a result that is there.
    result = try Self.summary {
      $0.parent = .parent
      $0.members[0].state = .gone
      $0.tasks[0].state = .submitted(.acceptable)
    }
    #expect(result.state == .waiting && result.reason == .resultDecision(.parent, .acceptable))
    result = try Self.summary {
      $0.members[1].state = .gone
      $0.members[0].activity = Self.working
      $0.questions = [.init(asker: .lead, receiver: .member("dev-1"))]
    }
    #expect(result.reason == .memberGoneWithQuestion(.member("dev-1"), asker: .lead))
    result = try Self.summary { $0.tasks.append(.init(holder: .member("dev-1"), state: .interrupted)) }
    #expect(result.reason == .taskInterrupted(.member("dev-1")))
    // It continues the task when it is back.
    result = try Self.summary {
      $0.members[1].state = .starting
      $0.tasks.append(.init(holder: .member("dev-1"), state: .interrupted))
    }
    #expect(result.state == .running && result.reason == .starting([.member("dev-1")]))
    // A member with no open work can go.
    result = try Self.summary {
      $0.members[1].state = .gone
      $0.members[0].activity = Self.working
      $0.tasks.append(.init(holder: .member("dev-1"), state: .submitted(.acceptable)))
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
    #expect(result.state == .running && result.reason.text == "dev-1 is working. 1 of 2 tasks accepted.")
    result = try Self.summary {
      $0.members[0].activity = Self.working
      $0.members[1].activity = Self.working
    }
    #expect(result.reason.text == "The lead and dev-1 are working.")
    result = try Self.summary { $0.members[1].state = .starting }
    #expect(result.state == .running && result.reason.text == "dev-1 is starting.")
    result = try Self.summary { $0.members[1].activity.launch = .opening }
    #expect(result.state == .running && result.reason.text == "dev-1 is starting.")
    result = try Self.summary {
      $0.members[0].activity = Self.working
      $0.members[1].activity.launch = .unseen
    }
    #expect(
      result.state == .problem
        && result.reason.text == "Prowl has not detected the agent of dev-1. Check its pane.")
    // Only an agent with a task has a first turn to come.
    result = try Self.summary { $0.members[0].activity.launch = .ready }
    #expect(result.state == .running && result.reason == .starting([.lead]))
    result = try Self.summary {
      $0.members[0].activity.launch = .ready
      $0.tasks = []
    }
    #expect(result.state == .waiting && result.reason == .noTask(.person))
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
        .init(isBrief: true, holder: .lead), .init(holder: dev, state: .submitted(.acceptable)), .init(holder: dev),
        .init(holder: .mission("Docs")),
      ],
      questions: [
        .init(asker: .lead, receiver: parent),
        .init(asker: .lead, receiver: parent, returned: .init(id: "t", holder: dev)),
      ])
    func expect(_ text: String, line: Int = #line) {
      let summary = MissionSummary(facts)
      #expect(summary?.state == .waiting)
      #expect(summary?.text == text)
    }
    expect("2 messages for dev-1 wait. If its input field has text, send or delete that text.")
    facts.members[1].activity.heldMessages = 0
    expect("The lead asked a question and waits for the answer of the lead of the Mission “Release”.")
    facts.questions.removeFirst()
    expect(
      "The task t of dev-1 was returned too many times. "
        + "The lead of the Mission “Release” must decide what to do with it."
    )
    facts.questions = []
    expect("dev-1 sent its result. The lead must accept or return it.")
    facts.tasks[1].state = .accepted
    expect("dev-1 stopped and did not send its result. The Mission waits for it.")
    facts.tasks[2].state = .accepted
    expect("The lead waits for the result of the Mission “Docs”.")
    facts.tasks.removeLast()
    expect("The lead stopped and did not send its result. The Mission waits for it.")
    facts.tasks[0].state = .submitted(.acceptable)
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
    let needsYou = try fixture.store.needsYouWithoutText(in: mission)
    return try #require(try fixture.store.missionSummary(of: record, needsYou: needsYou))
  }

  /// The state of one agent, and not of its Mission.
  @Test func anAgentWaitsOnlyForOthers() {
    let dev = MissionSummary.Party.member("dev-1")
    var facts = MissionFacts(
      members: [.init(party: .lead), .init(party: dev)], tasks: [.init(isBrief: true, holder: .lead)])
    // The lead stopped, and nobody else has work.
    #expect(facts.wait(of: .lead) == nil && facts.wait(of: dev) == nil)
    facts.tasks.append(.init(id: "a", holder: dev))
    #expect(facts.wait(of: .lead) == .child(.lead, mission: dev) && facts.wait(of: dev) == nil)
    facts.members[1].activity.hasBackgroundWork = true
    #expect(facts.wait(of: dev) == .background([dev]))
    facts.members[1].state = .gone
    #expect(facts.wait(of: .lead) == nil)
    facts.members[1] = .init(party: dev)
    // A result is the next work of the lead, also when a different member still works.
    facts.tasks[1].state = .submitted(.acceptable)
    facts.tasks.append(.init(id: "b", holder: .member("dev-2")))
    #expect(facts.wait(of: .lead) == nil)
    #expect(facts.wait(of: dev) == .decision(holder: dev, giver: .lead, .acceptable))
    // The lead does not get a result before its gate ends.
    facts.tasks[1].gate = "review"
    #expect(facts.wait(of: .lead) == .child(.lead, mission: .member("dev-2")))
    facts.tasks[2].state = .accepted
    #expect(facts.wait(of: .lead) == .gatePending("review") && facts.wait(of: dev) == .gatePending("review"))
    // The roles of the gate are background work of the member.
    facts.members[1].activity.hasBackgroundWork = true
    #expect(facts.wait(of: dev) == .gatePending("review"))
    facts.questions = [.init(asker: .lead, receiver: .person)]
    #expect(facts.wait(of: .lead) == .answer(asker: .lead, receiver: .person))
    facts.questions = []
    facts.tasks = [.init(isBrief: true, holder: .lead), .init(holder: .mission("Child"))]
    #expect(facts.wait(of: .lead) == .child(.lead, mission: .mission("Child")))
    // The lead does not get the result of a paused Mission.
    for cause in [MissionStatusPause.Individual.person, .automatic] {
      facts.tasks[1].childPause = cause
      for state in [MissionFacts.TaskState.open, .submitted(.acceptable)] {
        facts.tasks[1].state = state
        #expect(facts.wait(of: .lead) == .pausedChild(.lead, mission: .mission("Child"), cause: cause))
      }
    }
    facts.tasks = [.init(isBrief: true, holder: .lead, state: .submitted(.acceptable))]
    #expect(facts.wait(of: .lead) != nil)
  }

  @Test func aCoordinatorWaitsUntilTheMissionNeedsIt() {
    var facts = MissionFacts(
      parent: .parent, members: [.init(party: .lead)], tasks: [.init(isBrief: true, holder: .lead)])
    #expect(facts.isParentWaiting && !facts.needsParent)
    facts.questions = [.init(asker: .lead, receiver: .parent)]
    #expect(!facts.isParentWaiting && facts.needsParent)
    facts.questions = [.init(asker: .lead, receiver: .person)]
    #expect(facts.isParentWaiting && !facts.needsParent)
    for state in [MissionFacts.TaskState.submitted(.acceptable), .accepted, .interrupted] {
      facts.tasks[0].state = state
      #expect(!facts.isParentWaiting && facts.needsParent == (state == .submitted(.acceptable)))
    }
    facts.tasks = []
    #expect(!facts.isParentWaiting && !facts.needsParent)
    facts = .init(parent: .person, tasks: [.init(isBrief: true, holder: .lead)])
    #expect(!facts.isParentWaiting && !facts.needsParent)
  }

  @Test func theStoreGivesTheFactsOfATeam() async throws {
    let fixture = try MissionTeamFixture()
    let root = try fixture.openAgent("root")
    let mission = try await fixture.start(from: root).mission.id
    let lead = try fixture.pane(of: "lead", in: mission)
    var activity: [UUID: MemberActivity] = [lead: Self.working]
    fixture.store.memberActivity = { activity[$0] ?? .init() }
    #expect(try summary(fixture, mission).reason == .working([.lead], accepted: 0, tasks: 0))

    let task = try await fixture.assignTask("dev", "Write it", from: lead)
    let dev = try fixture.pane(of: "dev-1", in: mission)
    activity = [:]
    #expect(try summary(fixture, mission).reason == .result(.member("dev-1")))
    #expect(await fixture.run(TaskInput(action: .done, id: task, assignment: 1, summary: "Done"), from: dev).ok)
    #expect(try summary(fixture, mission).reason == .decision(holder: .member("dev-1"), giver: .lead, .acceptable))
    for number in 1...2 {
      try await fixture.decide(.return, task, assignment: number, submission: number, from: lead)
      let done = TaskInput(action: .done, id: task, assignment: number + 1, summary: "Try \(number)")
      #expect(await fixture.run(done, from: dev).ok)
    }
    // The party above decides about the third return: first the parent, and then the person.
    try await fixture.decide(.return, task, assignment: 3, submission: 3, from: lead)
    let returned = MissionFacts.ReturnedTask(id: task, holder: .member("dev-1"))
    #expect(try summary(fixture, mission).reason == .returnLimit(returned, receiver: .parent))
    let question = try #require(try fixture.store.returnQuestions(about: task).first)
    _ = try fixture.store.forwardQuestion(id: question.id, by: "root", sender: "root")
    #expect(
      try summary(fixture, mission).text
        == "The task \(task) of dev-1 was returned too many times. You must decide what to do with it.")
    // An agent above that ends its turn with no decision gives the task back to the giver.
    let last = try #require(try fixture.store.returnQuestions(about: task).last)
    _ = try fixture.store.expireQuestion(last.id)
    _ = try fixture.store.expireQuestion(question.id)
    #expect(
      try summary(fixture, mission).text
        == "dev-1 sent its result. The lead must accept or return it. "
        + "Its question about one more return got no decision."
    )
    try await fixture.decide(.accept, task, assignment: 3, submission: 3, from: lead)

    _ = try fixture.store.reportQuestion(
      id: "q", kind: .judgment, from: (lead, "lead"), taskID: nil, text: "Which one?")
    #expect(try summary(fixture, mission).reason == .answer(asker: .lead, receiver: .parent))
    // An unread item is open work, and Prowl refuses the result.
    for item in try fixture.store.unreadInbox(for: "lead") { _ = try fixture.store.readInbox(id: item.id, for: "lead") }
    _ = try await fixture.report("Shipped", from: lead)
    #expect(try summary(fixture, mission).reason == .resultDecision(.parent, .acceptable))
  }

  /// `mission start` answers before Prowl sees the agent. A repeated start gives the same line as the status.
  @Test func aMemberThatProwlDidNotSeeYetIsStarting() async throws {
    let fixture = try MissionTeamFixture()
    fixture.store.memberActivity = { [weak fixture] in
      fixture.map { [pane = $0] in $0.queue.activity(in: pane.uuidString, at: $0.now) } ?? .init()
    }
    let input = fixture.request(brief: nil)
    func start() async throws -> String? {
      let mission = try await fixture.run(.start(input), from: fixture.person).get(MissionStartPayload.self).mission
      #expect(mission.summary?.reason == (try summary(fixture, mission.id).text))
      return mission.summary?.reason
    }
    #expect(try await start() == "The lead is starting.")
    #expect(try await start() == "The lead is starting.")
    // A command that failed leaves a shell, and nothing reports it. An agent that comes late is as each other one.
    fixture.now += HeldMessageQueue.launchGrace
    #expect(try await start() == "Prowl has not detected the agent of the lead. Check its pane.")
    let lead = try fixture.pane(of: "lead", in: input.id).uuidString
    fixture.queue.targetChanged(lead, state: .idle)
    #expect(try await start() == "The lead has no task. Type your request into its pane.")
    fixture.queue.targetChanged(lead, state: .working)
    #expect(try await start() == "The lead is working.")
    fixture.queue.targetChanged(lead, state: .done)
    #expect(try await start() == "The lead has no task. Type your request into its pane.")
    // Each new pane has its own time.
    _ = try await fixture.reopen("lead", .new, mission: input.id, from: fixture.person)
    #expect(try await start() == "The lead is starting.")
    fixture.now += HeldMessageQueue.launchGrace
    #expect(try await start() == "Prowl has not detected the agent of the lead. Check its pane.")
  }

  /// The agent shows an idle screen before it takes its first text.
  @Test func anAgentWithATaskIsStartingUntilItsFirstTurn() async throws {
    let fixture = try MissionTeamFixture()
    fixture.store.memberActivity = { [weak fixture] in
      fixture.map { [pane = $0] in $0.queue.activity(in: pane.uuidString, at: $0.now) } ?? .init()
    }
    let mission = try await fixture.start(from: fixture.person, brief: "Ship it").mission.id
    let lead = try fixture.pane(of: "lead", in: mission).uuidString
    fixture.queue.targetChanged(lead, state: .idle)
    #expect(try summary(fixture, mission).reason == .starting([.lead]))
    // An agent that never takes its text ends the start too.
    fixture.now += HeldMessageQueue.launchGrace
    #expect(try summary(fixture, mission).reason == .result(.lead))
    let dev = try await fixture.assign("dev", "Write it", from: #require(UUID(uuidString: lead)))
    let pane = dev.target.pane.id
    fixture.queue.targetChanged(pane, state: .idle)
    #expect(try summary(fixture, mission).reason == .starting([.member("dev-1")]))
    fixture.queue.targetChanged(pane, state: .working)
    fixture.queue.targetChanged(pane, state: .idle) { .interrupted }
    #expect(try summary(fixture, mission).reason == .result(.member("dev-1")))
  }

  /// The agent of a slow command has the same time for its first turn.
  @Test func anAgentThatComesLateIsStarting() async throws {
    let fixture = try MissionTeamFixture()
    fixture.store.memberActivity = { [weak fixture] in
      fixture.map { [pane = $0] in $0.queue.activity(in: pane.uuidString, at: $0.now) } ?? .init()
    }
    let mission = try await fixture.start(from: fixture.person, brief: "Ship it").mission.id
    let lead = try fixture.pane(of: "lead", in: mission).uuidString
    fixture.now += HeldMessageQueue.launchGrace
    #expect(try summary(fixture, mission).reason == .unseen(.lead))
    fixture.queue.targetChanged(lead, state: .idle, at: fixture.now)
    #expect(try summary(fixture, mission).reason == .starting([.lead]))
    fixture.now += HeldMessageQueue.launchGrace - 1
    fixture.queue.targetChanged(lead, state: .idle, at: fixture.now)
    #expect(try summary(fixture, mission).reason == .starting([.lead]))
    fixture.now += 1
    #expect(try summary(fixture, mission).reason == .result(.lead))
  }

  /// The quit did not stop a lead that ended before it.
  @Test func aLeadThatEndedBeforeTheQuitIsGone() async throws {
    for endsBefore in [false, true] {
      let fixture = try MissionTeamFixture()
      let mission = try await fixture.start(from: fixture.person, brief: "Ship it").mission.id
      if endsBefore { fixture.close(try fixture.pane(of: "lead", in: mission)) }
      try fixture.restart()
      let summary = try summary(fixture, mission)
      #expect(summary.state == .problem && summary.reason == (endsBefore ? .leadGone(.resumeMission) : .interrupted))
    }
  }

  /// Prowl does not accept a failed result, so the line must not ask for it.
  @Test func aFailedResultCanOnlyBeReturnedOrCancelled() async throws {
    let fixture = try MissionTeamFixture()
    let root = try fixture.openAgent("root")
    let mission = try await fixture.start(from: root).mission.id
    let lead = try fixture.pane(of: "lead", in: mission)
    let task = try await fixture.assignTask("dev", "Write it", from: lead)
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

  /// The line changes with each step that settles the open work, and the accept agrees with it.
  @Test func aForcedResultAsksForTheAcceptOnlyWhenProwlAllowsIt() async throws {
    let fixture = try MissionTeamFixture()
    let mission = try await fixture.start(from: fixture.person, brief: "Ship it").mission.id
    let lead = try fixture.pane(of: "lead", in: mission)
    let task = try await fixture.assignTask("dev", "Write it", from: lead)
    let dev = try fixture.pane(of: "dev-1", in: mission)
    let result = MissionReportInput(kind: .result, outcome: .succeeded, summary: "Done", force: true)
    let brief = try await fixture.run(.report(result), from: lead).get(MissionReportPayload.self).task
    let blocked = "The lead sent the result, but you cannot accept it yet. "
    func accept() async -> CommandResponse {
      await fixture.run(TaskInput(action: .accept, id: brief, assignment: 1, submission: 1), from: fixture.person)
    }
    #expect(
      try summary(fixture, mission).text == blocked
        + "dev-1 stopped and did not send its result. The Mission waits for it.")
    #expect(await accept().error?.code == CLIErrorCode.missionOpenWork)
    #expect(await fixture.run(TaskInput(action: .done, id: task, assignment: 1, summary: "Done"), from: dev).ok)
    try fixture.store.enqueueInbox(
      .init(id: "m", kind: .message, sender: "lead", wake: true), for: "dev", body: "Look")
    try await fixture.decide(.accept, task, assignment: 1, submission: 1, from: lead)
    #expect(try summary(fixture, mission).text == blocked + "dev-1 did not read a message.")
    #expect(await accept().error?.code == CLIErrorCode.missionOpenWork)
    _ = try fixture.store.readInbox(id: "m", for: "dev")
    #expect(try summary(fixture, mission).text == "The lead sent the result. You must accept or return it.")
    #expect(await accept().ok)
  }

  /// Only an item that wakes a live member stops the others.
  @Test func aMemberThatDidNotReadAMessageIsNamed() async throws {
    let fixture = try MissionTeamFixture()
    let mission = try await fixture.start(from: fixture.openAgent("root")).mission.id
    let lead = try fixture.pane(of: "lead", in: mission)
    let task = try await fixture.assignTask("dev", "Write it", from: lead)
    let dev = try fixture.pane(of: "dev-1", in: mission)
    #expect(await fixture.run(TaskInput(action: .done, id: task, assignment: 1, summary: "Done"), from: dev).ok)
    try await fixture.decide(.accept, task, assignment: 1, submission: 1, from: lead)
    try fixture.store.enqueueInbox(
      .init(id: "quiet", kind: .message, sender: "lead", wake: false), for: "dev", body: "Note")
    #expect(try summary(fixture, mission).reason == .result(.lead))
    try fixture.store.enqueueInbox(
      .init(id: "m", kind: .message, sender: "lead", wake: true), for: "dev", body: "Look")
    #expect(try summary(fixture, mission).text == "dev-1 did not read a message.")
    fixture.close(dev)
    #expect(try summary(fixture, mission).reason == .result(.lead))
  }

  /// The member ended its turn, but the agent of its workflow still works for it.
  @Test func aMemberWaitsForTheAgentOfItsWorkflow() async throws {
    let fixture = try MissionTeamFixture()
    let mission = try await fixture.start(from: fixture.openAgent("root")).mission.id
    let lead = try fixture.pane(of: "lead", in: mission)
    _ = try await fixture.assign("dev", "Write it", from: lead)
    let dev = try fixture.pane(of: "dev-1", in: mission)
    let run = UUID()
    func save(_ state: String, finished: Date? = nil) throws {
      try fixture.store.saveWorkflowRun(
        .init(
          id: run, name: "Pair", worktreeID: "wt", root: "/w",
          status: .init(state: state, step: nil, dependent: nil, attention: nil), startedAt: .now, updatedAt: .now,
          finishedAt: finished, directory: "pair", sourcePaneID: dev, participants: [:], sessions: [:]))
    }
    try save("running")
    let launch = try #require(
      try fixture.store.reserve(
        MissionWorkflowPane(runID: run, role: "reviewer"), startedBy: .init(surfaceID: dev, agentID: "dev")))
    let waits = MissionSummary.Reason.background([.member("dev-1")])
    #expect(try summary(fixture, mission).reason == waits)
    let reviewer = UUID()
    try fixture.store.bind(launch, to: reviewer, agentID: nil)
    for activity in [MemberActivity(launch: .opening), .init(launch: .ready), .init(isWorking: true)] {
      fixture.store.memberActivity = { $0 == reviewer ? activity : .init() }
      #expect(try summary(fixture, mission).reason == waits)
    }
    fixture.store.memberActivity = { .init(hasBackgroundWork: $0 == reviewer) }
    #expect(try summary(fixture, mission).reason == waits)
    fixture.store.memberActivity = { .init(launch: $0 == reviewer ? .unseen : nil) }
    let unseen = try summary(fixture, mission)
    #expect(unseen.state == .problem)
    #expect(unseen.text == "Prowl has not detected the agent of the workflow role “reviewer”. Check its pane.")
    fixture.store.memberActivity = { .init(isBlocked: $0 == reviewer) }
    let blocked = try summary(fixture, mission)
    #expect(blocked.state == .needsYou)
    #expect(
      blocked.text
        == "The agent of the workflow role “reviewer” shows a prompt in its pane and waits for your answer.")
    let status = try await fixture.run(.status(id: mission), from: fixture.person).get(MissionStatusPayload.self)
    #expect(status.missions.first?.summary == .init(state: .needsYou, reason: blocked.text, seen: nil))
    // Nobody works, so the person must look at the pane that the run waits for.
    fixture.store.memberActivity = { _ in .init() }
    #expect(
      try summary(fixture, mission).text
        == "The agent of the workflow role “reviewer” stopped, and dev-1 waits for its workflow. Check its pane.")
    // The pane can stay open after the run, also when the person deletes the run from the history. A short role can end
    // unseen, and an agent that still works counts.
    try save("completed", finished: .now)
    for isDeleted in [false, true] {
      if isDeleted { try fixture.store.deleteWorkflowRuns([run]) }
      for activity in [MemberActivity(), .init(launch: .unseen), .init(launch: .opening)] {
        fixture.store.memberActivity = { $0 == reviewer ? activity : .init() }
        #expect(try summary(fixture, mission).reason == .result(.member("dev-1")))
      }
      fixture.store.memberActivity = { .init(isWorking: $0 == reviewer) }
      #expect(try summary(fixture, mission).reason == waits)
    }
  }

  /// `mission status` shows no text of a question, so it must not need the file.
  @Test func theTextOfAQuestionIsNotNecessaryForTheStatus() async throws {
    let fixture = try MissionTeamFixture()
    let first = try await fixture.start(from: fixture.person).mission.id
    let lead = try fixture.pane(of: "lead", in: first)
    _ = try fixture.store.reportQuestion(
      id: "q", kind: .approval, from: (lead, "lead"), taskID: nil, text: "Which one?")
    try fixture.removeBodies()
    #expect(throws: (any Error).self) { try fixture.store.needsYou() }
    #expect(
      try summary(fixture, first).text == "The lead asks for your approval. Read it in Needs You.")
    let second = try await fixture.start(from: fixture.person, place: .new(.init(repository: "repo"))).mission.id
    #expect(await fixture.run(.status(id: second), from: fixture.person).ok)
  }

  @Test(arguments: [false, true])
  func aPausedChildKeepsItsReportAndExplainsTheWaitOnBothSides(automatic: Bool) async throws {
    let fixture = try MissionTeamFixture()
    let parent = try await fixture.start(from: fixture.person).mission
    let lead = try fixture.pane(of: "lead", in: parent.id)
    let child = try await fixture.start(from: lead, place: .new(.init(repository: "repo"))).mission
    let childLead = try fixture.pane(of: "lead", in: child.id)
    if automatic {
      for _ in 1...20 { try fixture.store.recordWake(in: child.id, obligations: ["item"], at: .now) }
    } else {
      try fixture.store.setPaused(true, missionID: child.id)
    }
    let reason = automatic ? "which Prowl paused automatically." : "which you paused."
    let wait = "The lead waits for the Mission “\(child.name)”, \(reason)"
    #expect(try summary(fixture, parent.id).text == wait)
    _ = try await fixture.report("Private answer", from: childLead)
    // A queued result is not a draft that the person should delete.
    fixture.store.memberActivity = { .init(heldMessages: $0 == lead ? 1 : 0) }
    let held = try summary(fixture, child.id)
    #expect(held.state == .problem)
    #expect(held.text.contains("One report is waiting"))
    #expect(!held.text.contains("Private answer"))
    #expect(try summary(fixture, parent.id).state == .waiting)
    #expect(try summary(fixture, parent.id).text == wait)
    try fixture.store.setPaused(true)
    #expect(try summary(fixture, child.id).text.contains("both pauses"))
    try fixture.store.setPaused(false)
    try fixture.store.setPaused(false, missionID: child.id)
    await fixture.queue.flushAll()
    fixture.store.memberActivity = { _ in .init() }
    #expect(try summary(fixture, parent.id).text.contains("accept or return"))
  }

  @Test func aPausedLeadThatIsReadyWaitsForItsWorkInsteadOfStarting() throws {
    var facts = MissionFacts(
      pause: .init(all: true, individual: nil, waitingReports: 0, reason: "All Missions are paused."),
      members: [.init(party: .lead, activity: .init(launch: .opening))], tasks: [.init(isBrief: true, holder: .lead)])
    #expect(MissionSummary(facts)?.reason == .starting([.lead]))
    facts.members[0].activity.launch = .ready
    let summary = try #require(MissionSummary(facts))
    #expect(summary.state == .problem)
    #expect(summary.text.hasSuffix("The lead waits for the pause to end."))
    facts.pause = nil
    #expect(MissionSummary(facts)?.reason == .starting([.lead]))
  }

  /// The Missions page has one line for the pause of all, and buttons. Agents and the CLI have only `text`.
  @Test func aRowOfThePageSaysOnlyItsOwnPauseAndItsReason() async throws {
    let fixture = try MissionTeamFixture()
    let mission = try await fixture.start(from: fixture.person).mission
    let store = fixture.store
    let reason = try summary(fixture, mission.id).reason.text
    #expect(!reason.isEmpty)
    #expect(try summary(fixture, mission.id).pageText == reason)

    try store.setPaused(true)
    var paused = try summary(fixture, mission.id)
    #expect(paused.text.hasPrefix("All Missions are paused. Only the person can end the pause"))
    #expect(paused.pageText == paused.reason.text && !paused.reason.text.isEmpty)

    try store.setPaused(true, missionID: mission.id)
    paused = try summary(fixture, mission.id)
    #expect(paused.text.hasPrefix("All Missions are paused. The person paused this Mission. Only the person"))
    #expect(paused.pageText == "The person paused this Mission. " + paused.reason.text)

    try store.setPaused(false)
    paused = try summary(fixture, mission.id)
    #expect(paused.text.hasPrefix("The person paused this Mission. Only the person can end the pause"))
    #expect(paused.pageText == "The person paused this Mission. " + paused.reason.text)
    try store.setPaused(false, missionID: mission.id)

    for _ in 1...20 { try store.recordWake(in: mission.id, obligations: ["item"], at: .now) }
    try store.setPaused(true)
    paused = try summary(fixture, mission.id)
    let own = "Prowl paused “\(mission.name)”."
    #expect(paused.text.hasPrefix("All Missions are paused. " + own))
    #expect(paused.pageText.hasPrefix(own))
    #expect(
      paused.pageText.hasSuffix(
        "Check the open tasks before you resume the Mission. " + paused.reason.text))
  }

  @Test func aPauseOutranksAnInterruptionButNotAPersonsDecision() async throws {
    let fixture = try MissionTeamFixture()
    let mission = try await fixture.start(from: fixture.person).mission
    let lead = try fixture.pane(of: "lead", in: mission.id)
    try fixture.store.setPaused(true, missionID: mission.id)
    _ = try await fixture.report("Private result", from: lead)
    #expect(try summary(fixture, mission.id).state == .needsYou)
    let other = try await fixture.start(from: fixture.person, place: .new(.init(repository: "repo"))).mission
    try fixture.store.setPaused(true)
    try fixture.restart()
    #expect(try summary(fixture, mission.id).state == .needsYou)
    let held = try summary(fixture, other.id)
    #expect(held.text.hasPrefix("All Missions are paused"))
    #expect(held.text.hasSuffix(MissionSummary.Reason.interrupted.text))
    try fixture.store.setPaused(false)
    #expect(try summary(fixture, other.id).reason == .interrupted)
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
    #expect(try summary(fixture, parent.id).text == "The lead asks you a question. Read it in Needs You.")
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
