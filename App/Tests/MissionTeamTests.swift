import Clocks
import Foundation
import ProwlCLIShared
import SQLite3
import Testing

@testable import Prowl

/// The team commands with a real store, a real queue and a launcher that opens no pane.
@MainActor
struct MissionTeamTests {
  private struct RefusedStart {
    let pane: UUID?
    let request: MissionStartInput
    let code: String
  }

  private struct RefusedTask {
    let pane: UUID
    let target: String
    var mission: String?
    let code: String
  }

  // MARK: - Start

  @Test func anAgentStartsALeadWithItsBrief() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let payload = try await team.start(from: parent, brief: "Ship it", protocolText: "Be kind")
    let mission = payload.mission
    #expect(mission.state == .running && mission.parent.agentID == "root")
    #expect(mission.members.map(\.name) == ["lead"])
    let brief = try #require(mission.tasks.first)
    #expect(brief.brief && brief.member == "lead" && brief.state == .pending && brief.id == payload.brief)
    // The stub runtime has no option for the system prompt, so the card is in the first text.
    let text = try #require(team.launches.last?.firstText)
    #expect(text.contains("You are lead") && text.contains("Be kind"))
    #expect(text.contains("prowl mission report --kind result --task \(brief.id) --assignment 1"))
    #expect(!text.contains("Ship it"))
    let lead = try team.pane(of: "lead", in: mission.id)
    #expect(try await team.read(brief.id, from: lead).prompt == "Ship it")
    #expect(
      try team.log(mission.id) == [
        "mission.registered", "dispatch.bound", "member.started", "mission.started", "task.delivered", "task.read",
      ])
  }

  @Test func aStartNamesEachSeatThatCanStopAtATrustQuestion() async throws {
    let team = try MissionTeamFixture(runtime: .claude)
    #expect(try await team.start(from: team.person).warnings.isEmpty)
    let other = try MissionTeamFixture(runtime: .claude)
    other.trustQuestion = .oncePerRepository(root: "/work/repo")
    let payload = try await other.start(from: other.person)
    // Both seats use one Profile. The question does not stop the start.
    let warning = try #require(payload.warnings.first)
    #expect(payload.warnings.count == 1 && payload.mission.state == .running)
    #expect(warning.code == "FOLDER_NOT_TRUSTED")
    #expect(warning.message.contains("seats: lead, dev") && warning.message.contains("/work/repo"))
  }

  @Test func eachMemberLaunchIsMarked() async throws {
    let team = try MissionTeamFixture()
    let payload = try await team.start(from: team.person)
    _ = try await team.assign("dev", "Fix it", from: team.pane(of: "lead", in: payload.mission.id))
    #expect(team.launches.count == 2 && team.launches.allSatisfy(\.startsMember))
    #expect(team.launches.allSatisfy { $0.gitWorktreePath == $0.target.worktreePath })
    #expect(team.launches.allSatisfy { $0.allowedCommands == MissionLauncher.allowedCommands })
  }

  @Test func eachSeatAsksForApprovalWhenItsSandboxBlocksACommand() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    _ = try await team.assign("dev", "Fix it", from: team.pane(of: "lead", in: mission))
    #expect(team.launches.count == 2)
    #expect(team.launches.allSatisfy { $0.firstText?.contains("run it again with a request for approval") == true })
    #expect(team.launches.allSatisfy { $0.firstText?.contains("git switch --no-track -c") == true })
  }

  @Test func theCardNamesAMissingNetworkOnlyWhenProwlLetsOnlyItsSocketThrough() async throws {
    let team = try MissionTeamFixture()
    let sentence = "This session has no network."
    let other = try await team.start(from: team.person)
    #expect(team.launches.last?.firstText?.contains(sentence) == false)
    #expect(
      try await !team.run(.card, from: team.pane(of: "lead", in: other.mission.id)).get(MissionCardPayload.self)
        .text.contains(sentence))

    let limited = try MissionTeamFixture()
    limited.reachesOnlyProwl = true
    let mission = try await limited.start(from: limited.person).mission.id
    let lead = try limited.pane(of: "lead", in: mission)
    let text = try #require(limited.launches.last?.firstText)
    #expect(text.contains(sentence) && text.contains("ask your parent: prowl mission report --kind question"))
    _ = try await limited.assign("dev", "Fix it", from: lead)
    let member = try #require(limited.launches.last?.firstText)
    #expect(member.contains(sentence) && member.contains("prowl task fail"))

    // A resumed session has the old card, but the command shows the text for the new pane.
    let dev = try limited.pane(of: "dev-1", in: mission)
    limited.close(dev)
    _ = try await limited.reopen("dev-1", .resume, from: lead)
    #expect(limited.launches.last?.firstText == nil)
    let next = try limited.pane(of: "dev-1", in: mission)
    #expect(try await limited.run(.card, from: next).get(MissionCardPayload.self).text.contains(sentence))
  }

  @Test func aRuntimeWithASystemPromptOptionGetsTheCardAsAFile() async throws {
    let team = try MissionTeamFixture(runtime: .claude)
    let payload = try await team.start(from: team.person)
    let launch = try #require(team.launches.last)
    let file = try #require(launch.systemPromptFile)
    #expect(try String(contentsOf: file, encoding: .utf8).contains("You are lead"))
    // A lead without a brief waits: it gets no first turn.
    #expect(launch.prompt == nil && launch.firstText == nil)
    #expect(payload.brief == nil && payload.mission.tasks.isEmpty)
    let lead = try team.pane(of: "lead", in: payload.mission.id)
    let card = try await team.run(.card, from: lead).get(MissionCardPayload.self)
    let text = try String(contentsOf: file, encoding: .utf8)
    #expect(card.member == "lead" && card.text == text)
  }

  @Test func aStartIsRefusedBeforeItChangesSomething() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let stranger = try team.openAgent("new", sessionID: nil)
    let cases: [RefusedStart] = [
      .init(pane: parent, request: team.request(brief: nil), code: CLIErrorCode.invalidArgument),
      .init(pane: nil, request: team.request(), code: CLIErrorCode.missionContextRequired),
      .init(pane: stranger, request: team.request(), code: CLIErrorCode.missionParentNotDurable),
      .init(pane: parent, request: team.request(seats: ["dev": "P"]), code: CLIErrorCode.invalidArgument),
      .init(pane: parent, request: team.request(seats: ["lead": "none"]), code: CLIErrorCode.profileNotFound),
      .init(
        pane: parent, request: team.request(seats: ["lead": "P", "dev-1": "P"]), code: CLIErrorCode.invalidArgument),
      .init(pane: parent, request: team.request(place: .existing("none")), code: CLIErrorCode.targetNotFound),
    ]
    for item in cases {
      #expect(await team.run(.start(item.request), from: item.pane).error?.code == item.code)
    }
    #expect(team.launches.isEmpty && team.createdWorktrees.isEmpty)
    #expect(try team.store.database.run("SELECT * FROM missions").isEmpty)
  }

  @Test(arguments: [MissionTeamFixture.Fault.prepare, .launch, .bindTask, .noRecord])
  func aFailedStartLeavesOnlyTheNewWorktree(_ fault: MissionTeamFixture.Fault) async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    team.fault = fault
    let request = team.request(place: .new(.init(repository: "repo")))
    let error = try #require(await team.run(.start(request), from: parent).error)
    #expect(error.message.contains("The new worktree stays at"))
    #expect(team.openPanes == [parent])
    for table in ["missions", "mission_members", "mission_panes", "dispatches"] {
      #expect(try team.store.database.run("SELECT * FROM \(table)").isEmpty, "\(table)")
    }
    team.fault = nil
    let path = try #require(team.createdWorktrees.first)
    _ = try await team.start(from: parent, place: .existing(path))
  }

  @Test func aCompletedMissionKeepsItsWorktreeUntilThePersonClosesIt() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    let result = try await team.report("Done", from: lead)
    try await team.decide(.accept, result.task, assignment: 1, submission: 1, from: team.person)

    let error = try #require(await team.run(.start(team.request()), from: team.person).error)
    #expect(error.code == CLIErrorCode.missionWorktreeInUse)
    #expect(error.message.contains(mission) && error.message.contains("--new-worktree"))
    #expect(error.message.contains("completed") && error.message.contains("Close Missions"))
    #expect(try team.store.mission(id: mission)?.state == .completed)
  }

  @Test func aRepeatedStartOpensOneLead() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let request = team.request(place: .new(.init(repository: "repo")))
    let first = try await team.run(.start(request), from: parent).get(MissionStartPayload.self)
    let second = try await team.run(.start(request), from: parent).get(MissionStartPayload.self)
    #expect(first == second)
    #expect(team.launches.count == 1 && team.createdWorktrees.count == 1)
    #expect(await team.run(.start(request), from: team.person).error?.code == CLIErrorCode.missionStateConflict)
  }

  @Test(arguments: [true, false])
  func aRepeatedStartGetsNoAnswerBeforeTheFirstOne(succeeds: Bool) async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let request = team.request()
    team.holdsPreparations = true
    let first = await team.runToPreparation(.start(request), from: parent)
    #expect(await team.run(.start(request), from: parent).error?.code == CLIErrorCode.missionStateConflict)
    team.finishPreparation(succeeds: succeeds)
    #expect(await first.value.ok == succeeds)
    team.holdsPreparations = false
    let again = try await team.run(.start(request), from: parent).get(MissionStartPayload.self)
    #expect(again.mission.state == .running && team.launches.count == 1)
  }

  @Test func aPauseBeforeTheStartCreatesNoWorktreeAndOneDuringPreparationRollsBack() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    try team.store.setPaused(true)
    let create = team.request(place: .new(.init(repository: "repo")))
    #expect(await team.run(.start(create), from: parent).error?.code == CLIErrorCode.missionStateConflict)
    #expect(team.createdWorktrees.isEmpty)
    try team.store.setPaused(false)
    team.holdsPreparations = true
    let request = team.request()
    let first = await team.runToPreparation(.start(request), from: parent)
    try team.store.setPaused(true)
    team.finishPreparation(succeeds: true)
    #expect(await first.value.error?.code == CLIErrorCode.missionStateConflict)
    #expect(team.launches.isEmpty)
    #expect(try team.store.mission(id: request.id) == nil)
    #expect(try team.store.missionTasks(of: request.id).isEmpty)
  }

  @Test func aStartThatCannotBeReadIsNotARefusal() async throws {
    let team = try MissionTeamFixture()
    var other: OpaquePointer?
    #expect(sqlite3_open(team.root.appending(path: "state/coordination.sqlite").path, &other) == SQLITE_OK)
    defer { sqlite3_close(other) }
    let breaksRecord = """
      CREATE TRIGGER unreadable AFTER UPDATE OF state ON missions WHEN NEW.state = 'running'
      BEGIN UPDATE missions SET body = '{}' WHERE id = NEW.id; END
      """
    #expect(sqlite3_exec(other, breaksRecord, nil, nil, nil) == SQLITE_OK)
    let request = team.request(place: .existing(team.worktrees[0].id))
    let error = try await #require(throws: MissionStartUnread.self) {
      try await team.teamCommands?.start(request, context: .app)
    }
    // The lead keeps its pane and its place, and the form can show it.
    #expect(error.id == request.id && team.launches.count == 1)
    #expect(error.pane.map { team.openPanes.contains($0) } == true)
    let answer = MissionCommandHandler.failure(error).error
    #expect(answer.code == CLIErrorCode.missionFailed && answer.message.contains("\(request.id) started"))
    var running: OpaquePointer?
    #expect(
      sqlite3_prepare_v2(other, "SELECT 1 FROM missions WHERE state = 'running'", -1, &running, nil) == SQLITE_OK)
    defer { sqlite3_finalize(running) }
    #expect(sqlite3_step(running) == SQLITE_ROW)
  }

  @Test func aFailedStartIsNoAnswerWhileALockDelaysItsRemoval() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let request = team.request()
    team.holdsPreparations = true
    let first = await team.runToPreparation(.start(request), from: parent)
    var other: OpaquePointer?
    #expect(sqlite3_open(team.root.appending(path: "state/coordination.sqlite").path, &other) == SQLITE_OK)
    defer { sqlite3_close(other) }
    #expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
    team.finishPreparation(succeeds: false)
    #expect(await first.value.error != nil)
    #expect(sqlite3_exec(other, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
    team.holdsPreparations = false
    #expect(try team.store.mission(id: request.id)?.state == .starting)
    #expect(await team.run(.start(request), from: parent).error?.code == CLIErrorCode.missionStateConflict)
    team.dispatches.pendingWrites.retry()
    let again = try await team.run(.start(request), from: parent).get(MissionStartPayload.self)
    #expect(again.mission.state == .running)
  }

  // MARK: - Assign

  @Test func theFirstTaskStartsAMemberAndTheNextOneGoesToIt() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.openAgent("root")).mission
    let lead = try team.pane(of: "lead", in: mission.id)
    let first = try await team.assign("dev", "Write", from: lead)
    #expect(first.started && first.member == "dev-1" && first.status == .delivered)
    #expect(team.launches.last?.firstText?.contains("You are dev-1") == true)
    let dev = try team.pane(of: "dev-1", in: mission.id)
    #expect(try await team.read(#require(first.task), from: dev).serves == mission.tasks.first?.id)

    let second = try await team.assign("dev-1", "Test", from: lead)
    #expect(!second.started && second.status == .delivered && team.launches.count == 2)
    #expect(team.typed.last?.pane == dev)
    #expect(team.typed.last?.line.hasSuffix("Your rules: prowl mission card") == true)
    #expect(try team.tasks(mission.id).map(\.member) == ["lead", "dev-1", "dev-1"])
  }

  @Test func acceptRemindsTheLeadOfItsBrief() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.openAgent("root")).mission
    let lead = try team.pane(of: "lead", in: mission.id)
    let task = try #require(try await team.assign("dev", "Write", from: lead).task)
    let brief = try #require(mission.tasks.first?.id)
    let dev = try team.pane(of: "dev-1", in: mission.id)
    let done = TaskInput(action: .done, id: task, assignment: 1, summary: "ready")
    #expect(await team.run(done, from: dev).ok)
    let accept = TaskInput(action: .accept, id: task, assignment: 1, submission: 1)
    let accepted = try await team.run(accept, from: lead).get(TaskReadPayload.self)
    #expect(accepted.stillHeld == .init(id: brief, assignment: 1, brief: true))

    // The lead uses the ID of the member's task for its own result.
    let wrong = await team.run(done, from: lead)
    #expect(wrong.error?.message.contains("mission report --kind result") == true)
    #expect(wrong.error?.message.contains(brief) == true)
  }

  @Test func aMemberThatIsNotDetectedYetGetsItsTaskLater() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.openAgent("root")).mission
    let lead = try team.pane(of: "lead", in: mission.id)
    _ = try await team.assign("dev", "Write", from: lead)
    let dev = try team.pane(of: "dev-1", in: mission.id)
    team.undetected = [dev]
    let second = try await team.assign("dev", "Test", from: lead)
    #expect(second.status == .queued)
    await team.queue.flushAll()
    #expect(team.typed.allSatisfy { $0.pane != dev })
    team.undetected = []
    await team.queue.flushAll()
    #expect(team.typed.last?.pane == dev && team.typed.last?.line.contains(second.task ?? "-") == true)
  }

  @Test func onlyTheLeadAndTheParentGiveWork() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let other = try team.openAgent("other")
    let mission = try await team.start(from: parent).mission
    let lead = try team.pane(of: "lead", in: mission.id)
    _ = try await team.assign("dev", "Write", from: lead)
    let dev = try team.pane(of: "dev-1", in: mission.id)
    let cases: [RefusedTask] = [
      .init(pane: dev, target: "dev", code: CLIErrorCode.missionNotPermitted),
      .init(pane: lead, target: "lead", code: CLIErrorCode.missionNotPermitted),
      .init(pane: lead, target: "tester", code: CLIErrorCode.missionSeatNotFound),
      .init(pane: parent, target: "lead", code: CLIErrorCode.missionContextRequired),
      .init(pane: parent, target: "dev", mission: mission.id, code: CLIErrorCode.missionNotPermitted),
      .init(pane: other, target: "lead", mission: mission.id, code: CLIErrorCode.missionNotPermitted),
      .init(pane: parent, target: "lead", mission: mission.id, code: CLIErrorCode.missionBriefOpen),
      .init(pane: team.person, target: "lead", mission: mission.id, code: CLIErrorCode.missionBriefOpen),
      .init(pane: parent, target: "lead", mission: "m000000000000", code: CLIErrorCode.missionNotFound),
    ]
    let before = try team.tasks(mission.id)
    for item in cases {
      let input = MissionAssignInput(target: item.target, mission: item.mission, prompt: "More")
      #expect(await team.run(.assign(input), from: item.pane).error?.code == item.code, "\(item)")
    }
    #expect(try team.tasks(mission.id) == before)
  }

  @Test(arguments: [MissionTeamFixture.Fault.prepare, .launch, .bindTask])
  func aFailedMemberStartRemovesItsPlaceAndTheEmptyBrief(_ fault: MissionTeamFixture.Fault) async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission
    let lead = try team.pane(of: "lead", in: mission.id)
    team.fault = fault
    let input = MissionAssignInput(target: "dev", prompt: "Write")
    #expect(await team.run(.assign(input), from: lead).error != nil)
    #expect(try team.tasks(mission.id).isEmpty)
    #expect(try team.store.missionMembers(of: mission.id).map(\.name) == ["lead"])
    team.fault = nil
    _ = try await team.assign("dev", "Write", from: lead)
    #expect(try team.tasks(mission.id).map(\.brief) == [true, false])
  }

  @Test(arguments: [[false, true], [true, false], [false, false]])
  func twoStartsShareTheEmptyBrief(results: [Bool]) async throws {
    let team = try MissionTeamFixture()
    let request = team.request(seats: ["lead": "P", "dev": "P", "tester": "P"], brief: nil)
    let mission = try await team.run(.start(request), from: team.person).get(MissionStartPayload.self).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    team.holdsPreparations = true
    let dev = await team.runToPreparation(.assign(.init(target: "dev", prompt: "Write")), from: lead)
    let tester = await team.runToPreparation(.assign(.init(target: "tester", prompt: "Test")), from: lead)
    team.finishPreparation(succeeds: results[0])
    #expect(await dev.value.ok == results[0])
    team.finishPreparation(succeeds: results[1])
    #expect(await tester.value.ok == results[1])
    let tasks = try team.store.missionTasks(of: mission).compactMap { $0.binding?.task }
    let brief = try team.store.currentBrief(of: mission)?.record.id
    #expect((brief != nil) == results.contains(true))
    #expect(tasks.filter { $0.isBrief != true }.map(\.serves) == results.filter(\.self).map { _ in brief })
  }

  @Test(arguments: [false, true])
  func aTaskIsRefusedWhenItsBriefEndsDuringTheStart(hasNextBrief: Bool) async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let payload = try await team.start(from: parent)
    let lead = try team.pane(of: "lead", in: payload.mission.id)
    team.holdsPreparations = true
    let assign = await team.runToPreparation(.assign(.init(target: "dev", prompt: "Write")), from: lead)
    let cancel = TaskInput(action: .cancel, id: try #require(payload.brief), assignment: 1)
    #expect(await team.run(cancel, from: parent).error == nil)
    if hasNextBrief {
      let next = MissionAssignInput(target: "lead", mission: payload.mission.id, prompt: "Other work")
      #expect(await team.run(.assign(next), from: parent).error == nil)
    }
    team.finishPreparation(succeeds: true)
    #expect(await assign.value.error?.code == CLIErrorCode.missionStateConflict)
    #expect(try team.tasks(payload.mission.id).map(\.brief) == (hasNextBrief ? [true, true] : [true]))
    #expect(team.launches.count == 1)
    #expect(try team.store.missionMembers(of: payload.mission.id).map(\.name) == ["lead"])
  }

  @Test(arguments: [MissionTeamFixture.Fault.prepare, .launch, .bindTask])
  func aFailedTaskLeavesACompletedMissionCompleted(_ fault: MissionTeamFixture.Fault) async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    let result = try await team.report("Done", from: lead)
    try await team.decide(.accept, result.task, assignment: 1, submission: 1, from: team.person)
    team.fault = fault
    #expect(await team.run(.assign(.init(target: "dev", prompt: "More")), from: lead).error != nil)
    #expect(try team.store.mission(id: mission)?.state == .completed)
    #expect(try team.tasks(mission).count == 1)
    team.fault = nil
    _ = try await team.assign("dev", "More", from: lead)
    #expect(try team.store.mission(id: mission)?.state == .running)
  }

  // MARK: - Report

  @Test func aResultIsReturnedThenAcceptedAndTheNextOneIsANewBrief() async throws {
    let team = try MissionTeamFixture()
    let person = team.person
    let mission = try await team.start(from: person).mission
    let lead = try team.pane(of: "lead", in: mission.id)
    let first = try await team.report("Draft", from: lead)
    #expect(first.submission == 1 && !first.replayed)
    #expect(try await team.report("Draft", from: lead).replayed)
    let other = MissionReportInput(kind: .result, outcome: .succeeded, summary: "Other")
    #expect(await team.run(.report(other), from: lead).error?.code == CLIErrorCode.dispatchAlreadyCompleted)

    try await team.decide(.return, first.task, assignment: 1, submission: 1, from: person)
    #expect(team.typed.last?.line.contains("prowl mission report --kind result --task \(first.task)") == true)
    // The line of the first assignment cannot answer the second one.
    let stale = MissionReportInput(
      kind: .result, outcome: .succeeded, summary: "Draft", task: first.task, assignment: 1)
    #expect(await team.run(.report(stale), from: lead).error?.code == CLIErrorCode.taskStaleAssignment)
    let second = try await team.report("Final", from: lead)
    #expect(second.task == first.task && second.assignment == 2 && second.submission == 2)
    try await team.decide(.accept, first.task, assignment: 2, submission: 2, from: person)
    #expect(try team.store.mission(id: mission.id)?.state == .completed)
    #expect(try team.tasks(mission.id).count == 1)

    // A late retry gives the first answer again.
    let retry = try await team.report("Final", from: lead)
    #expect(retry.replayed && retry.task == first.task && retry.submission == 2)
    #expect(try team.store.mission(id: mission.id)?.state == .completed)
    let next = try await team.report("More", from: lead)
    #expect(next.task != first.task && next.submission == 1)
    #expect(try team.store.mission(id: mission.id)?.state == .running)
  }

  @Test(arguments: [false, true])
  func aPausedChildDoesNotWakeTheParentOrBlockItsSibling(recover: Bool) async throws {
    let team = try MissionTeamFixture()
    let root = try team.openAgent("root")
    let first = try await team.start(from: root)
    let second = try await team.start(from: root, place: .new(.init(repository: "repo")))
    let firstLead = try team.pane(of: "lead", in: first.mission.id)
    let secondLead = try team.pane(of: "lead", in: second.mission.id)
    try team.store.setPaused(true, missionID: first.mission.id)
    if recover { team.queue.delivering.insert(root.uuidString) }
    _ = try await team.report("First", from: firstLead)
    _ = try await team.report("Second", from: secondLead)
    let inbox = try team.store.unreadInbox(for: "root")
    let held = try #require(inbox.first { $0.task?.id == first.brief })
    let ready = try #require(inbox.first { $0.task?.id == second.brief })
    if recover {
      try team.queue.restoreInbox("root", at: root, moved: [])
      team.queue.delivering.remove(root.uuidString)
    }
    func lines() -> [String] { team.typed.filter { $0.pane == root }.map(\.line) }
    await team.queue.flushAll()
    #expect(lines().count == 1)
    let firstLine = try #require(lines().first)
    #expect(firstLine.contains(ready.id))
    #expect(!firstLine.contains(held.id))
    let brief = try #require(first.brief)
    #expect(!firstLine.contains(brief))
    #expect(try team.store.inboxEntry(id: held.id, for: "root")?.0.state == .queued)
    try team.store.setPaused(false, missionID: first.mission.id)
    await team.queue.flushAll()
    await team.queue.flushAll()
    #expect(lines().count == 2)
    let secondLine = try #require(lines().last)
    #expect(secondLine.contains(held.id))
    #expect(!secondLine.contains(ready.id))
    if recover { #expect(secondLine.contains(brief)) }
  }

  @Test(arguments: [false, true])
  func aParentTurnAdvancesOnlyWorkFromChildrenThatCanWakeIt(pauseDuringSave: Bool) async throws {
    let team = try MissionTeamFixture()
    let root = try team.openAgent("root")
    let first = try await team.start(from: root)
    let other = try await team.start(from: root, place: .new(.init(repository: "repo")))
    let held = try #require(first.brief)
    let ready = try #require(other.brief)
    for child in [first, other] {
      _ = try await team.report("Done", from: team.pane(of: "lead", in: child.mission.id))
    }
    if !pauseDuringSave { try team.store.setPaused(true, missionID: first.mission.id) }
    try team.store.turnEnded(
      for: "root",
      save: { id, write in
        if id == held && pauseDuringSave { try team.store.setPaused(true, missionID: first.mission.id) }
        try write()
      })
    func nudged() throws -> [String] {
      try team.store.obligations(of: "root", hasBackgroundWork: false)
        .filter { $0.progress?.nudge != nil }.map(\.record)
    }
    #expect(try nudged() == [ready])
    try team.store.setPaused(false, missionID: first.mission.id)
    try team.store.turnEnded(for: "root")
    #expect(try Set(nudged()) == [held, ready])
  }

  @Test(arguments: [false, true])
  func decidingAPausedResultLeavesNoReminderOnContinue(recover: Bool) async throws {
    let team = try MissionTeamFixture()
    let root = try team.openAgent("root")
    let child = try await team.start(from: root)
    let lead = try team.pane(of: "lead", in: child.mission.id)
    try team.store.setPaused(true, missionID: child.mission.id)
    let report = try await team.report("Done", from: lead)
    if recover { try team.queue.restoreInbox("root", at: root, moved: []) }
    let item = try #require(try team.store.unreadInbox(for: "root").first)
    _ = try team.store.readInbox(id: item.id, for: "root")
    try await team.decide(.accept, report.task, assignment: 1, submission: 1, from: root)
    try team.store.setPaused(false, missionID: child.mission.id)
    await team.queue.flushAll()
    #expect(team.typed.allSatisfy { $0.pane != root })
    #expect(!team.queue.holds(target: root.uuidString))
  }

  @Test(arguments: [false, true])
  func aPausedChildDoesNotSuppressANudgeForAnotherChild(recover: Bool) async throws {
    let team = try MissionTeamFixture()
    let root = try team.openAgent("root")
    let first = try await team.start(from: root)
    let other = try await team.start(from: root, place: .new(.init(repository: "repo")))
    let ready = try #require(other.brief)
    try team.store.setPaused(true, missionID: first.mission.id)
    if recover { team.queue.delivering.insert(root.uuidString) }
    for child in [first, other] {
      _ = try await team.report("Done", from: team.pane(of: "lead", in: child.mission.id))
    }
    if recover {
      try team.queue.restoreInbox("root", at: root, moved: [])
      team.queue.delivering.remove(root.uuidString)
    }
    await team.queue.flushAll()
    let item = try #require(try team.store.unreadInbox(for: "root").first { $0.task?.id == ready })
    _ = try team.store.readInbox(id: item.id, for: "root")
    team.queue.targetChanged(root.uuidString, state: .working)
    team.queue.targetChanged(root.uuidString, state: .done)
    let owed = try team.store.obligations(of: "root", hasBackgroundWork: false)
    #expect(owed.filter { $0.progress?.nudge != nil }.map(\.record) == [ready])
  }

  @Test func statusKeepsTheLifecycleAndCountsReportsWaitingForTheParent() async throws {
    let team = try MissionTeamFixture()
    let root = try team.openAgent("root")
    let id = try await team.start(from: root).mission.id
    let lead = try team.pane(of: "lead", in: id)
    func status() async throws -> MissionStatus {
      let payload = try await team.run(.status(id: id), from: root).get(MissionStatusPayload.self)
      return try #require(payload.missions.first)
    }
    #expect(try await status().pause == nil)
    try team.store.setPaused(true, missionID: id)
    try team.store.setPaused(true)
    _ = try await team.report("Private answer", from: lead)
    let result = try await status()
    #expect(result.state == .running)
    let both = try #require(result.pause)
    #expect(both.all && both.individual == .person)
    #expect(both.waitingReports == 1)
    #expect(!both.reason.contains("Private answer"))
    #expect(both.reason.contains("Active Agents") && both.reason.contains("Command Palette"))
    try team.store.setPaused(false)
    let individual = try #require(try await status().pause)
    #expect(!individual.all && individual.individual == .person)
    let item = try #require(try team.store.unreadInbox(for: "root").first)
    _ = try team.store.readInbox(id: item.id, for: "root")
    #expect(try await status().pause?.waitingReports == 0)
    try team.store.setPaused(false, missionID: id)
    #expect(try await status().pause == nil)
  }

  @Test func theParentAgentGetsTheResultAndGivesTheNextBrief() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let payload = try await team.start(from: parent)
    let (mission, brief) = (payload.mission.id, try #require(payload.brief))
    let lead = try team.pane(of: "lead", in: mission)
    _ = try await team.report("Done", from: lead)
    #expect(try team.store.unreadInbox(for: "root").map(\.kind) == [.submission])
    #expect(try await team.read(brief, from: parent).mission == mission)
    try await team.decide(.accept, brief, assignment: 1, submission: 1, from: parent)
    let input = MissionAssignInput(target: "lead", mission: mission, prompt: "Next")
    let next = try await team.run(.assign(input), from: parent).get(MissionAssignPayload.self)
    #expect(next.member == "lead" && !next.started && next.status == .delivered)
    #expect(try team.store.mission(id: mission)?.state == .running)
    #expect(try team.tasks(mission).last?.brief == true)
  }

  @Test func onlyAReportSubmitsABrief() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let payload = try await team.start(from: parent)
    let brief = try #require(payload.brief)
    let lead = try team.pane(of: "lead", in: payload.mission.id)
    let task = try await team.assignTask("dev", "Write", from: lead)
    let dev = try team.pane(of: "dev-1", in: payload.mission.id)
    for action in [TaskInput.Action.done, .fail] {
      let input = TaskInput(action: action, id: brief, assignment: 1, summary: "x")
      #expect(await team.run(input, from: lead).error?.code == CLIErrorCode.taskIsBrief)
    }
    let outsider = try team.openAgent("outsider")
    let move = TaskInput(action: .move, id: brief, assignment: 1, destination: outsider.uuidString)
    #expect(await team.run(move, from: parent).error?.code == CLIErrorCode.taskIsBrief)
    let refusal = TaskCommandHandler.legacyRefusal(store: team.dispatches, caller: lead)
    #expect(refusal?.message.contains("prowl mission report --kind result") == true)
    // The task of a member is no brief, and a member is no lead.
    for (pane, id, code) in [
      (lead, task, CLIErrorCode.dispatchNotFound), (dev, task, CLIErrorCode.missionBoundary),
      (parent, brief, CLIErrorCode.missionBoundary),
    ] {
      let input = MissionReportInput(kind: .result, outcome: .succeeded, summary: "x", task: id, assignment: 1)
      #expect(await team.run(.report(input), from: pane).error?.code == code)
    }
    #expect(try team.tasks(payload.mission.id).allSatisfy { $0.state == .pending })
  }

  @Test func thePersonCanDecideForAParentAgentButNotForAMember() async throws {
    let team = try MissionTeamFixture()
    let payload = try await team.start(from: team.openAgent("root"))
    let lead = try team.pane(of: "lead", in: payload.mission.id)
    let task = try await team.assignTask("dev", "Write", from: lead)
    let denied = TaskInput(action: .cancel, id: task, assignment: 1)
    #expect(await team.run(denied, from: team.person).error?.code == CLIErrorCode.dispatchSourceMismatch)
    #expect(await team.run(denied, from: lead).ok)
    let result = try await team.report("Done", from: lead)
    try await team.decide(.accept, result.task, assignment: 1, submission: 1, from: team.person)
    #expect(
      try team.store.events(after: 0, limit: 100).contains { $0.kind == "dispatch.accepted" && $0.actor == "person" })
  }

  // MARK: - Members that end

  @Test func anEndedMemberPaneIsNeverThePerson() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.openAgent("root")).mission
    let lead = try team.pane(of: "lead", in: mission.id)
    team.endAgent(in: lead)
    let result = MissionReportInput(kind: .result, outcome: .succeeded, summary: "x")
    for input in [MissionInput.start(team.request()), .report(result)] {
      #expect(await team.run(input, from: lead).error?.code == CLIErrorCode.missionBoundary)
    }
    #expect(await team.run(.card, from: lead).error?.code == CLIErrorCode.missionContextRequired)
    let brief = try #require(mission.tasks.first?.id)
    let cancel = TaskInput(action: .cancel, id: brief, assignment: 1)
    #expect(await team.run(cancel, from: lead).error?.code == CLIErrorCode.missionBoundary)
  }

  @Test func aShellThatAnAgentMadeIsNeverThePerson() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let mission = try await team.start(from: parent).mission
    let brief = try #require(mission.tasks.first?.id)
    let lead = try team.pane(of: "lead", in: mission.id)
    _ = try await team.report("Done", from: lead)
    let context = CLIErrorCode.missionContextRequired
    let commands: [(command: Command, code: String)] = [
      (.mission(.start(team.request())), context),
      (.mission(.assign(.init(target: "lead", mission: mission.id, prompt: "More"))), context),
      (
        .task(TaskInput(action: .accept, id: brief, assignment: 1, submission: 1)),
        CLIErrorCode.dispatchSourceMismatch
      ),
    ]
    let before = try team.tasks(mission.id)
    for (command, code) in commands {
      #expect(
        await team.run(command, from: team.openShell(by: lead)).error?.code == CLIErrorCode.missionBoundary,
        "\(command.name)")
      #expect(await team.run(command, from: team.openShell(by: parent)).error?.code == code, "\(command.name)")
    }
    #expect(try team.tasks(mission.id) == before && team.launches.count == 1)
  }

  @Test(arguments: [false, true], [false, true])
  func aGoneLeadDoesNotWakeTheParentDuringAPause(global: Bool, recover: Bool) async throws {
    let team = try MissionTeamFixture()
    let root = try team.openAgent("root")
    let mission = try await team.start(from: root).mission
    let lead = try team.pane(of: "lead", in: mission.id)
    try team.store.setPaused(true, missionID: global ? nil : mission.id)
    if recover { team.queue.delivering.insert(root.uuidString) }
    team.close(lead)
    let notice = try #require(try team.store.unreadInbox(for: "root").first { $0.kind == .memberGone })
    #expect(notice.missionID == mission.id)
    let record = try #require(try team.store.mission(id: mission.id))
    #expect(try team.store.pauseStatus(of: record)?.reason.contains("One inbox item is waiting") == true)
    if recover {
      try team.queue.restoreInbox("root", at: root, moved: [])
      team.queue.delivering.remove(root.uuidString)
    }
    func lines() -> [String] { team.typed.filter { $0.pane == root }.map(\.line) }
    await team.queue.flushAll()
    #expect(lines().isEmpty)
    #expect(try team.store.inboxEntry(id: notice.id, for: "root")?.0.state == .queued)
    try team.store.setPaused(false, missionID: global ? nil : mission.id)
    await team.queue.flushAll()
    await team.queue.flushAll()
    #expect(lines().count == 1 && lines().first?.contains(notice.id) == true)
    #expect(try team.store.inboxEntry(id: notice.id, for: "root")?.0.state == .delivered)
  }

  @Test(arguments: [false, true], [false, true])
  func aBriefUsesTheCallerForDeliveryButKeepsItsParent(person: Bool, returned: Bool) async throws {
    let team = try MissionTeamFixture()
    let parent = try await team.start(from: team.person).mission.id
    let giver = try team.pane(of: "lead", in: parent)
    let child = try await team.start(from: giver, place: .new(.init(repository: "repo")))
    let lead = try team.pane(of: "lead", in: child.mission.id)
    let first = try await team.report("Ready", from: lead)
    try team.store.setPaused(true, missionID: parent)
    let caller = person ? team.person : giver
    let task: String
    if returned {
      try await team.decide(.return, first.task, assignment: 1, submission: 1, from: caller)
      task = first.task
    } else {
      try await team.decide(.accept, first.task, assignment: 1, submission: 1, from: giver)
      let input = MissionAssignInput(target: "lead", mission: child.mission.id, prompt: "More")
      let next = try await team.run(.assign(input), from: caller).get(MissionAssignPayload.self)
      #expect(next.status == (person ? .delivered : .queued))
      #expect(next.warnings.contains { $0.code == "MISSION_PAUSED" } == !person)
      task = try #require(next.task)
    }
    func lines() -> Int { team.typed.count { $0.pane == lead && $0.line.contains(task) } }
    await team.queue.flushAll()
    #expect(lines() == (person ? 1 : 0))
    #expect(try team.store.dispatch(id: task)?.binding?.task?.giverAgentID == child.mission.parent.agentID)
    _ = try await team.assign("dev", "Local", from: lead)
    let more = try await team.assign("dev-1", "Still local", from: lead)
    #expect(more.status == .delivered)
    try team.store.setPaused(false, missionID: parent)
    await team.queue.flushAll()
    await team.queue.flushAll()
    #expect(lines() == 1)
  }

  @Test(arguments: [false, true])
  func aPausedParentCannotReplaceTheChildLead(duringPreparation: Bool) async throws {
    let team = try MissionTeamFixture()
    let parent = try await team.start(from: team.person).mission.id
    let giver = try team.pane(of: "lead", in: parent)
    let child = try await team.start(from: giver, place: .new(.init(repository: "repo")))
    let lead = try team.pane(of: "lead", in: child.mission.id)
    let first = try await team.report("Ready", from: lead)
    try await team.decide(.accept, first.task, assignment: 1, submission: 1, from: giver)
    let input = MissionAssignInput(target: "lead", mission: child.mission.id, prompt: "Next", session: .new)
    let count = team.launches.count
    let reply: CommandResponse
    if duringPreparation {
      team.holdsPreparations = true
      let work = await team.runToPreparation(.assign(input), from: giver)
      try team.store.setPaused(true, missionID: parent)
      team.finishPreparation(succeeds: true)
      reply = await work.value
    } else {
      try team.store.setPaused(true, missionID: parent)
      reply = await team.run(.assign(input), from: giver)
      #expect(team.openPanes.contains(lead))
    }
    #expect(reply.error?.code == CLIErrorCode.missionStateConflict)
    #expect(team.launches.count == count)
    #expect(try team.tasks(child.mission.id).count == 1)

    // Only the child's own pause stops the person. A later return comes from its actual caller.
    team.holdsPreparations = false
    try team.store.setPaused(true, missionID: child.mission.id)
    #expect(await team.run(.assign(input), from: team.person).error?.code == CLIErrorCode.missionStateConflict)
    try team.store.setPaused(false, missionID: child.mission.id)
    let next = try await team.run(.assign(input), from: team.person).get(MissionAssignPayload.self)
    #expect(next.session == .new && next.status == .delivered)
    let replacement = try team.pane(of: "lead", in: child.mission.id)
    let result = try await team.report("Next result", from: replacement)
    try await team.decide(.return, result.task, assignment: 1, submission: 1, from: giver)
    func returns() -> Int { team.typed.count { $0.pane == replacement && $0.line.contains(result.task) } }
    #expect(returns() == 0)
    try team.store.setPaused(false, missionID: parent)
    await team.queue.flushAll()
    #expect(returns() == 1)
  }

  @Test(arguments: [true, false])
  func theGiverGetsOneNoticeForAGoneMember(closes: Bool) async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let mission = try await team.start(from: parent).mission
    let lead = try team.pane(of: "lead", in: mission.id)
    let one = try await team.assignTask("dev", "One", from: lead)
    let two = try await team.assignTask("dev", "Two", from: lead)
    let dev = try team.pane(of: "dev-1", in: mission.id)
    if closes { team.close(dev) } else { team.endAgent(in: dev) }
    team.endAgent(in: dev)
    let items = try team.store.unreadInbox(for: "lead").filter { $0.kind == .memberGone }
    #expect(items.count == 1 && items.first?.wake == true)
    let body = try #require(try team.store.readInbox(id: items[0].id, for: "lead")?.body)
    #expect(body.contains("dev-1") && body.contains(closes ? "pane closed" : "agent ended"))
    #expect(body.contains("prowl task move \(one) --assignment 1 --to <member>\n"))
    #expect(body.contains("prowl task cancel \(two)"))
    #expect(try team.store.unreadInbox(for: "root").isEmpty)
    let input = MissionAssignInput(target: "dev", prompt: "More")
    #expect(await team.run(.assign(input), from: lead).error?.code == CLIErrorCode.missionMemberUnavailable)

    // The brief cannot move, so its notice names only the cancel.
    team.close(lead)
    let last = try #require(try team.store.unreadInbox(for: "root").first { $0.kind == .memberGone })
    let text = try #require(try team.store.readInbox(id: last.id, for: "root")?.body)
    #expect(text.contains("prowl task cancel") && !text.contains("prowl task move"))
  }

  @Test func aReportAboutABriefDoesNotNameAMove() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.openAgent("root")).mission
    let lead = try team.pane(of: "lead", in: mission.id)
    #expect(try await team.read(try #require(mission.tasks.first?.id), from: lead).brief == true)
    for _ in 0..<2 {
      try team.store.turnEnded(for: "lead")
      for item in try team.store.unreadInbox(for: "lead") { _ = try team.store.readInbox(id: item.id, for: "lead") }
    }
    let report = try #require(try team.store.unreadInbox(for: "root").first { $0.kind == .noAction })
    let body = try #require(try team.store.readInbox(id: report.id, for: "root")?.body)
    #expect(body.contains("or cancel the brief:\nprowl task cancel") && !body.contains("prowl task move"))
  }

  @Test func aReportAboutATaskOfAMissionNamesAMember() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission
    let task = try await team.assignTask("dev", "One", from: team.pane(of: "lead", in: mission.id))
    _ = try await team.read(task, from: team.pane(of: "dev-1", in: mission.id))
    let dev = try #require(try team.store.missionMembers(of: mission.id).first { $0.name == "dev-1" }?.agentID)
    for _ in 0..<2 {
      try team.store.turnEnded(for: dev)
      for item in try team.store.unreadInbox(for: dev) { _ = try team.store.readInbox(id: item.id, for: dev) }
    }
    let report = try #require(try team.store.unreadInbox(for: "lead").first { $0.kind == .noAction })
    let body = try #require(try team.store.readInbox(id: report.id, for: "lead")?.body)
    #expect(body.contains("prowl task move \(task) --assignment 1 --to <member>\n"))
  }

  @Test func aMemberWithoutOpenTasksGivesNoNotice() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission
    let lead = try team.pane(of: "lead", in: mission.id)
    let task = try await team.assignTask("dev", "One", from: lead)
    let dev = try team.pane(of: "dev-1", in: mission.id)
    #expect(
      await team.run(TaskInput(action: .done, id: task, assignment: 1, summary: "ok"), from: dev).error == nil)
    team.close(dev)
    let gone = "SELECT agent_id FROM inbox_items WHERE header LIKE '%member_gone%'"
    #expect(try team.store.database.run(gone).isEmpty)
    // The lead still holds the brief of the person.
    team.close(lead)
    #expect(try team.store.database.run(gone) == [[CoordinationStore.personID]])
    #expect(try team.log(mission.id).filter { $0 == "member.gone" }.count == 2)
  }

  // MARK: - Checks of later slices

  @Test func aRefusedCheckChangesNothing() async throws {
    let team = try MissionTeamFixture()
    let payload = try await team.start(from: team.openAgent("root"))
    let lead = try team.pane(of: "lead", in: payload.mission.id)
    struct Refusal: Error {}
    team.store.willAssign = { _ in throw Refusal() }
    let before = try team.tasks(payload.mission.id)
    let assign = MissionAssignInput(target: "dev", prompt: "Write")
    #expect(await team.run(.assign(assign), from: lead).error != nil)
    #expect(try team.tasks(payload.mission.id) == before && team.launches.count == 1)
  }
}
