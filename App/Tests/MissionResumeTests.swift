import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// `prowl mission resume` (docs-ai 103.037), with a real store that restarts.
@MainActor
struct MissionResumeTests {
  /// The agent `root` started `mission`. Its lead has `dev-1` and `dev-2`, and started `child` with a `dev-1`.
  private struct Tree {
    let team: MissionTeamFixture
    let mission: String
    let child: String
    /// The tasks of `dev-1` and `dev-2`.
    let tasks: [String]

    @MainActor
    init() async throws {
      team = try MissionTeamFixture()
      mission = try await team.start(from: team.openAgent("root")).mission.id
      let lead = try team.pane(of: "lead", in: mission)
      var tasks = [try await team.assignTask("dev", "One", from: lead)]
      let more = MissionAssignInput(target: "dev", prompt: "Two", session: .new)
      tasks.append(try #require(try await team.run(.assign(more), from: lead).get(MissionAssignPayload.self).task))
      self.tasks = tasks
      child = try await team.start(from: lead, place: .new(.init(repository: "repo"))).mission.id
      _ = try await team.assign("dev", "Three", from: team.pane(of: "lead", in: child))
      await team.queue.flushAll()
    }

    @MainActor
    func resume(_ id: String? = nil, from pane: UUID? = nil) async throws -> MissionResumePayload {
      let payload = try await team.run(.resume(id: id ?? mission), from: pane ?? team.person)
        .get(MissionResumePayload.self)
      await team.queue.flushAll()
      return payload
    }

    /// The named Mission has no lead at the end. The error has the whole result.
    @MainActor
    func failedResume(
      _ id: String? = nil, code: String = CLIErrorCode.missionMemberUnavailable
    ) async throws -> MissionResumePayload {
      let error = try #require(await team.run(.resume(id: id ?? mission), from: team.person).error)
      #expect(error.code == code)
      await team.queue.flushAll()
      return try #require(error.details).decode(as: MissionResumePayload.self)
    }

    @MainActor
    func agentID(_ name: String, in id: String? = nil) throws -> String {
      try #require(try team.store.missionMembers(of: id ?? mission).first { $0.name == name }?.agentID)
    }

    @MainActor
    func states(_ id: String? = nil) throws -> [String: MissionMemberState] {
      try team.store.missionMembers(of: id ?? mission).reduce(into: [:]) { $0[$1.name] = $1.state }
    }

    @MainActor
    func state(_ id: String? = nil) throws -> MissionState? { try team.store.mission(id: id ?? mission)?.state }

    /// The members whose interrupted task continues without the giver.
    @MainActor
    func resuming() async throws -> [String: Bool] {
      let status = try await team.run(.status(id: mission), from: team.person).get(MissionStatusPayload.self)
      return status.missions[0].tasks.reduce(into: [:]) { result, task in
        if let member = task.member, let resuming = task.resuming { result[member] = resuming }
      }
    }

    /// The lines that the current pane of the member got.
    @MainActor
    func lines(_ name: String, in id: String? = nil) throws -> [String] {
      let pane = try team.pane(of: name, in: id ?? mission)
      return team.typed.filter { $0.pane == pane }.map(\.line)
    }
  }

  private func results(_ mission: MissionResumePayload.Mission?) -> [String: MissionResumePayload.Result] {
    (mission?.members ?? []).reduce(into: [:]) { $0[$1.name] = $1.result }
  }

  // MARK: - The tree

  @Test(arguments: [false, true])
  func aTreeResumeKeepsThePauseOfEachBranch(all: Bool) async throws {
    let tree = try await Tree()
    let team = tree.team
    try team.store.setPaused(true, missionID: tree.child)
    try team.store.setPaused(all)
    let holder = try tree.agentID("lead", in: tree.child)
    team.sessionless = [holder]
    try team.restart()
    let payload = try await tree.resume()
    #expect(results(payload.missions.last) == ["lead": .newSession, "dev-1": .resumed])
    #expect(payload.missions.first?.pause?.all == (all ? true : nil))
    #expect(payload.missions.last?.pause?.individual == .person)
    #expect(payload.missions.last?.pause?.all == all)
    let replacement = try #require(team.launches.last { $0.restartedAgentID == holder })
    let line = try #require(replacement.firstText)
    #expect(line.contains("paused") && !line.contains("prowl task") && !line.contains("Ship it"))
    let notice = try #require(
      try team.store.unreadInbox(for: tree.agentID("lead")).first { $0.kind == .memberNewSession })
    #expect(notice.missionID == tree.child && notice.state == .queued)
    #expect(try tree.lines("lead", in: tree.child).isEmpty)
    #expect(try tree.lines("dev-1", in: tree.child).isEmpty)
    #expect(try tree.lines("dev-2").isEmpty == all)
    try team.store.setPaused(false)
    await team.queue.flushAll()
    #expect(try tree.lines("lead", in: tree.child).isEmpty)
    #expect(try !tree.lines("dev-2").isEmpty)
    try team.store.setPaused(false, missionID: tree.child)
    await team.queue.flushAll()
    await team.queue.flushAll()
    #expect(try tree.lines("lead", in: tree.child).count == 1)
    #expect(try tree.lines("dev-1", in: tree.child).count == 1)
    #expect(try tree.lines("lead").count { $0.contains(notice.id) } == 1)
  }

  @Test(arguments: [false, true])
  func aTreeShowsTheFinalPauseEvenWhenTheLeadFails(paused: Bool) async throws {
    let tree = try await Tree()
    let team = tree.team
    let lead = try tree.agentID("lead")
    team.failingResumes = [lead]
    try team.store.setPaused(!paused)
    try team.restart()
    team.duringResume = { id, _ in
      if id == "root" { try? team.store.setPaused(paused) }
    }
    let result = try await tree.failedResume()
    #expect(result.missions.count == 2)
    #expect(result.missions.allSatisfy { $0.pause?.all == (paused ? true : nil) })
    let problem = try #require(result.missions.first?.members.first?.problem)
    #expect(problem.contains("After the pause ends") == paused)
    #expect(problem.contains("--new"))
  }

  @Test func theWholeTreeComesBackFromTheTop() async throws {
    let tree = try await Tree()
    let team = tree.team
    // The lead read this submission and did not decide.
    let dev = try team.pane(of: "dev-1", in: tree.mission)
    #expect(
      await team.run(TaskInput(action: .done, id: tree.tasks[0], assignment: 1, summary: "ok"), from: dev).error == nil)
    let lead = try team.pane(of: "lead", in: tree.mission)
    for item in try team.store.unreadInbox(for: tree.agentID("lead")) {
      _ = try team.store.readInbox(id: item.id, for: tree.agentID("lead"))
    }
    _ = try await team.read(tree.tasks[0], from: lead)
    let agents = try ["lead", "dev-1", "dev-2"].map { try tree.agentID($0) }
    try team.restart()
    #expect(try tree.state() == .interrupted && tree.state(tree.child) == .interrupted)

    // The command names the lowest Mission.
    let payload = try await tree.resume(tree.child)
    #expect(payload.coordinator?.agentID == "root" && payload.coordinator?.result == .resumed)
    #expect(team.resumedCoordinators == ["root"])
    #expect(payload.missions.map(\.id) == [tree.mission, tree.child])
    #expect(results(payload.missions.first) == ["lead": .resumed, "dev-1": .resumed, "dev-2": .resumed])
    #expect(results(payload.missions.last) == ["lead": .resumed, "dev-1": .resumed])
    #expect(payload.missions.allSatisfy { $0.parent.gone == nil && $0.problem == nil && $0.state == .running })
    #expect(try ["lead", "dev-1", "dev-2"].map { try tree.agentID($0) } == agents)
    #expect(team.launches.suffix(5).first?.resume?.agentID == agents[0])

    let digest = try #require(try tree.lines("lead").first)
    #expect(digest.contains("Decide task \(tree.tasks[0]) (assignment 1, submission 1)"))
    // The tree starts this member too, so the lead must not.
    #expect(!digest.contains("Interrupted task"))
    #expect(digest.contains("Task \(tree.tasks[1]) needs nothing from you: dev-2 starts again and continues it."))
    let line = try #require(try tree.lines("dev-2").first)
    #expect(line.contains("prowl task read \(tree.tasks[1])") && line.contains("This work was interrupted."))
    // It has no open task.
    #expect(try tree.lines("dev-1").isEmpty)
  }

  @Test func aSecondCommandStartsNothing() async throws {
    let tree = try await Tree()
    try tree.team.restart()
    _ = try await tree.resume()
    let (launches, typed) = (tree.team.launches.count, tree.team.typed.count)
    let payload = try await tree.resume()
    #expect(payload.coordinator == nil)
    #expect(payload.missions.flatMap(\.members).map(\.result) == Array(repeating: .live, count: 5))
    #expect(tree.team.launches.count == launches && tree.team.typed.count == typed)
    #expect(try tree.team.store.mission(id: tree.mission)?.membersAtQuit.isEmpty == true)
  }

  @Test func onlyTheMembersOfTheQuitComeBack() async throws {
    let tree = try await Tree()
    let team = tree.team
    team.close(try team.pane(of: "dev-1", in: tree.mission))
    try team.restart()
    // A second quit does not lose the list.
    try team.restart()
    let payload = try await tree.resume()
    #expect(results(payload.missions.first) == ["lead": .resumed, "dev-1": .gone, "dev-2": .resumed])
    #expect(payload.missions[0].members[1].problem?.contains("prowl mission assign dev-1 --resume") == true)
    // The lead has to know about this one.
    #expect(try tree.lines("lead").first?.contains("Interrupted task \(tree.tasks[0])") == true)
  }

  @Test func aCompletedMissionStaysCompleted() async throws {
    let tree = try await Tree()
    let team = tree.team
    let root = try #require(team.store.inboxPane(for: "root"))
    let brief = try #require(try team.tasks(tree.mission).first { $0.brief }?.id)
    let lead = try team.pane(of: "lead", in: tree.mission)
    let forced = MissionReportInput(kind: .result, outcome: .succeeded, summary: "Done", force: true)
    #expect(await team.run(.report(forced), from: lead).error == nil)
    for task in tree.tasks {
      #expect(await team.run(TaskInput(action: .cancel, id: task, assignment: 1), from: lead).error == nil)
    }
    try team.store.database.transaction {
      try team.store.setState(.completed, of: tree.mission, actor: "test")
    }
    _ = (root, brief)
    try team.restart()
    let payload = try await tree.resume(tree.child)
    // Its lead gets the reports of the child. Nothing waits for the others.
    #expect(results(payload.missions.first) == ["lead": .resumed])
    #expect(try tree.state() == .completed && tree.state(tree.child) == .running)
    #expect(try tree.states() == ["lead": .live, "dev-1": .gone, "dev-2": .gone])
  }

  // MARK: - A session that cannot continue

  @Test func aMemberWithOpenWorkGetsANewSession() async throws {
    let tree = try await Tree()
    let team = tree.team
    let lead = try team.pane(of: "lead", in: tree.mission)
    let dev = try team.pane(of: "dev-1", in: tree.mission)
    #expect(
      await team.run(TaskInput(action: .done, id: tree.tasks[0], assignment: 1, summary: "ok"), from: dev).error == nil)
    try await team.decide(.accept, tree.tasks[0], assignment: 1, submission: 1, from: lead)
    team.sessionless = try [tree.agentID("dev-1"), tree.agentID("dev-2")]
    try team.restart()
    let payload = try await tree.resume()
    #expect(results(payload.missions.first) == ["lead": .resumed, "dev-1": .gone, "dev-2": .newSession])
    #expect(payload.missions[0].members[1].problem?.contains("no open work") == true)
    #expect(payload.missions[0].members[2].continued == [tree.tasks[1]])
    #expect(try tree.lines("dev-2").contains { $0.contains(tree.tasks[1]) && $0.contains("was interrupted") })
    let items = try team.store.unreadInbox(for: tree.agentID("lead")).filter { $0.kind == .memberNewSession }
    #expect(items.count == 1 && items[0].wake)
    let body = try #require(try team.store.readInbox(id: items[0].id, for: tree.agentID("lead"))?.body)
    #expect(body.contains("Member dev-2") && body.contains(tree.tasks[1]))
  }

  /// The person reads the result of the command. Only a lead that is gone needs the person.
  @Test func thePersonGetsNoItemAboutANewSession() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person, brief: "Ship it").mission.id
    let lead = try #require(try team.store.missionMembers(of: mission).first?.agentID)
    func kinds() throws -> [String] {
      try team.store.database.run(
        "SELECT json_extract(header, '$.kind') FROM inbox_items WHERE agent_id = ?", [CoordinationStore.personID]
      ).map { $0[0] }
    }
    team.failingResumes = [lead]
    try team.restart()
    #expect(await team.run(.resume(id: mission), from: team.person).error != nil)
    #expect(try kinds() == ["member_gone"])
    (team.failingResumes, team.sessionless) = ([], [lead])
    let payload = try await team.run(.resume(id: mission), from: team.person).get(MissionResumePayload.self)
    #expect(results(payload.missions.first) == ["lead": .newSession])
    #expect(try kinds() == ["member_gone"])
  }

  /// One cause makes one item. A lead that ran again and is gone again is a new cause.
  @Test func thePersonGetsOneItemForEachTimeThatTheLeadIsGone() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person, brief: "Ship it").mission.id
    let lead = try #require(try team.store.missionMembers(of: mission).first?.agentID)
    func items() throws -> Int {
      try team.store.database.run(
        "SELECT 1 FROM inbox_items WHERE agent_id = ? AND json_extract(header, '$.kind') = 'member_gone'",
        [CoordinationStore.personID]
      ).count
    }
    team.failingResumes = [lead]
    try team.restart()
    for _ in 0..<2 {
      #expect(await team.run(.resume(id: mission), from: team.person).error != nil)
      #expect(try items() == 1)
    }
    team.failingResumes = []
    _ = try await team.run(.resume(id: mission), from: team.person).get(MissionResumePayload.self)
    team.close(try team.pane(of: "lead", in: mission))
    #expect(try items() == 2)
  }

  @Test func aLeadWithNothingToDoDoesNotStart() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    team.sessionless = ["lead"]
    try team.restart()
    let launches = team.launches.count
    let error = try #require(await team.run(.resume(id: mission), from: team.person).error)
    let payload = try #require(error.details).decode(as: MissionResumePayload.self)
    #expect(payload.missions.first?.members.first?.result == .gone && payload.missions.first?.problem != nil)
    #expect(team.launches.count == launches)
    #expect(try team.store.mission(id: mission)?.state == .interrupted)
  }

  // MARK: - A start that fails

  @Test func allPlacesOrNone() async throws {
    let tree = try await Tree()
    let team = tree.team
    try team.restart()
    // Four places are free, and the tree needs five.
    let other = try await team.start(from: team.person, place: .new(.init(repository: "repo"))).mission.id
    while try team.store.missionPanesInUse() < MissionLimits.live - 4 {
      _ = try team.store.reserve([.pane(detail: "")], in: other)
    }
    let launches = team.launches.count
    #expect(await team.run(.resume(id: tree.mission), from: team.person).error?.code == CLIErrorCode.missionLimit)
    #expect(team.launches.count == launches && team.resumedCoordinators.isEmpty)
    #expect(try tree.states().values.allSatisfy { $0 == .gone } && tree.state() == .interrupted)
  }

  @Test func aLeadThatFailsKeepsTheMissionsBelowItGone() async throws {
    let tree = try await Tree()
    let team = tree.team
    team.failingResumes = [try tree.agentID("lead")]
    try team.restart()
    let payload = try await tree.failedResume()
    #expect(results(payload.missions.first) == ["lead": .failed, "dev-1": .gone, "dev-2": .gone])
    #expect(payload.missions[1].problem != nil && payload.missions[1].members.isEmpty)
    #expect(try tree.state() == .interrupted && tree.state(tree.child) == .interrupted)
    #expect(try team.store.missionPanesInUse() == 0)
    // The coordinator is there, and only this item tells it.
    #expect(try team.store.unreadInbox(for: "root").contains { $0.kind == .memberGone })
    team.failingResumes = []
    #expect(try await tree.resume().missions.flatMap(\.members).allSatisfy { $0.result == .resumed })
  }

  @Test func aMemberThatFailsStaysGoneAloneAndCanTryAgain() async throws {
    let tree = try await Tree()
    let team = tree.team
    team.failingResumes = [try tree.agentID("dev-1")]
    try team.restart()
    let payload = try await tree.resume()
    #expect(results(payload.missions.first) == ["lead": .resumed, "dev-1": .failed, "dev-2": .resumed])
    #expect(payload.missions[1].members.allSatisfy { $0.result == .resumed })
    let notice = try team.store.unreadInbox(for: tree.agentID("lead")).filter { $0.kind == .memberGone }
    #expect(notice.count == 1)
    // The member does not start any more, so the lead must not wait for it.
    #expect(try await tree.resuming() == [:])
    #expect(try team.store.interruptedTasks(givenBy: tree.agentID("lead")).map(\.startingMember) == [nil])
    team.failingResumes = []
    #expect(try results(await tree.resume().missions.first) == ["lead": .live, "dev-1": .resumed, "dev-2": .live])
  }

  @Test func aLeadThatClosesBeforeItsSessionLeavesTheMissionInterrupted() async throws {
    let tree = try await Tree()
    let team = tree.team
    let lead = try tree.agentID("lead")
    try team.restart()
    team.duringResume = { id, pane in if id == lead { team.close(pane) } }
    let payload = try await tree.failedResume()
    #expect(results(payload.missions.first) == ["lead": .failed, "dev-1": .gone, "dev-2": .gone])
    #expect(payload.missions[0].state == .interrupted)
    #expect(try tree.state() == .interrupted && tree.state(tree.child) == .interrupted)
    #expect(try team.log(tree.mission).last { $0.hasPrefix("mission.") } == "mission.resume_failed")
    let status = try await team.run(.status(id: tree.mission), from: team.person).get(MissionStatusPayload.self)
    #expect(status.missions[0].summary?.reason == MissionSummary.Reason.leadLeftResume.text)
    #expect(try team.store.missionPanesInUse() == 0)
    team.duringResume = { _, _ in }
    #expect(try await tree.resume().missions.flatMap(\.members).allSatisfy { $0.result == .resumed })
    #expect(try tree.state() == .running)
  }

  /// The person closes the pane of the lead while the resume waits for another member.
  @Test func aLeadThatLeavesWhileTheOthersStartKeepsTheMissionsBelowItGone() async throws {
    let tree = try await Tree()
    let team = tree.team
    let dev = try tree.agentID("dev-1")
    try team.restart()
    team.duringResume = { id, _ in
      if id == dev, let lead = try? team.pane(of: "lead", in: tree.mission) { team.close(lead) }
    }
    let payload = try await tree.failedResume()
    #expect(results(payload.missions.first) == ["lead": .failed, "dev-1": .resumed, "dev-2": .resumed])
    #expect(try tree.state() == .interrupted)
    #expect(payload.missions[0].members[0].target == nil)
    #expect(payload.missions[1].problem != nil && payload.missions[1].members.isEmpty)
    #expect(try tree.states(tree.child).values.allSatisfy { $0 == .gone })
    #expect(try team.store.missionPanesInUse() == 2)
  }

  @Test func aCloseDuringTheResumeIsNotUndone() async throws {
    let tree = try await Tree()
    let team = tree.team
    // `dev-1` gets a new session, and the Mission closes while `dev-2` waits.
    let dev = try tree.agentID("dev-2")
    team.sessionless = [try tree.agentID("dev-1")]
    try team.restart()
    team.duringResume = { id, _ in
      guard id == dev else { return }
      #expect(throws: Never.self) {
        try team.closer?.forceClose([tree.child, tree.mission].compactMap { try team.store.mission(id: $0) })
      }
    }
    let payload = try await tree.failedResume(code: CLIErrorCode.missionStateConflict)
    #expect(payload.missions[0].state == .closed && payload.missions[0].problem?.contains("closed") == true)
    #expect(payload.missions.flatMap(\.members).isEmpty)
    for id in [tree.mission, tree.child] {
      #expect(try team.store.mission(id: id)?.membersAtQuit.isEmpty == true)
    }
    let refusal = await team.run(.resume(id: tree.mission), from: team.person).error
    #expect(refusal?.message.contains("prowl mission reopen \(tree.mission)") == true)
    #expect(try team.store.missionPanesInUse() == 0)
    let kinds = try ["root", tree.agentID("lead")].flatMap { try team.store.unreadInbox(for: $0).map(\.kind) }
    #expect(!kinds.contains(.memberGone) && !kinds.contains(.memberNewSession))
  }

  /// The member looks the same before the old command and after the reopen: it is gone and has no launch.
  @Test func anOldFailureDoesNotChangeAMissionThatOpenedAgain() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    _ = try await team.assign("dev", "One", from: team.pane(of: "lead", in: mission))
    let lead = try #require(try team.store.missionMembers(of: mission).first?.agentID)
    try team.restart()
    team.duringResume = { id, _ in if id == lead { team.holdsPreparations = true } }
    let first = await team.runToPreparation(.resume(id: mission), from: team.person)
    try #require(team.closer).forceClose([#require(try team.store.mission(id: mission))])
    team.duringResume = { _, _ in }
    team.holdsPreparations = false
    #expect(await team.run(.reopen(id: mission), from: team.person).error == nil)
    func members() throws -> [MissionMemberState] { try team.store.missionMembers(of: mission).map(\.state) }
    #expect(try members() == [.live, .gone])
    team.finishPreparation(succeeds: true)
    let error = try #require(await first.value.error)
    #expect(error.code == CLIErrorCode.missionStateConflict)
    let payload = try #require(error.details).decode(as: MissionResumePayload.self)
    // The lead runs because of the reopen, so the old command says nothing about it.
    #expect(payload.missions.flatMap(\.members).isEmpty)
    #expect(payload.missions[0].problem?.contains("prowl mission status \(mission)") == true)
    #expect(try team.store.mission(id: mission)?.membersAtQuit.isEmpty == true)
    #expect(try members() == [.live, .gone] && team.store.mission(id: mission)?.state == .running)
  }

  /// `assign lead --resume` waits before its launch, so the lead has a place and no pane.
  @Test(arguments: [false, true])
  func aLeadThatStartsWithoutAPaneHoldsItsTree(_ namesTheChild: Bool) async throws {
    let tree = try await Tree()
    let team = tree.team
    try team.restart()
    team.holdsPreparations = true
    let input = MissionAssignInput(target: "lead", mission: tree.mission, session: .resume)
    let first = await team.runToPreparation(.assign(input), from: team.person)
    let launches = team.launches.count
    let id = namesTheChild ? tree.child : tree.mission
    let refusal = await team.run(.resume(id: id), from: team.person).error
    #expect(refusal?.message == "A different command was starting the Mission \(id) when this one began. Try again.")
    let payload = try await tree.failedResume(id)
    #expect(results(payload.missions.first) == ["lead": .waiting, "dev-1": .gone, "dev-2": .gone])
    #expect(payload.missions[0].problem != nil && payload.missions[1].problem != nil)
    #expect(team.launches.count == launches)
    #expect(try team.store.missionPanesInUse() == 1)
    team.holdsPreparations = false
    team.finishPreparation(succeeds: false)
    #expect(await first.value.error != nil)
    #expect(try team.store.missionPanesInUse() == 0)
    #expect(try await tree.resume().missions.flatMap(\.members).allSatisfy { $0.result == .resumed })
  }

  /// The start of the lead ends while this command waits for the coordinator. The command still fails, and the line of
  /// the lead says what happened.
  @Test(arguments: [true, false])
  func aStartOfAnotherCommandThatEndsFirstIsStillItsStart(succeeds: Bool) async throws {
    let tree = try await Tree()
    let team = tree.team
    try team.restart()
    team.holdsPreparations = true
    let input = MissionAssignInput(target: "lead", mission: tree.mission, session: .resume)
    let first = await team.runToPreparation(.assign(input), from: team.person)
    team.holdsResumes = ["root"]
    let second = Task { await team.run(.resume(id: tree.mission), from: team.person) }
    for _ in 0..<1_000 where team.heldResumes.isEmpty { await Task.yield() }
    team.holdsPreparations = false
    team.finishPreparation(succeeds: succeeds)
    #expect(await (first.value.error == nil) == succeeds)
    try #require(team.heldResumes.first).resume()
    let error = try #require(await second.value.error)
    let began = "A different command was starting the Mission \(tree.mission) when this one began. Try again."
    #expect(error.message == began)
    let payload = try #require(error.details).decode(as: MissionResumePayload.self)
    #expect(results(payload.missions.first) == ["lead": succeeds ? .live : .gone, "dev-1": .gone, "dev-2": .gone])
    #expect(
      payload.missions[0].problem?.hasSuffix("A different command was starting the lead when this one began.") == true)
    let problem = payload.missions[0].members[0].problem
    #expect(succeeds ? problem == nil : problem?.contains("A different command did not start it.") == true)
  }

  /// The lead of one child Mission fails, and a different command starts the lead of the other one.
  @Test func theFailureNamesOnlyTheMissionOfTheCaller() async throws {
    let tree = try await Tree()
    let team = tree.team
    let other = try await team.start(
      from: team.pane(of: "lead", in: tree.mission), place: .new(.init(repository: "repo"))
    ).mission.id
    team.failingResumes = [try tree.agentID("lead", in: tree.child)]
    try team.restart()
    team.holdsPreparations = true
    let input = MissionAssignInput(target: "lead", mission: other, session: .resume)
    let first = await team.runToPreparation(.assign(input), from: team.person)
    team.holdsPreparations = false
    let error = try #require(await team.run(.resume(id: tree.child), from: team.person).error)
    #expect(error.message == "The Mission \(tree.child) has no lead, so its work does not continue.")
    team.finishPreparation(succeeds: true)
    _ = await first.value
  }

  @Test func aRecordThatCannotBeReadStartsNothing() async throws {
    let tree = try await Tree()
    let team = tree.team
    try team.restart()
    team.failsRecordReads = true
    let launches = team.launches.count
    #expect(await team.run(.resume(id: tree.mission), from: team.person).error != nil)
    #expect(team.launches.count == launches && team.resumedCoordinators.isEmpty)
    #expect(try team.store.missionPanesInUse() == 0)
    team.failsRecordReads = false
    #expect(try await tree.resume().missions.flatMap(\.members).allSatisfy { $0.result == .resumed })
    #expect(try team.store.unreadInbox(for: tree.agentID("lead")).allSatisfy { $0.kind != .memberNewSession })
  }

  @Test func anInterruptedTaskSaysThatItsMemberStartsAgain() async throws {
    let tree = try await Tree()
    let team = tree.team
    try team.restart()
    #expect(try await tree.resuming() == [:])
    team.isWaitingForAgent = true
    _ = try await tree.resume()
    #expect(try await tree.resuming() == ["lead": true, "dev-1": true, "dev-2": true])
    // A member that ends before its session is there does not continue its task.
    team.close(try team.pane(of: "dev-1", in: tree.mission))
    #expect(try await tree.resuming() == ["lead": true, "dev-2": true])
    team.isWaitingForAgent = false
    _ = try await tree.resume()
    #expect(try await tree.resuming() == [:])
  }

  @Test func aSecondCommandWaitsInTheSamePane() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    try team.restart()
    team.isWaitingForAgent = true
    let first = try await team.run(.resume(id: mission), from: team.person).get(MissionResumePayload.self)
    #expect(first.missions.first?.members.first?.result == .waiting)
    let launches = team.launches.count
    team.isWaitingForAgent = false
    let second = try await team.run(.resume(id: mission), from: team.person).get(MissionResumePayload.self)
    #expect(second.missions.first?.members.first?.result == .resumed && team.launches.count == launches)
    #expect(
      second.missions.first?.members.first?.target?.pane.id == first.missions.first?.members.first?.target?.pane.id)
  }

  /// The other command got the session, so this one finds nothing to resume in the pane.
  @Test func aStartOfAnotherCommandIsLive() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let lead = try #require(try team.store.missionMembers(of: mission).first?.agentID)
    try team.restart()
    team.holdsResumes = [lead]
    let input = MissionAssignInput(target: "lead", mission: mission, session: .resume)
    let first = Task { await team.run(.assign(input), from: team.person) }
    for _ in 0..<1_000 where team.heldResumes.isEmpty { await Task.yield() }
    let second = Task { await team.run(.resume(id: mission), from: team.person) }
    for _ in 0..<1_000 where team.heldResumes.count < 2 { await Task.yield() }
    try #require(team.heldResumes.count == 2)
    team.heldResumes[0].resume()
    #expect(await first.value.error == nil)
    team.heldResumes[1].resume()
    let member = try await second.value.get(MissionResumePayload.self).missions[0].members[0]
    #expect(member.result == .live && member.problem == nil && member.target != nil)
  }

  /// The first command waits for the coordinator, for the lead or for a member. The second one always fails, also when
  /// it names a Mission below.
  @Test(arguments: ["root", "lead", "dev-1"], [false, true])
  func aSecondResumeOfTheTreeIsRefused(_ waitsFor: String, namesTheChild: Bool) async throws {
    let tree = try await Tree()
    let team = tree.team
    team.holdsResumes = [waitsFor == "root" ? waitsFor : try tree.agentID(waitsFor)]
    try team.restart()
    let first = Task { await team.run(.resume(id: tree.mission), from: team.person) }
    for _ in 0..<1_000 where team.heldResumes.isEmpty { await Task.yield() }
    let launches = team.launches.count
    let id = namesTheChild ? tree.child : tree.mission
    let error = await team.run(.resume(id: id), from: team.person).error
    #expect(error?.code == CLIErrorCode.missionMemberUnavailable)
    #expect(error?.message == "A different command starts the Mission \(id) now. Try again in a moment.")
    #expect(team.launches.count == launches)
    team.holdsResumes = []
    try #require(team.heldResumes.first).resume()
    #expect(await first.value.error == nil)
    let again = try await tree.resume(id)
    #expect(again.missions.flatMap(\.members).allSatisfy { $0.result == .live && $0.problem == nil })
  }

  @Test func aMissingWorktreeStopsOnlyItsPartOfTheTree() async throws {
    let tree = try await Tree()
    let team = tree.team
    let folder = URL(filePath: try #require(try team.store.mission(id: tree.child)).worktree.path)
    try FileManager.default.removeItem(at: folder)
    try team.restart()
    let payload = try await tree.resume()
    #expect(payload.missions[0].members.allSatisfy { $0.result == .resumed })
    #expect(payload.missions[1].problem != nil && payload.missions[1].members.allSatisfy { $0.result == .gone })
  }

  // MARK: - The parent

  @Test func theMissionsRunWithoutTheirCoordinator() async throws {
    let tree = try await Tree()
    let team = tree.team
    team.failingResumes = ["root"]
    try team.restart()
    let payload = try await tree.resume()
    #expect(payload.coordinator?.result == .failed && payload.coordinator?.problem != nil)
    #expect(payload.missions.flatMap(\.members).allSatisfy { $0.result == .resumed })
    #expect(payload.missions.map(\.parent.gone) == [true, nil])
    let status = try await team.run(.status(id: tree.mission), from: team.person).get(MissionStatusPayload.self)
    #expect(status.missions.first?.parent.gone == true)
  }

  @Test func onlyAnAgentAboveTheMissionResumesIt() async throws {
    let tree = try await Tree()
    let team = tree.team
    let dev = try team.pane(of: "dev-1", in: tree.mission)
    #expect(await team.run(.resume(id: tree.child), from: dev).error?.code == CLIErrorCode.missionNotPermitted)
    let lead = try team.pane(of: "lead", in: tree.mission)
    #expect(await team.run(.resume(id: tree.mission), from: lead).error?.code == CLIErrorCode.missionNotPermitted)
    #expect(try await tree.resume(tree.child, from: lead).missions.map(\.id) == [tree.child])
    try team.restart()
    // The person started the coordinator again by hand. It has the same Profile and a different identity.
    let copy = try team.openAgent("root-again")
    #expect(await team.run(.resume(id: tree.mission), from: copy).error?.code == CLIErrorCode.missionNotPermitted)
    let brief = MissionAssignInput(target: "lead", mission: tree.mission, session: .resume)
    #expect(await team.run(.assign(brief), from: copy).error?.code == CLIErrorCode.missionNotPermitted)
    #expect(try tree.states().values.allSatisfy { $0 == .gone })
    // The real one can.
    let root = try team.resumeOutside("root")
    let payload = try await tree.resume(tree.child, from: root)
    #expect(payload.coordinator == nil && payload.missions.map(\.id) == [tree.mission, tree.child])
  }

  @Test func aQuitKeepsTheRunOfEachWorkflowPane() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let role = MissionWorkflowPane(runID: UUID(), role: "reviewer")
    let maker = PaneMaker(surfaceID: try team.pane(of: "lead", in: mission), agentID: "lead")
    let place = try #require(try team.store.reserve(role, startedBy: maker))
    try team.store.bind(place, to: UUID(), agentID: nil)
    try team.restart()
    let saved = try #require(team.store.interruptedWorkflowPanes.first)
    #expect(saved.missionID == mission && saved.pane.runID == role.runID && saved.pane.startedBy == "lead")
  }
}

extension CoordinationStore {
  fileprivate func missionPanesInUse() throws -> Int {
    Int(try database.run("SELECT count(*) FROM mission_panes WHERE state != 'ended'")[0][0]) ?? 0
  }
}
