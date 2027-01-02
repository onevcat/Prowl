import Foundation
import ProwlCLIShared
import SQLite3
import Testing

@testable import Prowl

/// New Mission (docs-ai 103.045): one text of the person becomes a coordinator, which starts Missions.
@MainActor
struct CoordinatorLauncherTests {
  private func start(
    _ team: MissionTeamFixture, text: String = "Fix the bug", repositories: [String]? = nil, profiles: [String]? = nil
  ) async throws -> NewMissionCoordinator {
    let request = NewMissionRequest(
      text: text, profileID: team.profile.id.uuidString, repositories: repositories, profiles: profiles)
    return try await #require(team.coordinators).start(request)
  }

  private func startMission(
    _ team: MissionTeamFixture, from pane: UUID, in repository: String
  ) async -> CommandResponse {
    let place = MissionStartInput.Place.new(.init(repository: repository, branch: "fix"))
    return await team.run(.start(team.request(place: place)), from: pane)
  }

  @Test func theAgentGetsItsRulesThenTheTextOfThePerson() async throws {
    let team = try MissionTeamFixture()
    let row = try await start(team, text: "Fix the bug\nin two places")
    let launch = try #require(team.launches.last)
    #expect(row.state == .starting && row.agentID == "coordinator" && row.failure == nil)
    #expect(launch.startsMember && !launch.background && launch.allowedCommands == CoordinatorLauncher.allowedCommands)
    #expect(launch.gitWorktreePath == nil)
    let text = try #require(launch.firstText)
    #expect(text.hasPrefix("You are the coordinator") && text.contains("the request below"))
    #expect(text.contains("If the list is empty") && text.contains("folder button with a plus sign"))
    #expect(text.hasSuffix("\n---\nFix the bug\nin two places"))
    #expect(!text.contains("permits only") && !text.contains("no network"))
  }

  @Test func aRuntimeWithASystemPromptOptionGetsOnlyTheTextOfThePerson() async throws {
    let team = try MissionTeamFixture(runtime: .claude)
    _ = try await start(team, repositories: ["/a", "/b"])
    let launch = try #require(team.launches.last)
    #expect(launch.prompt == "Fix the bug" && launch.firstText == nil)
    let card = try String(contentsOf: #require(launch.systemPromptFile), encoding: .utf8)
    #expect(card.contains("permits only these repositories: /a, /b") && card.contains(CoordinatorCard.showAgain))
  }

  @Test func theCoordinatorRunsWhenItsSessionIsKnownAndOnlyThenStartsMissions() async throws {
    let team = try MissionTeamFixture()
    let id = try await start(team).id
    let pane = try #require(team.openPanes.first)
    #expect(await startMission(team, from: pane, in: "repo").error?.code == CLIErrorCode.missionParentNotDurable)
    #expect(team.createdWorktrees.isEmpty)

    try team.startSession(in: pane)
    #expect(try team.store.coordinator(id: id).state == .running)
    let mission = try await startMission(team, from: pane, in: "repo").get(MissionStartPayload.self).mission
    #expect(try team.store.mission(id: mission.id)?.parentMissionID == id)

    // The loss of its agent is no failed start: the person resumes it.
    team.endAgent(in: pane)
    #expect(try team.store.coordinator(id: id).state == .running)
    await #expect(throws: NewMissionRefusal.notFailed) { try await #require(team.coordinators).retry(id) }
  }

  @Test func aLimitOfThePersonCountsBeforeAWorktreeIsMadeAndForEachLevel() async throws {
    let team = try MissionTeamFixture()
    let id = try await start(team, repositories: ["/permitted/"]).id
    let pane = try #require(team.openPanes.first)
    try team.startSession(in: pane)
    let refusal = await startMission(team, from: pane, in: "repo").error
    #expect(refusal?.code == CLIErrorCode.missionNotPermitted)
    #expect(refusal?.message.contains(team.repository) == true && refusal?.message.contains("/permitted/") == true)
    #expect(team.createdWorktrees.isEmpty)
    // A worktree that exists already has the same limit.
    let current = await team.run(.start(team.request()), from: pane)
    #expect(current.error?.code == CLIErrorCode.missionNotPermitted)
    #expect(try team.store.openMissions().filter { $0.parentMissionID == id }.isEmpty)

    let permitted = try MissionTeamFixture()
    _ = try await start(permitted, repositories: [permitted.repository])
    let coordinator = try #require(permitted.openPanes.first)
    try permitted.startSession(in: coordinator)
    let mission = try await startMission(permitted, from: coordinator, in: "repo").get(MissionStartPayload.self).mission
    let lead = try #require(permitted.agentID(permitted.pane(of: "lead", in: mission.id)))
    #expect(throws: MissionRefusal.repositoryNotPermitted("/other", permitted: [permitted.repository])) {
      try permitted.store.checkRepository("/other", parent: .agent(agentID: lead))
    }
    try permitted.store.checkRepository(permitted.repository + "/", parent: .agent(agentID: lead))
    try permitted.store.checkRepository("/other", parent: .person)
  }

  @Test func aLimitOfTheProfilesCountsBeforeAWorktreeIsMadeAndForEachLevel() async throws {
    let team = try MissionTeamFixture()
    let other = AgentProfile(name: "Other", runtime: .claude)
    let off = AgentProfile(name: "Off", isEnabled: false, runtime: .claude)
    team.otherProfiles = [other, off]
    // The coordinator itself has a Profile that its Missions cannot use.
    let id = try await start(team, profiles: [other.id.uuidString, off.id.uuidString]).id
    let coordinator = try #require(team.openPanes.first)
    #expect(try #require(team.launches.last?.firstText).contains("permits only these Profiles: Other. Prowl"))
    try team.startSession(in: coordinator)
    let place = MissionStartInput.Place.new(.init(repository: "repo", branch: "fix"))
    let mixed = team.request(place: place, seats: ["lead": "Other", "review": "P"])
    let refusal = await team.run(.start(mixed), from: coordinator).error
    #expect(refusal?.code == CLIErrorCode.missionNotPermitted)
    #expect(refusal?.message.contains("“P” of the seat review") == true)
    #expect(refusal?.message.contains("Permitted: Other.") == true && team.createdWorktrees.isEmpty)
    #expect(try team.store.openMissions().filter { $0.parentMissionID == id }.isEmpty)

    let permitted = team.request(place: place, seats: ["lead": "Other"])
    let mission = try await team.run(.start(permitted), from: coordinator).get(MissionStartPayload.self).mission
    let lead = try #require(team.agentID(team.pane(of: "lead", in: mission.id)))
    #expect(try team.store.permittedProfiles(parent: .agent(agentID: lead))?.count == 2)
    #expect(try team.store.permittedProfiles(parent: .person) == nil)
    let card = try await team.run(.card, from: coordinator).get(MissionCardPayload.self).text
    #expect(card.contains("permits only these Profiles: Other. Prowl"))
  }

  @Test(arguments: [true, false])
  func aNewParentWithADifferentLimitCountsWhileTheWorktreeIsMade(isBeforeCheck: Bool) async throws {
    let team = try MissionTeamFixture()
    let other = AgentProfile(name: "Other", runtime: .claude)
    team.otherProfiles = [other]
    _ = try await start(team, profiles: [team.profile.id.uuidString])
    let former = try #require(team.openPanes.last)
    try team.startSession(in: former)
    let place = MissionStartInput.Place.new(.init(repository: "repo", branch: "fix"))
    let request = team.request(place: place, seats: ["lead": "P"])
    let mission = try await team.run(.start(request), from: former).get(MissionStartPayload.self).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    try team.startSession(in: lead)
    _ = try await start(team, profiles: [other.id.uuidString])
    let next = try #require(team.openPanes.last)
    try team.startSession(in: next)
    team.endAgent(in: former)

    let adopt = { _ = try team.dispatches.adoptMission(mission, by: #require(team.agentID(next)), actor: "person") }
    if isBeforeCheck { team.beforeCreationCheck = adopt } else { team.afterCreationCheck = adopt }
    let launches = team.launches.count
    let child = team.request(place: place, seats: ["lead": "P"])
    let refusal = await team.run(.start(child), from: lead).error
    #expect(refusal?.code == CLIErrorCode.missionNotPermitted && refusal?.message.contains("Permitted: Other.") == true)
    #expect(team.createdWorktrees.count == (isBeforeCheck ? 1 : 2) && team.launches.count == launches)
    #expect(try team.store.openMissions().filter { $0.parentMissionID == mission }.isEmpty)
  }

  @Test(arguments: [MissionTeamFixture.Fault.prepare, .launch, .noRecord])
  func aFailedStartKeepsTheRequestForTheNextOne(_ fault: MissionTeamFixture.Fault) async throws {
    let team = try MissionTeamFixture()
    team.fault = fault
    let failed = try await start(team, text: "Long text")
    #expect(failed.state == .interrupted && failed.agentID == nil && failed.request.text == "Long text")
    guard case .launch(let message) = failed.failure else { throw CancellationError() }
    #expect(!message.isEmpty && team.openPanes.isEmpty)

    team.fault = nil
    let next = try await #require(team.coordinators).retry(failed.id)
    #expect(next.id == failed.id && next.state == .starting && next.failure == nil && next.agentID != nil)
    #expect(team.launches.last?.firstText?.hasSuffix("Long text") == true)
    #expect(try team.store.newMissionCoordinators().count == 1)
  }

  /// Another process holds the lock of the database while the launch runs and fails.
  @Test func aLockAtAFailedStartDoesNotKeepTheRowInItsStart() async throws {
    let team = try MissionTeamFixture()
    team.holdsPreparations = true
    let start = Task { try await self.start(team, text: "Long text") }
    for _ in 0..<1_000 where !team.isPreparing { await Task.yield() }
    try #require(team.isPreparing)
    var other: OpaquePointer?
    #expect(sqlite3_open(team.root.appending(path: "state/coordination.sqlite").path, &other) == SQLITE_OK)
    defer { sqlite3_close(other) }
    #expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
    team.finishPreparation(succeeds: true)
    let failed = try await start.value
    #expect(failed.state == .interrupted && failed.failure != nil && team.openPanes.isEmpty)
    #expect(sqlite3_exec(other, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
    #expect(try team.store.coordinator(id: failed.id).state == .starting)

    team.holdsPreparations = false
    team.dispatches.pendingWrites.retry()
    #expect(try team.store.coordinator(id: failed.id) == failed)
    #expect(try await #require(team.coordinators).retry(failed.id).state == .starting)
    #expect(try team.store.newMissionCoordinators().map(\.request.text) == ["Long text"])
  }

  @Test func aNewStartClosesThePaneOfTheFailedOneAndCanHaveANewText() async throws {
    let team = try MissionTeamFixture()
    let id = try await start(team).id
    let pane = try #require(team.openPanes.first)
    team.endAgent(in: pane)
    #expect(try team.store.coordinator(id: id).failure == .ended)
    #expect(team.openPanes == [pane])

    let request = NewMissionRequest(text: "Other", profileID: team.profile.id.uuidString, repositories: ["/a"])
    let next = try await #require(team.coordinators).retry(id, with: request)
    #expect(next.request == request)
    #expect(team.openPanes.count == 1 && !team.openPanes.contains(pane))
  }

  @Test func removingDuringRetryLeavesNeitherPaneNorRow() async throws {
    let team = try MissionTeamFixture()
    let launcher = try #require(team.coordinators)
    let id = try await start(team).id
    let old = try #require(team.openPanes.first)
    team.endAgent(in: old)
    team.holdsPreparations = true
    let retry = Task { try await launcher.retry(id) }
    for _ in 0..<1_000 where !team.isPreparing { await Task.yield() }
    try #require(team.isPreparing)
    #expect(team.openPanes == [old])
    try launcher.remove(id)
    team.finishPreparation(succeeds: true)
    _ = try await retry.value
    #expect(team.openPanes.isEmpty)
    #expect(try team.store.newMissionCoordinators().isEmpty)
  }

  @Test func aRestartOfTheAppKeepsTheRowOfAStartAndOfARunningCoordinator() async throws {
    let team = try MissionTeamFixture()
    let starting = try await start(team).id
    let running = try await start(team, repositories: ["/a"], profiles: ["p"]).id
    try team.startSession(in: #require(team.openPanes.last))
    try team.restart()
    let rows = try team.store.newMissionCoordinators()
    #expect(rows.map(\.id) == [starting, running])
    #expect(rows.map(\.state) == [.interrupted, .running])
    #expect(rows[0].failure == .quit && rows[0].request.text == "Fix the bug")
    #expect(rows[1].request.repositories == ["/a"] && rows[1].agentID != nil)
    #expect(rows[1].request.profiles == ["p"] && rows[0].request.profiles == nil)
    #expect(try await #require(team.coordinators).retry(starting).state == .starting)
  }

  /// The notice about agents that stopped at quit (docs-ai 103.028).
  @Test func anAgentThatNobodyWaitsForLeavesTheNotice() async throws {
    let team = try MissionTeamFixture()
    let id = try await start(team).id
    let pane = try #require(team.openPanes.last)
    try team.startSession(in: pane)
    let coordinator = try #require(team.agentID(pane))
    let mission = try await team.start(from: pane, place: .new(.init(repository: "repo"))).mission.id
    let leadPane = try team.pane(of: MissionSeat.lead, in: mission)
    try team.startSession(in: leadPane)
    let lead = try #require(team.agentID(leadPane))
    try team.restart()
    let book = AgentRecordBook(store: team.store)
    var changes: [Set<String>] = []
    book.stoppedAgentsChanged = { changes.append(Set($0.map(\.id))) }
    team.store.missionListChanged = { book.dropReleasedAgents() }
    #expect(Set(book.stoppedAgents.map(\.id)) == [coordinator, lead])
    try #require(team.closer).forceClose([#require(try team.store.mission(id: mission))])
    try #require(team.coordinators).remove(id)
    #expect(changes == [[coordinator], []])
    // Also when the app reads the agents only now.
    #expect(AgentRecordBook(store: team.store).stoppedAgents.isEmpty)
  }

  @Test func aStartThatCannotWorkSavesNothing() async throws {
    let team = try MissionTeamFixture()
    await #expect(throws: NewMissionRefusal.emptyRequest) { try await start(team, text: " \n") }
    await #expect(throws: NewMissionRefusal.profileMissing) {
      try await #require(team.coordinators).start(.init(text: "a", profileID: UUID().uuidString))
    }
    #expect(try team.store.newMissionCoordinators().isEmpty && team.launches.isEmpty)
  }

  @Test func theCardCommandShowsTheRulesOfTheCoordinator() async throws {
    let team = try MissionTeamFixture()
    team.reachesOnlyProwl = true
    let id = try await start(team, repositories: ["/a"]).id
    let card = try await team.run(.card, from: #require(team.openPanes.first)).get(MissionCardPayload.self)
    #expect(card.mission == id && card.member == "coordinator")
    #expect(card.text.contains("only these repositories: /a") && card.text.contains("no network"))
    // An agent that the person started by hand reads them as a guide.
    let general = try await team.run(.coordinatorCard, from: team.person).get(MissionCardPayload.self)
    #expect(general.mission == nil && general.text == CoordinatorCard.text())
  }
}
