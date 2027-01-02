import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The row of a coordinator from New Mission, from the start to its end (docs-ai 103.045).
@MainActor
struct CoordinatorRowTests {
  private let team: MissionTeamFixture
  private var list: MissionList
  private let clock = TestClock()
  private let viewed = Viewed()

  private final class Viewed { var pane: UUID? }

  init() throws {
    team = try MissionTeamFixture()
    list = MissionList(store: team.store, clock: clock)
    startList()
  }

  private func startList() {
    list.pane = { [weak team] in
      team?.openPanes.contains($0) == true
        ? AgentPane(worktreeID: "/w", tabID: TerminalTabID(rawValue: $0), surfaceID: $0) : nil
    }
    list.isViewed = { [viewed] in $0.surfaceID == viewed.pane }
    list.isResuming = { [weak team] in team?.isResuming($0) == true }
    list.canResume = { [weak team] in (try? team?.store.agent(id: $0))?.sessionID != nil }
    list.start()
  }

  private var row: MissionCoordinator? {
    list.refresh()
    return list.coordinators.first
  }

  private var launcher: CoordinatorLauncher { get throws { try #require(team.coordinators) } }

  private func start(_ text: String = "\n Fix the bug\nin two places") async throws -> (id: String, pane: UUID) {
    let coordinator = try await launcher.start(.init(text: text, profileID: team.profile.id.uuidString))
    return (coordinator.id, try #require(team.openPanes.last))
  }

  private func startMission(from pane: UUID) async throws -> String {
    try await team.start(from: pane, place: .new(.init(repository: "repo"))).mission.id
  }

  private func turn(in pane: UUID) {
    team.queue.targetChanged(pane.uuidString, state: .working)
    team.queue.targetChanged(pane.uuidString, state: .done)
  }

  private func setMissions(_ state: MissionState) throws {
    try team.store.database.run("UPDATE missions SET state = ? WHERE kind = 'team'", [state.rawValue])
  }

  @Test func theRowIsThereFromTheStart() async throws {
    let (id, pane) = try await start()
    var row = try #require(self.row)
    #expect(row.id == id && row.status == .starting && row.rank == .newStart && row.pane?.surfaceID == pane)
    #expect(row.title == "Fix the bug" && row.profileID == team.profile.id.uuidString && row.actions == [.remove])
    let submitted = try #require(row.lastEvent)

    try team.startSession(in: pane)
    team.working = [pane]
    #expect(self.row?.status == .reading)
    team.working = []
    turn(in: pane)
    row = try #require(self.row)
    #expect(row.status == .endedWithoutMission && row.rank == .needsYou)
    #expect(try #require(row.lastEvent).sequence > submitted.sequence)

    let mission = try await startMission(from: pane)
    #expect(self.row?.status == .waiting && self.row?.actions == [])
    #expect(self.row?.lastEvent == list.rows?.first { $0.id == mission }?.lastEvent)
  }

  @Test func aFailedStartHasItsTimeAndAWayToTryAgain() async throws {
    team.fault = .launch
    _ = try await launcher.start(.init(text: "Fix the bug", profileID: team.profile.id.uuidString))
    var row = try #require(self.row)
    #expect(row.state == .problem && row.rank == .problem && row.actions == [.retry, .remove])
    #expect(row.pane == nil && row.lastEvent != nil && row.profileID == team.profile.id.uuidString)
    #expect(try launcher.request(of: row.id).text == "Fix the bug")

    team.fault = nil
    _ = try await launcher.retry(row.id, with: .init(text: "Other", profileID: team.profile.id.uuidString))
    row = try #require(self.row)
    #expect(row.status == .starting && row.title == "Other" && list.coordinators.count == 1)
  }

  @Test func theEndIsNewUntilThePersonSeesThePane() async throws {
    let (_, pane) = try await start()
    try team.startSession(in: pane)
    _ = try await startMission(from: pane)
    turn(in: pane)
    #expect(row?.status == .waiting && row?.isSeen == nil)

    try setMissions(.completed)
    #expect(row?.rank == .done)
    turn(in: pane)
    #expect(row?.status == .completed && row?.rank == .new)
    await clock.advance(by: .seconds(1))
    #expect(row?.rank == .new)
    viewed.pane = pane
    // The watch starts again after each change of the list.
    for _ in 0..<50 where row?.rank == .new { await clock.advance(by: .seconds(1)) }
    #expect(row?.rank == .done && row?.isSeen == true)
    // A completed Mission is open until it closes.
    #expect(row?.actions == [])
    try setMissions(.closed)
    #expect(row?.status == .completed && row?.actions == [.remove])
  }

  @Test func aTurnWhileAMissionRunsIsNoNews() async throws {
    let (_, pane) = try await start()
    try team.startSession(in: pane)
    _ = try await startMission(from: pane)
    let before = row?.lastEvent
    turn(in: pane)
    #expect(row?.lastEvent == before && before != nil)
  }

  @Test func aLostAgentWithASessionContinues() async throws {
    let (_, pane) = try await start()
    try team.startSession(in: pane)
    let agentID = try #require(team.agentID(pane))
    _ = try await startMission(from: pane)
    #expect(row?.isGone == false)
    team.endAgent(in: pane)
    #expect(row?.status == .gone && row?.actions == [.resume(agentID: agentID)] && row?.isGone == true)
    try setMissions(.closed)
    #expect(row?.status == .completed && row?.actions == [.resume(agentID: agentID), .remove] && row?.isGone == true)
  }

  /// A quit is not the fault of the agent. When the agent ends after a resume, the row says so again.
  @Test(arguments: [false, true]) mutating func aRestartNamesTheQuitAndNotTheAgent(hasMission: Bool) async throws {
    let (_, pane) = try await start()
    try team.startSession(in: pane)
    let agentID = try #require(team.agentID(pane))
    if hasMission { _ = try await startMission(from: pane) }
    // The old list holds the store, and a folder has one store.
    list = MissionList(store: nil)
    try team.restart()
    list = MissionList(store: team.store, clock: clock)
    startList()
    #expect(row?.status == (hasMission ? .stoppedByQuit : .stoppedByQuitWithoutMission))
    #expect(row?.actions.first == .resume(agentID: agentID))

    let current = try team.resumeOutside(agentID)
    team.endAgent(in: current)
    #expect(row?.status == (hasMission ? .gone : .goneWithoutMission))
  }

  @Test func theRowGoesAwayWithItsPaneWhenNoMissionIsOpen() async throws {
    let (_, pane) = try await start()
    try team.startSession(in: pane)
    _ = try await startMission(from: pane)
    team.close(pane)
    #expect(row?.status == .gone)
    try setMissions(.closed)
    #expect(row == nil)

    // A start that did not work keeps its request, also without its pane.
    let failed = try await start()
    team.close(failed.pane)
    #expect(row?.id == failed.id && row?.actions == [.retry, .remove])
  }

  @Test func removeClosesThePaneAndIsRefusedWhileAMissionIsOpen() async throws {
    let (id, pane) = try await start()
    try team.startSession(in: pane)
    _ = try await startMission(from: pane)
    try setMissions(.completed)
    #expect(throws: NewMissionRefusal.hasOpenMissions) { try launcher.remove(id) }
    #expect(row != nil && team.openPanes.contains(pane))
    try setMissions(.closed)
    try launcher.remove(id)
    #expect(row == nil && !team.openPanes.contains(pane))
    #expect(throws: NewMissionRefusal.notFound) { try launcher.remove(id) }
  }

  /// The agent continues in a new pane, and the old one is a shell of the person or is closed.
  @Test(arguments: [false, true])
  func removeClosesThePaneOfTheResumedAgent(oldPaneIsClosed: Bool) async throws {
    let (id, old) = try await start()
    try team.startSession(in: old)
    let agentID = try #require(team.agentID(old))
    team.endAgent(in: old)
    let current = try team.resumeOutside(agentID)
    if oldPaneIsClosed { team.close(old) }
    #expect(row?.pane?.surfaceID == current)
    try launcher.remove(id)
    #expect(team.openPanes == (oldPaneIsClosed ? [] : [old]))
  }

  /// The record has the old pane until Prowl knows that the agent continues in the new one.
  @Test func removeWaitsForTheEndOfAResume() async throws {
    let (id, old) = try await start()
    try team.startSession(in: old)
    let agentID = try #require(team.agentID(old))
    team.endAgent(in: old)
    let current = try team.resumeOutside(agentID, waits: true)
    #expect(row?.actions == [])
    #expect(throws: NewMissionRefusal.isResuming) { try launcher.remove(id) }
    #expect(row != nil && team.openPanes == [old, current])
    try team.confirmResume(agentID)
    #expect(row?.actions == [.remove])
    try launcher.remove(id)
    #expect(team.openPanes == [old] && row == nil)
  }

  @Test func aRowRemovedWhileItsLaunchGetsReadyStartsNoAgent() async throws {
    team.holdsPreparations = true
    let request = NewMissionRequest(text: "Fix the bug", profileID: team.profile.id.uuidString)
    let launcher = try launcher
    let start = Task { try await launcher.start(request) }
    for _ in 0..<1_000 where !team.isPreparing { await Task.yield() }
    try #require(team.isPreparing)
    try launcher.remove(#require(row).id)
    team.finishPreparation(succeeds: true)
    #expect(try await start.value.agentID == nil)
    #expect(team.launches.isEmpty && team.openPanes.isEmpty && row == nil)
  }

  @Test func theRowGoesAwayWhenItsPaneClosesAfterItsAgent() async throws {
    let (_, old) = try await start()
    try team.startSession(in: old)
    let agentID = try #require(team.agentID(old))
    team.endAgent(in: old)
    #expect(row?.status == .goneWithoutMission)
    let current = try team.resumeOutside(agentID)
    team.endAgent(in: current)
    team.close(old)
    #expect(row?.status == .goneWithoutMission)
    team.close(current)
    #expect(row == nil)
    // A resume from the list of ended agents brings it back.
    _ = try team.resumeOutside(agentID)
    #expect(row?.pane != nil)
  }
}
