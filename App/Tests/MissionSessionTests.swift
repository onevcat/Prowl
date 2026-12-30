import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// `mission assign --resume | --new` (docs-ai 103.034).
@MainActor
struct MissionSessionTests {
  private struct Team {
    let team: MissionTeamFixture
    let mission: String
    let parent: UUID
    let lead: UUID
  }

  private func makeTeam(parent isAgent: Bool = true, runtime: AgentProfileRuntime = .stub) async throws -> Team {
    let team = try MissionTeamFixture(runtime: runtime)
    let parent = isAgent ? try team.openAgent("root") : team.person
    let mission = try await team.start(from: parent).mission.id
    return Team(team: team, mission: mission, parent: parent, lead: try team.pane(of: "lead", in: mission))
  }

  private func code(_ input: MissionAssignInput, from pane: UUID, in team: MissionTeamFixture) async -> String? {
    await team.run(.assign(input), from: pane).error?.code
  }

  private func agent(of name: String, in setup: Team) throws -> String? {
    try setup.team.store.missionMembers(of: setup.mission).first { $0.name == name }?.agentID
  }

  // MARK: - Members

  @Test(arguments: [false, true])
  func aRecoveredBriefRemembersWhoGaveTheAssignment(person: Bool) async throws {
    let team = try MissionTeamFixture()
    let parent = try await team.start(from: team.person).mission.id
    let giver = try team.pane(of: "lead", in: parent)
    let child = try await team.start(from: giver, place: .new(.init(repository: "repo")))
    let lead = try team.pane(of: "lead", in: child.mission.id)
    let first = try await team.report("Ready", from: lead)
    try await team.decide(.accept, first.task, assignment: 1, submission: 1, from: giver)
    try team.store.setPaused(true, missionID: child.mission.id)
    let input = MissionAssignInput(target: "lead", mission: child.mission.id, prompt: "Next")
    let next = try await team.run(.assign(input), from: person ? team.person : giver).get(MissionAssignPayload.self)
    let task = try #require(next.task)
    #expect(next.status == .queued)
    #expect(next.warnings.contains { $0.code == "MISSION_PAUSED" && $0.message.contains("task") })
    let owner = try #require(team.agentID(lead))
    if person { team.close(lead) } else { team.endAgent(in: lead) }
    while team.dispatches.isSettlingLoss(agentID: owner) { try await Task.sleep(for: .milliseconds(5)) }
    #expect(try team.store.dispatch(id: task)?.record.state == .interrupted)
    try team.store.setPaused(true, missionID: parent)
    let resumed = try await team.reopen("lead", .resume, mission: child.mission.id, from: giver)
    #expect(resumed.continued == [task])
    let pane = try team.pane(of: "lead", in: child.mission.id)
    func lines() -> Int { team.typed.count { $0.pane == pane && $0.line.contains(task) } }
    #expect(lines() == 0)
    try team.store.setPaused(false, missionID: child.mission.id)
    await team.queue.flushAll()
    #expect(lines() == (person ? 1 : 0))
    try team.store.setPaused(false, missionID: parent)
    await team.queue.flushAll()
    await team.queue.flushAll()
    #expect(lines() == 1)
  }

  @Test func anAssignmentWaitsForBothPausesAndGoesOutOnlyOnce() async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    _ = try await team.assignTask("dev", "One", from: lead)
    let dev = try team.pane(of: "dev-1", in: setup.mission)
    try team.store.setPaused(true, missionID: setup.mission)
    let assignment = try await team.assign("dev-1", "Two", from: lead)
    let task = try #require(assignment.task)
    #expect(assignment.status == .queued)
    try team.store.setPaused(true)
    try team.store.setPaused(false, missionID: setup.mission)
    await team.queue.flushAll()
    #expect(!team.typed.contains { $0.pane == dev })
    try team.store.setPaused(false)
    await team.queue.flushAll()
    await team.queue.flushAll()
    #expect(team.typed.filter { $0.pane == dev && $0.line.contains(task) }.count == 1)
  }

  @Test func resumingAMemberDoesNotDeliverItsDigestWhilePaused() async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    let task = try await team.assignTask("dev", "One", from: lead)
    team.close(try team.pane(of: "dev-1", in: setup.mission))
    try team.store.setPaused(true, missionID: setup.mission)
    let result = try await team.reopen("dev-1", .resume, from: lead)
    #expect(result.continued == [task])
    #expect(result.warnings.contains { $0.code == "MISSION_PAUSED" && $0.message.contains("digest") })
    #expect(team.launches.last?.firstText == nil)
    let pane = try team.pane(of: "dev-1", in: setup.mission)
    #expect(!team.typed.contains { $0.pane == pane })
    try team.store.setPaused(false, missionID: setup.mission)
    await team.queue.flushAll()
    await team.queue.flushAll()
    #expect(team.typed.filter { $0.pane == pane && $0.line.contains(task) }.count == 1)
  }

  @Test(arguments: [MissionAssignInput.Session.resume, .new], [true, false])
  func aGoneMemberComesBackWithItsWork(_ session: MissionAssignInput.Session, closes: Bool) async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    let task = try await team.assignTask("dev", "One", from: lead)
    let dev = try team.pane(of: "dev-1", in: setup.mission)
    let agent = try agent(of: "dev-1", in: setup)
    if closes { team.close(dev) } else { team.endAgent(in: dev) }
    let payload = try await team.reopen("dev-1", session, from: lead)
    #expect(payload.member == "dev-1" && !payload.started && payload.task == nil)
    #expect(payload.session == (session == .new ? .new : .resumed) && payload.continued == [task])
    let next = try team.pane(of: "dev-1", in: setup.mission)
    #expect(next != dev && next.uuidString == payload.target.pane.id)
    #expect(try self.agent(of: "dev-1", in: setup) == agent)
    let read = try await team.read(task, from: next)
    #expect(read.prompt == "One" && read.assignment == 2)
    #expect(team.typed.last?.pane == next && team.typed.last?.line.contains("--assignment 2") == true)
    // The card is in the history of a session that continues.
    #expect((team.launches.last?.firstText == nil) == (session == .resume))
    #expect(team.launches.last?.startsMember == true)
    // The runtime does not keep the rule of the launch before.
    #expect(team.launches.last?.allowedCommands == MissionLauncher.allowedCommands)
    // Only the current pane speaks for the member.
    #expect(
      await team.run(TaskInput(action: .done, id: task, assignment: 2, summary: "ok"), from: next).error == nil)
  }

  @Test func aNewSessionGetsItsNewTaskFirst() async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    let one = try await team.assignTask("dev", "One", from: lead)
    team.close(try team.pane(of: "dev-1", in: setup.mission))
    let payload = try await team.reopen("dev-1", .new, "Two", from: lead)
    let two = try #require(payload.task)
    #expect(payload.continued == [one] && payload.status == .delivered)
    #expect(team.launches.last?.firstText?.contains("prowl task read \(two)") == true)
    #expect(team.typed.last?.line.contains("prowl task read \(one)") == true)
    let resumed = try await makeTeam()
    _ = try await resumed.team.assign("dev", "One", from: resumed.lead)
    resumed.team.close(try resumed.team.pane(of: "dev-1", in: resumed.mission))
    let next = try await resumed.team.reopen("dev-1", .resume, "Two", from: resumed.lead)
    #expect(next.session == .resumed && next.task != nil && next.continued.count == 1)
  }

  @Test func aLiveMemberLosesItsPaneOnlyWhenItIsNotAtWork() async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    let task = try await team.assignTask("dev", "One", from: lead)
    let dev = try team.pane(of: "dev-1", in: setup.mission)
    #expect(
      await code(.init(target: "dev-1", session: .resume), from: lead, in: team) == CLIErrorCode.missionStateConflict)
    team.working = [dev]
    #expect(
      await code(.init(target: "dev-1", session: .new), from: lead, in: team) == CLIErrorCode.missionMemberUnavailable)
    #expect(team.openPanes.contains(dev))
    team.working = []
    #expect(try await team.reopen("dev-1", .new, from: lead).continued == [task])
    #expect(!team.openPanes.contains(dev))
    // The lead closed the pane with its own command.
    #expect(try !team.store.unreadInbox(for: "lead").contains { $0.kind == .memberGone })
  }

  @Test func aSessionNeedsSomethingToDo() async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    let task = try await team.assignTask("dev", "One", from: lead)
    let dev = try team.pane(of: "dev-1", in: setup.mission)
    #expect(await team.run(TaskInput(action: .done, id: task, assignment: 1, summary: "ok"), from: dev).error == nil)
    team.close(dev)
    // The lead can return the submission only to a session.
    let submission = TaskInput(action: .return, id: task, assignment: 1, submission: 1, reason: "Add a test")
    let refused = await team.run(submission, from: lead).error
    #expect(refused?.code == CLIErrorCode.taskHolderGone && refused?.message.contains("dev-1 --resume") == true)
    #expect(try await team.reopen("dev-1", .resume, from: lead).continued.isEmpty)
    try await team.decide(.accept, task, assignment: 1, submission: 1, from: lead)
    team.close(try team.pane(of: "dev-1", in: setup.mission))
    for session in [MissionAssignInput.Session.resume, .new] {
      #expect(
        await code(.init(target: "dev-1", session: session), from: lead, in: team) == CLIErrorCode.missionStateConflict)
    }
    #expect(await code(.init(target: "dev", session: .new), from: lead, in: team) == CLIErrorCode.invalidArgument)
    #expect(team.launches.count == 3)
    #expect(try await team.reopen("dev-1", .new, "Two", from: lead).task != nil)
  }

  @Test func aSeatWithNewGetsOneMoreMember() async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    #expect(
      await code(.init(target: "dev", prompt: "One", session: .resume), from: lead, in: team)
        == CLIErrorCode.missionMemberUnavailable)
    _ = try await team.assign("dev", "One", from: lead)
    let second = try await team.reopen("dev", .new, "Two", from: lead)
    #expect(second.member == "dev-2" && second.started && second.session == nil && second.warnings.isEmpty)
    #expect(await code(.init(target: "dev", prompt: "Three"), from: lead, in: team) == CLIErrorCode.targetNotUnique)
    // A seat with one live member means that member.
    team.close(try team.pane(of: "dev-1", in: setup.mission))
    #expect(try await team.assign("dev", "Three", from: lead).member == "dev-2")
    let third = try await team.reopen("dev", .new, "Four", from: lead)
    #expect(third.member == "dev-3" && third.warnings.map(\.code) == ["MEMBER_GONE"])
    #expect(third.warnings[0].message.contains("prowl mission assign dev-1 --new"))
    #expect(try await team.reopen("dev", .resume, from: lead).member == "dev-1")
  }

  @Test func aGoneMemberGivesItsPlaceAway() async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    _ = try await team.assign("dev", "One", from: lead)
    for _ in 2..<MissionLimits.members { _ = try await team.reopen("dev", .new, "More", from: lead) }
    let input = MissionAssignInput(target: "dev", prompt: "More", session: .new)
    #expect(await code(input, from: lead, in: team) == CLIErrorCode.missionLimit)
    team.close(try team.pane(of: "dev-1", in: setup.mission))
    #expect(try await team.reopen("dev", .new, "More", from: lead).member == "dev-6")
    // The place is taken, so the first member cannot come back now.
    let back = MissionAssignInput(target: "dev-1", session: .resume)
    #expect(await code(back, from: lead, in: team) == CLIErrorCode.missionLimit)
    team.close(try team.pane(of: "dev-2", in: setup.mission))
    #expect(try await team.reopen("dev-1", .resume, from: lead).session == .resumed)
  }

  @Test func aResumeThatWaitsKeepsItsPlaceAndIsJoined() async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    let task = try await team.assignTask("dev", "One", from: lead)
    team.close(try team.pane(of: "dev-1", in: setup.mission))
    team.isWaitingForAgent = true
    let input = MissionAssignInput(target: "dev-1", prompt: "Two", session: .resume)
    let response = await team.run(.assign(input), from: lead)
    #expect(response.error?.code == CLIErrorCode.agentResumeFailed)
    #expect(response.error?.message.contains("The new task was not given") == true)
    let pane = try team.pane(of: "dev-1", in: setup.mission)
    // A task there would belong to no agent.
    #expect(
      await code(.init(target: "dev-1", prompt: "Two"), from: lead, in: team) == CLIErrorCode.missionMemberUnavailable)
    team.isWaitingForAgent = false
    let launches = team.launches.count
    #expect(try await team.reopen("dev-1", .resume, from: lead).continued == [task])
    #expect(try team.pane(of: "dev-1", in: setup.mission) == pane && team.launches.count == launches)
  }

  @Test(arguments: [MissionTeamFixture.Fault.prepare, .launch])
  func aFailedSessionLeavesTheMemberGoneWithItsTasks(_ fault: MissionTeamFixture.Fault) async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    let task = try await team.assignTask("dev", "One", from: lead)
    team.close(try team.pane(of: "dev-1", in: setup.mission))
    team.fault = fault
    for session in [MissionAssignInput.Session.resume, .new] {
      #expect(await team.run(.assign(.init(target: "dev-1", session: session)), from: lead).error != nil)
      #expect(try team.store.missionMembers(of: setup.mission).last?.state == .gone)
    }
    team.fault = nil
    #expect(try await team.reopen("dev-1", .resume, from: lead).continued == [task])
  }

  /// The pane of a live member closes before the launch, so a failed launch leaves the member gone.
  @Test(arguments: [MissionTeamFixture.Fault.prepare, .launch])
  func aFailedNewSessionOfALiveMemberKeepsItsTasks(_ fault: MissionTeamFixture.Fault) async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    let task = try await team.assignTask("dev", "One", from: lead)
    let dev = try team.pane(of: "dev-1", in: setup.mission)
    team.fault = fault
    #expect(await team.run(.assign(.init(target: "dev-1", session: .new)), from: lead).error != nil)
    #expect(!team.openPanes.contains(dev))
    #expect(try team.store.missionMembers(of: setup.mission).last?.state == .gone)
    #expect(try team.tasks(setup.mission).last?.state == .interrupted)
    team.fault = nil
    #expect(try await team.reopen("dev-1", .new, from: lead).continued == [task])
  }

  @Test func aWorktreeThatVanishesBeforeANewSessionGivesThePlaceBack() async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    _ = try await team.assignTask("dev", "One", from: lead)
    let folder = URL(filePath: try #require(try team.store.mission(id: setup.mission)).worktree.path)
    team.duringSettle = { try? FileManager.default.removeItem(at: folder) }
    let launches = team.launches.count
    #expect(await team.run(.assign(.init(target: "dev-1", session: .new)), from: lead).error != nil)
    #expect(team.launches.count == launches)
    #expect(try team.store.missionMembers(of: setup.mission).last?.state == .gone)
  }

  @Test func aRuntimeWithoutAResumeKeepsTheTaskForANewSession() async throws {
    let setup = try await makeTeam(runtime: .pi)
    let (team, lead) = (setup.team, setup.lead)
    let task = try await team.assignTask("dev", "One", from: lead)
    team.close(try team.pane(of: "dev-1", in: setup.mission))
    let launches = team.launches.count
    #expect(
      await code(.init(target: "dev-1", session: .resume), from: lead, in: team) == CLIErrorCode.agentResumeUnsupported)
    #expect(try team.store.missionMembers(of: setup.mission).last?.state == .gone && team.launches.count == launches)
    // An agent outside Missions loses such a task.
    #expect(try team.tasks(setup.mission).last?.state == .interrupted)
    #expect(try await team.reopen("dev-1", .new, from: lead).continued == [task])
  }

  @Test func theStatusTellsWhenASessionIsNotConfirmed() async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    _ = try await team.assign("dev", "One", from: lead)
    func dev() async throws -> MissionStatusMember? {
      try await team.run(.status(id: setup.mission), from: lead).get(MissionStatusPayload.self).missions[0].members.last
    }
    #expect(try await dev()?.state == .live)
    team.close(try team.pane(of: "dev-1", in: setup.mission))
    #expect(try await dev()?.state == .gone)
    team.isWaitingForAgent = true
    _ = await team.run(.assign(.init(target: "dev-1", session: .resume)), from: lead)
    let waiting = try await dev()
    #expect(
      try waiting?.state == .unconfirmed && waiting?.paneID == team.pane(of: "dev-1", in: setup.mission).uuidString)
    team.isWaitingForAgent = false
    _ = try await team.reopen("dev-1", .resume, from: lead)
    #expect(try await dev()?.state == .live)
  }

  @Test func aLeadThatComesBackLearnsHowToContinueItsMembers() async throws {
    let setup = try await makeTeam()
    let team = setup.team
    let task = try await team.assignTask("dev", "One", from: setup.lead)
    team.close(try team.pane(of: "dev-1", in: setup.mission))
    team.close(setup.lead)
    _ = try await team.reopen("lead", .resume, mission: setup.mission, from: setup.parent)
    let line = try #require(team.typed.last?.line)
    #expect(line.contains("Interrupted task \(task) (assignment 1, member dev-1)"))
    #expect(line.contains("prowl mission assign dev-1 --resume"))
    #expect(!line.contains("agents --gone"))
  }

  /// The task of the member settles a moment after its pane closes, and the lead waits for that too.
  @Test func aLeadThatComesBackFirstStillLearnsOfTheInterruptedTask() async throws {
    let setup = try await makeTeam()
    let team = setup.team
    let task = try await team.assignTask("dev", "One", from: setup.lead)
    team.close(setup.lead)
    let lead = try #require(try agent(of: "lead", in: setup))
    while team.dispatches.isSettlingLoss(agentID: lead) { try await Task.sleep(for: .milliseconds(5)) }
    team.close(try team.pane(of: "dev-1", in: setup.mission))
    _ = try await team.reopen("lead", .resume, mission: setup.mission, from: setup.parent)
    let line = try #require(team.typed.last?.line)
    #expect(line.contains("Interrupted task \(task) (assignment 1, member dev-1)"))
    #expect(line.contains("prowl mission assign dev-1 --resume"))
  }

  /// The same work for a member and for an agent outside the open Mission. The first try meets a draft.
  @Test(arguments: [true, false])
  func onlyAMemberReadsItsMessagesBeforeItsTasks(isMember: Bool) async throws {
    let setup = try await makeTeam()
    let (team, giver) = (setup.team, setup.parent)
    let pane = isMember ? setup.lead : try team.openAgent("peer")
    let agent = isMember ? "lead" : "peer"
    let task = try team.holdTask(in: pane, from: giver)
    _ = try team.store.ask(id: "q1", from: (giver, "root"), to: agent, taskID: nil, text: "Which?")
    var lines: [String] = []
    var hasDraft = true
    team.queue.attempt = { message in
      defer { hasDraft = false }
      if hasDraft { return .hold }
      if message.target == pane.uuidString { lines.append(message.text) }
      return .delivered
    }
    try team.queue.restoreInbox(agent, at: pane, moved: [.init(id: task, assignment: 1, submission: nil)])
    await team.queue.flushAll()
    #expect(lines.isEmpty)
    await team.queue.flushAll()
    let work =
      "[Prowl] Task \(task). Read with prowl task read \(task). Only start work if the state is pending. "
      + "Finish with prowl task done \(task) --assignment 1 --summary \"<result>\" "
      + "or prowl task fail \(task) --assignment 1 --summary \"<reason>\"."
    let read = "[Prowl] Run prowl inbox read q1."
    // The line of the other agent is the one of the released version.
    let goOn = "[Prowl] This work was interrupted. Look at the parts that exist, and then continue."
    let parts = (isMember ? [read, work, goOn] : [work, read]) + ["[Prowl] Still open: Answer question q1."]
    #expect(lines.first == parts.joined(separator: " "))
  }

  @Test func aReplacedWorktreeGetsNoSession() async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    _ = try await team.assign("dev", "One", from: lead)
    team.close(try team.pane(of: "dev-1", in: setup.mission))
    let folder = URL(filePath: try #require(try team.store.mission(id: setup.mission)).worktree.path)
    try FileManager.default.removeItem(at: folder)
    #expect(await code(.init(target: "dev-1", session: .new), from: lead, in: team) == CLIErrorCode.targetNotFound)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    #expect(
      await code(.init(target: "dev-1", session: .new), from: lead, in: team) == CLIErrorCode.missionStateConflict)
  }

  // MARK: - The lead

  @Test(arguments: [MissionAssignInput.Session.resume, .new])
  func theParentBringsTheLeadBack(_ session: MissionAssignInput.Session) async throws {
    let setup = try await makeTeam()
    let team = setup.team
    let task = try await team.assignTask("dev", "One", from: setup.lead)
    let dev = try team.pane(of: "dev-1", in: setup.mission)
    team.close(setup.lead)
    let notice = try #require(try team.store.unreadInbox(for: "root").first { $0.kind == .memberGone })
    let text = try #require(try team.store.readInbox(id: notice.id, for: "root")?.body)
    #expect(text.contains("prowl mission assign lead --mission \(setup.mission) --resume"))
    // The members go on, and their results wait for the lead.
    #expect(await team.run(TaskInput(action: .done, id: task, assignment: 1, summary: "ok"), from: dev).error == nil)
    #expect(
      await code(.init(target: "lead", mission: setup.mission, session: session), from: dev, in: team)
        == CLIErrorCode.missionNotPermitted)
    let payload = try await team.reopen("lead", session, mission: setup.mission, from: setup.parent)
    #expect(payload.member == "lead" && payload.continued.count == 1)
    let lead = try team.pane(of: "lead", in: setup.mission)
    #expect(team.typed.last?.pane == lead && team.typed.last?.line.contains("prowl inbox read") == true)
    try await team.decide(.accept, task, assignment: 1, submission: 1, from: lead)
    #expect(try team.tasks(setup.mission).last?.decision == .accepted)
  }

  @Test(arguments: [false, true])
  func aReturnedLeadDoesNotWakeItsParentWithAnOldAbsence(recovery: Bool) async throws {
    let setup = try await makeTeam()
    let team = setup.team
    try team.store.setPaused(true, missionID: setup.mission)
    team.close(setup.lead)
    let first = try #require(try team.store.unreadInbox(for: "root").first { $0.kind == .memberGone })
    if recovery { try team.queue.restoreInbox("root", at: setup.parent, moved: []) }
    _ = try await team.reopen("lead", .resume, mission: setup.mission, from: setup.parent)
    try team.store.setPaused(false, missionID: setup.mission)
    await team.queue.flushAll()
    func lines() -> [String] { team.typed.filter { $0.pane == setup.parent }.map(\.line) }
    #expect(lines().isEmpty)
    #expect(try team.store.unreadInbox(for: "root", forDelivery: true).isEmpty)
    #expect(try team.store.inboxEntry(id: first.id, for: "root") != nil)

    team.close(try team.pane(of: "lead", in: setup.mission))
    await team.queue.flushAll()
    let current = try team.store.unreadInbox(for: "root", forDelivery: true)
    #expect(current.count == 1 && current.first?.id != first.id)
    #expect(lines().count == 1 && !lines().contains { $0.contains(first.id) })
  }

  @Test func theParentHearsOfTheLeadAlsoWithoutAnOpenTask() async throws {
    let setup = try await makeTeam()
    let team = setup.team
    _ = try await team.report("Done", from: setup.lead)
    team.close(setup.lead)
    #expect(try team.store.unreadInbox(for: "root").filter { $0.kind == .memberGone }.count == 1)
    // A completed Mission has nothing to do.
    let other = try await makeTeam()
    let brief = try #require(try other.team.tasks(other.mission).first?.id)
    _ = try await other.team.report("Done", from: other.lead)
    try await other.team.decide(.accept, brief, assignment: 1, submission: 1, from: other.parent)
    other.team.close(other.lead)
    #expect(try !other.team.store.unreadInbox(for: "root").contains { $0.kind == .memberGone })
  }

  @Test func thePersonBringsAnInterruptedMissionBackWithNoText() async throws {
    let setup = try await makeTeam(parent: false)
    let team = setup.team
    try team.restart()
    #expect(try team.store.mission(id: setup.mission)?.state == .interrupted)
    let payload = try await team.reopen("lead", .resume, mission: setup.mission, from: team.person)
    #expect(payload.task == nil && payload.continued.isEmpty)
    #expect(try team.store.mission(id: setup.mission)?.state == .running)
    team.close(try team.pane(of: "lead", in: setup.mission))
    let next = try await team.reopen("lead", .new, "Ship it", mission: setup.mission, from: team.person)
    let brief = try #require(next.task)
    #expect(team.launches.last?.firstText?.contains("prowl mission report") == true)
    #expect(try team.tasks(setup.mission).map(\.id) == [brief])
    // One brief is open at a time.
    let more = MissionAssignInput(target: "lead", mission: setup.mission, prompt: "More", session: .new)
    #expect(await code(more, from: team.person, in: team) == CLIErrorCode.missionBriefOpen)
    team.close(try team.pane(of: "lead", in: setup.mission))
    let refused = await team.run(.assign(more), from: team.person).error
    #expect(refused?.code == CLIErrorCode.missionBriefOpen)
    #expect(refused?.message.contains("prowl mission assign lead --mission \(setup.mission) --resume") == true)
    #expect(try await team.reopen("lead", .new, mission: setup.mission, from: team.person).continued == [brief])
  }

  @Test func aNewSessionWithABriefStartsAnInterruptedMission() async throws {
    let setup = try await makeTeam(parent: false)
    let team = setup.team
    try team.restart()
    let input = MissionAssignInput(target: "lead", mission: setup.mission, prompt: "Ship it", session: .new)
    team.fault = .bindTask
    #expect(await team.run(.assign(input), from: team.person).error != nil)
    #expect(try team.store.mission(id: setup.mission)?.state == .interrupted)
    #expect(try team.store.missionMembers(of: setup.mission).first?.state == .gone)
    #expect(try team.store.currentBrief(of: setup.mission) == nil)
    team.fault = nil
    let payload = try await team.reopen("lead", .new, "Ship it", mission: setup.mission, from: team.person)
    #expect(payload.task != nil && payload.status == .delivered)
    #expect(try team.store.mission(id: setup.mission)?.state == .running)
  }

  @Test func aLeadHasNoAuthorityBeforeItsSessionIsConfirmed() async throws {
    let setup = try await makeTeam()
    let team = setup.team
    let task = try await team.assignTask("dev", "One", from: setup.lead)
    let dev = try team.pane(of: "dev-1", in: setup.mission)
    #expect(await team.run(TaskInput(action: .done, id: task, assignment: 1, summary: "ok"), from: dev).error == nil)
    team.close(setup.lead)
    team.isWaitingForAgent = true
    let resume = MissionAssignInput(target: "lead", mission: setup.mission, session: .resume)
    #expect(await code(resume, from: setup.parent, in: team) == CLIErrorCode.agentResumeFailed)
    let lead = try team.pane(of: "lead", in: setup.mission)
    let commands: [Command] = [
      .mission(.assign(.init(target: "dev-1", prompt: "Two"))),
      .mission(.report(.init(kind: .result, outcome: .succeeded, summary: "Done", force: true))),
      .task(.init(action: .accept, id: task, assignment: 1, submission: 1)),
    ]
    for command in commands {
      #expect(await team.run(command, from: lead).error?.code == CLIErrorCode.missionBoundary)
    }
    #expect(try team.tasks(setup.mission).count == 2)
    team.isWaitingForAgent = false
    _ = try await team.reopen("lead", .resume, mission: setup.mission, from: setup.parent)
    for command in commands { #expect(await team.run(command, from: lead).error == nil) }
  }
  @Test func aTaskMovesOnlyToAMemberWithAConfirmedSession() async throws {
    let setup = try await makeTeam()
    let (team, lead) = (setup.team, setup.lead)
    let one = try await team.assignTask("dev", "One", from: lead)
    _ = try await team.reopen("dev", .new, "Two", from: lead)
    team.close(try team.pane(of: "dev-2", in: setup.mission))
    team.isWaitingForAgent = true
    #expect(
      await code(.init(target: "dev-2", session: .resume), from: lead, in: team) == CLIErrorCode.agentResumeFailed)
    let next = try team.pane(of: "dev-2", in: setup.mission)
    let move = TaskInput(action: .move, id: one, assignment: 1, destination: next.uuidString)
    let before = try team.tasks(setup.mission)
    #expect(await team.run(move, from: lead).error?.code == CLIErrorCode.invalidArgument)
    #expect(try team.tasks(setup.mission) == before)
    team.isWaitingForAgent = false
    _ = try await team.reopen("dev-2", .resume, from: lead)
    #expect(await team.run(move, from: lead).error == nil)
    let binding = try #require(team.dispatches.snapshot(dispatchID: one)?.binding)
    #expect(try binding.surfaceID == next && binding.agentID == agent(of: "dev-2", in: setup))
    // It belongs to the member now, so it waits for a new session.
    team.close(next)
    #expect(try await team.reopen("dev-2", .resume, from: lead).continued.contains(one))
  }
}
