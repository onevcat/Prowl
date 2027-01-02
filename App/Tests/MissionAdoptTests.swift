import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The person gives a Mission whose parent is gone to a different agent (docs-ai 103.037).
@MainActor
struct MissionAdoptTests {
  private let team: MissionTeamFixture
  /// The agent `root` started it.
  private let mission: String
  private let brief: String
  private let root: UUID

  init() async throws {
    team = try MissionTeamFixture()
    root = try team.openAgent("root")
    let payload = try await team.start(from: root)
    mission = payload.mission.id
    brief = try #require(payload.brief)
  }

  private var lead: UUID { get throws { try team.pane(of: "lead", in: mission) } }

  private func adopt(_ id: String? = nil, by agent: String) async throws {
    try team.dispatches.adoptMission(id ?? mission, by: agent, actor: "person")
    await team.queue.flushAll()
  }

  private func ask(_ text: String = "Which one?") async throws -> String {
    let payload = try await team.run(.message(.init(kind: .question, text: text)), from: lead)
      .get(MissionMessagePayload.self)
    return try #require(payload.question?.id)
  }

  /// The lead reads the answer: with an unread item its result cannot be accepted.
  private func reply(_ id: String, from pane: UUID) async throws -> CommandError? {
    let error = await team.run(.reply(.init(id: id, text: "Blue")), from: pane).error
    for item in try team.store.unreadInbox(for: "lead") { _ = try team.store.readInbox(id: item.id, for: "lead") }
    return error
  }

  /// The text of the refusal, or nil.
  private func accept(from pane: UUID) async -> String? {
    await team.run(TaskInput(action: .accept, id: brief, assignment: 1, submission: 1), from: pane).error?.message
  }

  private func parent() throws -> MissionParent? { try team.store.mission(id: mission)?.parent }

  /// The records that a refused or failed adoption must not change.
  private func records() throws -> [[[String]]] {
    try ["missions", "mission_members", "dispatches", "questions", "inbox_items", "events"].map {
      try team.store.database.run("SELECT * FROM \($0) ORDER BY rowid")
    }
  }

  private func expectRefusal(_ refusal: MissionRefusal, by agent: String, of id: String? = nil) async throws {
    let before = try records()
    await #expect(throws: refusal) { try await adopt(id, by: agent) }
    #expect(try records() == before)
  }

  private func lines(in pane: UUID) -> [String] { team.typed.filter { $0.pane == pane }.map(\.line) }

  // MARK: - What moves

  @Test func theNewParentGetsAllThatWaitsInOneNotice() async throws {
    _ = try await team.report("Done", from: lead)
    let question = try await ask()
    team.close(root)
    let next = try team.openAgent("next")
    let record = try #require(try team.store.mission(id: mission))
    let handover = try team.store.handover(of: record)
    #expect(handover.brief == brief && handover.questions == [question])
    #expect(handover.result == .init(id: brief, assignment: 1, submission: 1))
    let log = try team.log(mission)

    try await adopt(by: "next")
    #expect(try parent() == .agent(agentID: "next"))
    #expect(lines(in: next).count == 1)
    let items = try team.store.unreadInbox(for: "next")
    let notice = try #require(items.first { $0.kind == .missionAdopted })
    #expect(items.filter { $0.kind == .missionAdopted }.count == 1 && notice.missionID == mission)
    let body = try #require(try team.store.readInbox(id: notice.id, for: "next")?.body)
    for part in [mission, brief, question, "assignment 1, submission 1"] { #expect(body.contains(part)) }
    #expect(!body.contains("your own Mission"))
    #expect(try team.store.unreadInbox(for: "root").map(\.kind) == [.missionReassigned])
    #expect(try team.log(mission) == log + ["mission.adopted"])

    #expect(try await reply(question, from: next) == nil)
    let refusal = await accept(from: next)
    #expect(refusal == nil)
    #expect(try team.store.mission(id: mission)?.state == .completed)
    let more = MissionAssignInput(target: "lead", mission: mission, prompt: "Next")
    #expect(await team.run(.assign(more), from: next).error == nil)
    let starts = try team.store.database.run(
      """
      SELECT h.agent_id, coalesce(json_extract(h.detail, '$.reason'), '') FROM coordinator_events h
      JOIN events e USING(sequence) WHERE e.record_id = ? AND e.kind = 'mission.started' ORDER BY sequence
      """, [mission])
    #expect(starts == [["root", ""], ["next", "new_task"]])
    let former = try team.store.timeline(.init(agentID: "root"), caller: .person)
    let current = try team.store.timeline(.init(agentID: "next"), caller: .person)
    #expect(former.events?.contains { $0.text == "Next" } == false)
    #expect(current.events?.filter { $0.kind == "dispatch.bound" }.compactMap(\.text) == ["Next"])
  }

  @Test func theFormerParentReadsWhoOwnsTheMission() async throws {
    _ = try await team.report("Done", from: lead)
    let question = try await ask()
    team.close(root)
    let next = try team.openAgent("next")
    try await adopt(by: "next")
    let former = try team.resumeOutside("root")
    let refusals = [
      try await reply(question, from: former),
      await team.run(.message(.init(question: .reply(id: question), text: "Blue")), from: former).error,
      await team.run(.assign(.init(target: "lead", mission: mission, prompt: "More")), from: former).error,
      await team.run(.resume(id: mission), from: former).error,
      await team.run(.close(id: mission), from: former).error,
    ]
    for (index, refusal) in refusals.enumerated() {
      let message = try #require(refusal, "\(index)").message
      #expect(message.contains("no longer the parent") && message.contains(next.uuidString), "\(index): \(message)")
    }
    #expect(await accept(from: former)?.contains("no longer the parent") == true)
    let refusal = await accept(from: next)
    #expect(refusal == nil)
    // An agent that never was the parent gets the usual text.
    let other = try team.openAgent("other")
    #expect(try await reply(question, from: other)?.message.contains("no longer") == false)
  }

  @Test func theFormerParentDoesNotReachTheLeadWithALateReply() async throws {
    let question = try await ask()
    // The result withdraws the question.
    _ = try await team.report("Done", from: lead)
    team.close(root)
    _ = try team.openAgent("next")
    try await adopt(by: "next")
    let former = try team.resumeOutside("root")
    let before = try records()
    let late = MessageInput(question: .reply(id: question), text: "Blue")
    #expect(await team.run(.message(late), from: former).error?.message.contains("no longer the parent") == true)
    #expect(try records() == before)
  }

  @Test func theFormerParentCanGetTheMissionBack() async throws {
    _ = try await team.report("Done", from: lead)
    let question = try await ask()
    team.close(root)
    let next = try team.openAgent("next")
    try await adopt(by: "next")
    team.close(next)
    let former = try team.resumeOutside("root")
    try await adopt(by: "root")
    #expect(try parent() == .agent(agentID: "root"))
    let returned = try team.resumeOutside("next")
    #expect(await accept(from: returned)?.contains(former.uuidString) == true)
    #expect(try await reply(question, from: former) == nil)
    let refusal = await accept(from: former)
    #expect(refusal == nil)
  }

  @Test func onlyTheAnswerMovesToTheNewCoordinatorInHistory() async throws {
    let question = try await ask()
    #expect(await team.run(.message(.init(question: .forward(id: question))), from: root).error == nil)
    let passed = try #require(try team.store.needsYou().first?.id)
    team.close(root)
    _ = try team.openAgent("next")
    try await adopt(by: "next")
    _ = try team.store.replyToQuestion(id: passed, by: CoordinationStore.personID, sender: "The person", text: "Blue")
    let rows = try team.store.database.run(
      """
      SELECT h.agent_id, e.kind FROM coordinator_events h JOIN events e USING(sequence)
      WHERE e.record_id = ? ORDER BY sequence
      """, [passed])
    #expect(rows == [["root", "question.forwarded"], ["next", "question.answered"]])
    // The forwarded question can move back with its answer while the original is still open.
    team.close(try #require(team.store.inboxPane(for: "next")))
    _ = try team.resumeOutside("root")
    try await adopt(by: "root")
    try team.store.dropCoordinatorHistory()
    try team.store.database.run("PRAGMA user_version = 11")
    try team.store.database.migrate()
    let restored = try team.store.database.run(
      """
      SELECT h.agent_id, e.kind FROM coordinator_events h JOIN events e USING(sequence)
      WHERE e.record_id = ? ORDER BY sequence
      """, [passed])
    #expect(restored == [["root", "question.forwarded"]])
  }

  @Test func theNewParentKeepsAQuestionThatTheFormerOnePassedOn() async throws {
    let question = try await ask()
    let forward = MessageInput(question: .forward(id: question))
    #expect(await team.run(.message(forward), from: root).error == nil)
    let passed = try #require(try team.store.needsYou().first?.id)
    team.close(root)
    let next = try team.openAgent("next")
    try await adopt(by: "next")
    _ = try team.store.replyToQuestion(id: passed, by: CoordinationStore.personID, sender: "The person", text: "Blue")
    #expect(try team.store.unreadInbox(for: "next").contains { $0.kind == .reply })
    #expect(try team.store.unreadInbox(for: "root").map(\.kind) == [.missionReassigned])
    #expect(try await reply(question, from: next) == nil)
  }

  /// It read nothing about the change before, so its next command was the first to say so.
  @Test(arguments: [false, true])
  func theFormerParentGetsOneLineWhenItIsBack(isPaused: Bool) async throws {
    team.close(root)
    let next = try team.openAgent("next")
    let needed = try team.store.needsYou().map(\.id)
    try await adopt(by: "next")
    if isPaused { try team.store.setPaused(true, missionID: mission) }
    // Nobody else hears about it.
    #expect(try team.store.unreadInbox(for: "next").map(\.kind) == [.missionAdopted])
    #expect(try team.store.needsYou().map(\.id) == needed && lines(in: next).count == 1)

    let former = try team.resumeOutside("root")
    try team.queue.restoreInbox("root", at: former, moved: [])
    await team.queue.flushAll()
    let item = try #require(try team.store.unreadInbox(for: "root").first)
    #expect(item.kind == .missionReassigned && item.missionID == mission)
    #expect(lines(in: former).count == 1 && lines(in: former)[0].contains(item.id))
    #expect(try team.store.readInbox(id: item.id, for: "root") != nil)

    team.close(former)
    let again = try team.resumeOutside("root")
    try team.queue.restoreInbox("root", at: again, moved: [])
    await team.queue.flushAll()
    #expect(lines(in: again).isEmpty)
  }

  /// Each of them was away for the change that its notice is about.
  @Test func aLaterChangeRetiresTheUnreadNotices() async throws {
    team.close(root)
    let next = try team.openAgent("next")
    try await adopt(by: "next")
    let adopted = try #require(try team.store.unreadInbox(for: "next").first)
    let reassigned = try #require(try team.store.unreadInbox(for: "root").first)
    team.close(next)
    _ = try team.resumeOutside("root")
    try await adopt(by: "root")
    #expect(try team.store.unreadInbox(for: "root").map(\.kind) == [.missionAdopted])
    #expect(try team.store.unreadInbox(for: "next").map(\.kind) == [.missionReassigned])
    for (item, agent) in [(adopted, "next"), (reassigned, "root")] {
      let read = try #require(try team.store.readInbox(id: item.id, for: agent))
      #expect(read.item.historical == true && read.body.contains("new parent again"))
    }
  }

  /// The item needs no action, so the Mission that the former parent is in can report its result.
  @Test func theNoticeOfTheFormerParentIsNoOpenWork() async throws {
    let other = try await team.start(from: team.person, place: .new(.init(repository: "repo"))).mission.id
    let seat = try team.pane(of: "lead", in: other)
    let former = try #require(team.agentID(seat))
    team.close(root)
    try await adopt(by: former)
    team.close(seat)
    _ = try team.openAgent("next")
    try await adopt(by: "next")

    #expect(await team.run(.resume(id: other), from: team.person).error == nil)
    let back = try team.pane(of: "lead", in: other)
    await team.queue.flushAll()
    let unread = try team.store.unreadInbox(for: former)
    let item = try #require(unread.first { $0.kind == .missionReassigned })
    #expect(lines(in: back).contains { $0.contains(item.id) })
    #expect(try team.store.openWorkItems(of: other).isEmpty)
  }

  @Test func theBriefIsOpenWorkOfTheMissionOfTheNewParent() async throws {
    let other = try await team.start(from: team.person, place: .new(.init(repository: "repo"))).mission.id
    let next = try #require(team.agentID(try team.pane(of: "lead", in: other)))
    team.close(root)
    try await adopt(by: next)
    #expect(try team.store.openWorkItems(of: other).contains { $0.id == brief })
    let notice = try #require(try team.store.unreadInbox(for: next).first { $0.kind == .missionAdopted })
    let body = try #require(try team.store.readInbox(id: notice.id, for: next)?.body)
    #expect(body.contains("open work of your own Mission \(other)"))
  }

  @Test func aMissionWithoutABriefMovesToo() async throws {
    _ = try await team.report("Done", from: lead)
    let refusal = await accept(from: root)
    #expect(refusal == nil)
    team.close(root)
    let next = try team.openAgent("next")
    #expect(try team.store.handover(of: #require(try team.store.mission(id: mission))) == .init())
    try await adopt(by: "next")
    let more = MissionAssignInput(target: "lead", mission: mission, prompt: "Next")
    #expect(await team.run(.assign(more), from: next).error == nil)
  }

  @Test func aGateStaysWithTheLead() async throws {
    try team.store.database.run(
      "UPDATE missions SET body = json_set(body, '$.submitGates', json_object('dev', 'stub-review')) WHERE id = ?",
      [mission])
    let task = try await team.assignTask("dev", "One", from: lead)
    let done = TaskInput(action: .done, id: task, assignment: 1, summary: "Report")
    #expect(await team.run(done, from: try team.pane(of: "dev-1", in: mission)).error == nil)
    team.close(root)
    let next = try team.openAgent("next")
    try await adopt(by: "next")
    let former = try team.resumeOutside("root")
    let cancel = TaskInput(action: .gate, id: task, assignment: 1, submission: 1, gate: .cancel, attempt: 1)
    for pane in [former, next] { #expect(await team.run(cancel, from: pane).error != nil) }
    #expect(try team.store.latestGate(task)?.state == .queued)
    #expect(await team.run(cancel, from: try lead).error == nil)
    #expect(try team.store.latestGate(task)?.state == .cancelled)
  }

  // MARK: - Who can be the parent

  @Test func aParentThatIsBackKeepsTheMission() async throws {
    _ = try team.openAgent("next")
    try await expectRefusal(.parentNotGone(mission), by: "next")
    team.close(root)
    _ = try team.resumeOutside("root")
    try await expectRefusal(.parentNotGone(mission), by: "next")
    #expect(try parent() == .agent(agentID: "root"))
  }

  @Test func aRunningResumeKeepsTheMission() async throws {
    _ = try team.openAgent("next")
    team.close(root)
    team.store.resumingMissions = [mission]
    try await expectRefusal(.parentNotGone(mission), by: "next")
  }

  @Test func aMissionOfThePersonHasNoParentToReplace() async throws {
    let own = try await team.start(from: team.person, place: .new(.init(repository: "repo"))).mission.id
    _ = try team.openAgent("next")
    try await expectRefusal(.parentNotGone(own), by: "next", of: own)
  }

  @Test func theNewParentIsLiveWithASession() async throws {
    team.close(root)
    _ = try team.openAgent("no-session", sessionID: nil)
    team.close(try team.openAgent("gone"))
    for agent in ["no-session", "gone", "unknown"] { try await expectRefusal(.parentNotDurable, by: agent) }
  }

  @Test func theNewParentIsNotInTheTree() async throws {
    let child = try await team.start(from: lead, place: .new(.init(repository: "repo"))).mission.id
    let below = try team.pane(of: "lead", in: child)
    team.close(root)
    for pane in [try lead, below] {
      try await expectRefusal(.parentInTree(mission), by: try #require(team.agentID(pane)))
    }
  }

  @Test func theWholeTreeStaysInsideTheDepth() async throws {
    // The coordinator, its Mission and the child are three levels.
    _ = try await team.start(from: lead, place: .new(.init(repository: "repo")))
    let other = try await team.start(from: team.person, place: .new(.init(repository: "repo"))).mission.id
    team.close(root)
    let otherLead = try #require(team.agentID(try team.pane(of: "lead", in: other)))
    _ = try team.openAgent("next")
    try await adopt(by: "next")
    #expect(try parent() == .agent(agentID: "next"))
    team.close(try #require(team.store.inboxPane(for: "next")))
    // The other Mission is one level, as a coordinator is, so its lead can have the tree too.
    try await adopt(by: otherLead)
    #expect(try parent() == .agent(agentID: otherLead))

    let deep = try team.openAgent("deep")
    let top = try await team.start(from: deep, place: .new(.init(repository: "repo"))).mission.id
    team.close(try team.pane(of: "lead", in: other))
    let tooDeep = try #require(team.agentID(try team.pane(of: "lead", in: top)))
    try await expectRefusal(.depthLimit, by: tooDeep)
  }

  @Test func aClosedMissionStaysWithItsParent() async throws {
    try team.store.closeMissions([mission], actor: "app")
    team.close(root)
    _ = try team.openAgent("next")
    try await expectRefusal(.wrongState(.closed), by: "next")
  }

  @Test func aClosedMissionDoesNotOpenBelowTheDepth() async throws {
    let child = try await team.start(from: lead, place: .new(.init(repository: "repo"))).mission.id
    try #require(team.closer).forceClose([#require(try team.store.mission(id: child))])
    team.close(root)
    let top = try await team.start(from: team.openAgent("top"), place: .new(.init(repository: "repo"))).mission.id
    let topLead = try team.pane(of: "lead", in: top)
    // The coordinator, its Mission and this one are three levels. The closed child does not count.
    try await adopt(by: try #require(team.agentID(topLead)))
    let before = try records()
    let error = try #require(await team.run(.reopen(id: child), from: team.person).error)
    #expect(error.code == CLIErrorCode.missionLimit && error.message.contains("parent Mission \(mission) got"))
    #expect(try records() == before)

    team.close(topLead)
    _ = try team.openAgent("next")
    try await adopt(by: "next")
    #expect(await team.run(.reopen(id: child), from: team.person).error == nil)
    #expect(try team.store.mission(id: child)?.state == .running)
  }

  // MARK: - A brief that waits for the start of the lead

  @Test(arguments: [MissionAssignInput.Session.new, .resume], [true, false])
  func aBriefDoesNotGoToTheFormerParent(session: MissionAssignInput.Session, adopts: Bool) async throws {
    _ = try await team.report("Done", from: lead)
    #expect(await accept(from: root) == nil)
    team.close(try lead)
    team.close(root)
    _ = try team.openAgent("next")
    let places = try team.store.missionPanesInUse()
    let tasks = try team.tasks(mission).count
    // The result that it accepted already.
    let old = try team.store.unreadInbox(for: "root")
    #expect(old.allSatisfy { $0.task?.id == brief })
    team.holdsPreparations = true
    let input = MissionAssignInput(target: "lead", mission: mission, prompt: "Next", session: session)
    let work = await team.runToPreparation(.assign(input), from: team.person)
    if adopts { try await adopt(by: "next") }
    team.finishPreparation(succeeds: true)
    let reply = await work.value
    team.holdsPreparations = false
    guard adopts else {
      #expect(reply.error == nil)
      return
    }
    #expect(reply.error?.code == CLIErrorCode.missionStateConflict)
    #expect(reply.error?.message.contains("got a new parent") == true)
    #expect(try team.tasks(mission).count == tasks)
    #expect(try team.store.unreadInbox(for: "root").filter { $0.kind != .missionReassigned } == old)
    // A new session starts with its brief. A resumed one runs already, and only the brief is refused.
    #expect(try team.store.missionPanesInUse() == places + (session == .resume ? 1 : 0))

    let again = MissionAssignInput(
      target: "lead", mission: mission, prompt: "Next", session: session == .new ? .new : nil)
    #expect(await team.run(.assign(again), from: team.person).error == nil)
    let result = try await team.report("Second", from: lead)
    #expect(try team.store.unreadInbox(for: "next").contains { $0.task?.id == result.task })
  }

  // MARK: - Restart, faults and pauses

  @Test func afterAQuitTheNewAgentDecidesOnTheOldResult() async throws {
    _ = try await team.report("Done", from: lead)
    let question = try await ask()
    try team.restart()
    // The person opened a new agent and not the old one.
    let next = try team.openAgent("next")
    #expect(await accept(from: next) != nil)
    try await adopt(by: "next")
    try team.restart()
    let again = try team.resumeOutside("next")
    #expect(try parent() == .agent(agentID: "next"))
    #expect(try await reply(question, from: again) == nil)
    let refusal = await accept(from: again)
    #expect(refusal == nil)
    let former = try team.resumeOutside("root")
    #expect(await accept(from: former)?.contains("no longer the parent") == true)
  }

  @Test(arguments: ["mission.adopted", "inbox"])
  func aFailedWriteChangesNothing(step: String) async throws {
    _ = try await team.report("Done", from: lead)
    _ = try await ask()
    team.close(root)
    let next = try team.openAgent("next")
    let trigger =
      step == "inbox"
      ? "BEFORE INSERT ON inbox_items" : "BEFORE INSERT ON events WHEN NEW.kind = 'mission.adopted'"
    try team.store.database.run("CREATE TRIGGER refuse \(trigger) BEGIN SELECT RAISE(ABORT, 'full'); END")
    let before = try records()
    await #expect(throws: (any Error).self) { try await adopt(by: "next") }
    #expect(try records() == before)
    #expect(lines(in: next).isEmpty)
    try team.store.database.run("DROP TRIGGER refuse")
    try await adopt(by: "next")
    let refusal = await accept(from: next)
    #expect(refusal == nil)
  }

  @Test(arguments: [false, true])
  func theNoticeWaitsForThePause(ofNewParent: Bool) async throws {
    let other = try await team.start(from: team.person, place: .new(.init(repository: "repo"))).mission.id
    let next = try team.pane(of: "lead", in: other)
    team.close(root)
    await team.queue.flushAll()
    let before = lines(in: next).count
    let paused = ofNewParent ? other : mission
    try team.store.setPaused(true, missionID: paused)
    try await adopt(by: #require(team.agentID(next)))
    #expect(lines(in: next).count == before)
    try team.store.setPaused(false, missionID: paused)
    await team.queue.flushAll()
    await team.queue.flushAll()
    #expect(lines(in: next).count == before + 1)
  }

  /// The next automatic pause is news for the new parent only.
  @Test func theNewParentGetsTheAutomaticPause() async throws {
    team.close(root)
    _ = try team.openAgent("next")
    try await adopt(by: "next")
    for index in 1...20 { try team.store.recordWake(in: mission, obligations: ["item-\(index)"], at: .now) }
    #expect(team.store.pauses.automatic.contains(mission))
    func notices(_ agent: String) throws -> Int {
      try team.store.unreadInbox(for: agent).count { $0.kind == .missionPaused }
    }
    #expect(try notices("next") == 1 && notices("root") == 0)
  }

  // MARK: - The sheet

  private var desk: MissionAdoptionDesk { .init(tasks: team.dispatches) }

  @Test func theSheetSaysWhatMovesAndWhoCanBeTheParent() async throws {
    _ = try await team.report("Done", from: lead)
    _ = try await ask()
    let next = try team.openAgent("next")
    _ = try team.openAgent("unknown", sessionID: nil)
    // The parent is there, so nobody can take its place.
    #expect(desk.offer(for: mission)?.candidates.isEmpty == true)
    team.close(root)
    let offer = try #require(desk.offer(for: mission))
    // Not the lead: it is in the Mission.
    #expect(offer.candidates.map(\.id) == ["next"] && offer.candidates[0].surfaceID == next)
    #expect(offer.brief == "Ship it" && offer.handover.brief == brief)
    #expect(offer.moves.count == 4 && offer.moves[1].contains("Ship it"))
    #expect(offer.moves[2].hasPrefix("1 result") && offer.moves[3].hasPrefix("1 question"))
    #expect(try parent() == .agent(agentID: "root"))
    #expect(desk.adopt(offer, by: "next") == nil)
    #expect(try parent() == .agent(agentID: "next"))
    #expect(try team.log(mission).last == "mission.adopted")
  }

  @Test func theSheetNamesTheMissionsBelow() async throws {
    let child = try await team.start(from: lead, place: .new(.init(repository: "repo"))).mission
    team.close(root)
    _ = try team.openAgent("next")
    let offer = try #require(desk.offer(for: mission))
    #expect(offer.handover.childMissions == [.init(id: child.id, name: child.name)])
    #expect(offer.moves.count == 5 && offer.moves[1].contains(child.name))
    try team.store.closeMissions([child.id], actor: "app")
    // The person confirmed a different tree.
    #expect(desk.adopt(offer, by: "next")?.contains("changed") == true)
    #expect(desk.offer(for: mission)?.moves.count == 4)

    let input = MissionStartInput(
      seats: [.init(name: "lead", profile: "P")], place: .new(.init(repository: "repo")), brief: "Again",
      name: child.name)
    let again = try await team.run(.start(input), from: lead).get(MissionStartPayload.self).mission
    #expect(again.name == child.name && again.id != child.id)
    #expect(desk.adopt(offer, by: "next")?.contains("changed") == true)
    #expect(try parent() == .agent(agentID: "root"))
  }

  /// The person decided about other work than the one that would move now.
  @Test func nothingMovesWhenTheWorkChangedSinceTheSheetOpened() async throws {
    team.close(root)
    _ = try team.openAgent("next")
    let offer = try #require(desk.offer(for: mission))
    _ = try await ask()
    let before = try records()
    #expect(desk.adopt(offer, by: "next")?.contains("changed") == true)
    #expect(try records() == before)
    let current = try #require(desk.offer(for: mission))
    #expect(current.handover.questions.count == 1 && desk.adopt(current, by: "next") == nil)
  }

  @Test func nothingMovesWhenTheParentCameBackSinceTheSheetOpened() throws {
    team.close(root)
    _ = try team.openAgent("next")
    let offer = try #require(desk.offer(for: mission))
    _ = try team.resumeOutside("root")
    let before = try records()
    #expect(desk.adopt(offer, by: "next")?.contains("is back") == true)
    // The sheet must not ask for one more agent then.
    #expect(offer.isParentGone && desk.offer(for: mission)?.isParentGone == false)
    #expect(try records() == before)
  }
}
