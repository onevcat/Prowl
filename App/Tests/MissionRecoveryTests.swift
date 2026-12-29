import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The buttons of the app that bring a lead back (docs-ai 103.037), and the Needs You item for it.
@MainActor
struct MissionRecoveryTests {
  private let team: MissionTeamFixture
  private let mission: String

  init() async throws {
    team = try MissionTeamFixture()
    mission = try await team.start(from: team.person, brief: "Ship it").mission.id
  }

  private var lead: UUID { get throws { try team.pane(of: "lead", in: mission) } }

  private func facts(_ id: String? = nil) throws -> MissionFacts {
    let record = try #require(try team.store.mission(id: id ?? mission))
    return try team.store.missionFacts(of: record, needsYou: team.store.needsYouWithoutText(in: record.id))
  }

  private func recover(_ recovery: MissionRecovery, _ id: String? = nil) async -> String? {
    let failure = await team.teamCommands?.recover(id ?? mission, recovery) ?? nil
    await team.queue.flushAll()
    return failure
  }

  private func makeList() -> NeedsYouList {
    let list = NeedsYouList(store: team.store)
    list.recover = { [unowned team] in await team.teamCommands?.recover($0, $1) ?? nil }
    list.refresh()
    return list
  }

  // MARK: - Which buttons

  @Test func theButtonsFollowTheCause() {
    typealias Facts = MissionFacts
    func facts(
      _ state: MissionState, _ lead: MissionMemberState = .gone, _ interruption: Facts.Interruption = .quit
    ) -> Facts {
      Facts(state: state, interruption: interruption, members: [.init(party: .lead, state: lead)])
    }
    var (wasGone, failed) = (facts(.interrupted), facts(.interrupted))
    wasGone.wasLeadGone = true
    failed.didLeadFail = true
    func check(_ facts: Facts, _ recoveries: [MissionRecovery], isLeadGone: Bool) {
      #expect(facts.recoveries == recoveries && facts.isLeadGone == isLeadGone, "\(facts)")
    }
    check(facts(.running, .live), [], isLeadGone: false)
    check(facts(.running, .starting), [], isLeadGone: false)
    check(facts(.running), [.newSession, .resumeLead], isLeadGone: true)
    check(facts(.interrupted), [.resumeMission], isLeadGone: false)
    check(wasGone, [.newSession, .resumeMission], isLeadGone: true)
    check(failed, [.newSession, .resumeMission], isLeadGone: true)
    check(facts(.interrupted, .gone, .resume), [.newSession, .resumeMission], isLeadGone: true)
    check(facts(.interrupted, .gone, .reopen), [.newSession, .resumeLead], isLeadGone: true)
    check(facts(.interrupted, .starting, .resume), [], isLeadGone: false)
    check(facts(.starting), [], isLeadGone: false)
    check(facts(.completed), [], isLeadGone: false)
    check(facts(.closed), [], isLeadGone: false)
  }

  // MARK: - The commands

  @Test(arguments: [MissionRecovery.resumeLead, .newSession])
  func theLeadComesBackAndItsItemGoes(recovery: MissionRecovery) async throws {
    let list = makeList()
    #expect(list.items.isEmpty)
    team.close(try lead)
    list.refresh()
    let item = try #require(list.items.first)
    #expect(item.answers == [.recover(.newSession), .recover(.resumeLead)] && !item.takesText)
    // The lead has no pane to open.
    #expect(item.agentID == nil)
    let decision = try #require(NeedsYouDecision(.recover(recovery), to: item, text: ""))
    guard case .recover(mission, _, recovery) = decision else {
      Issue.record("Wrong decision: \(decision)")
      return
    }
    #expect(await list.answer(decision) == nil)
    list.refresh()
    #expect(try list.items.isEmpty && facts().recoveries.isEmpty)
    #expect(team.agentID(try lead) == "lead")
  }

  @Test func aQuitIsNoItemAndOneButtonStartsTheTree() async throws {
    let child = try await team.start(from: lead, place: .new(.init(repository: "repo"))).mission.id
    _ = try await team.assignTask("dev", "Write it", from: lead)
    try team.restart()
    #expect(makeList().items.isEmpty)
    #expect(try facts().recoveries == [.resumeMission])
    #expect(await recover(.resumeMission) == nil)
    #expect(try facts().recoveries.isEmpty && facts(child).recoveries.isEmpty)
    #expect(try team.store.missionMembers(of: mission).allSatisfy { $0.state == .live })
  }

  /// The item stays with its failure, and a resume that fails again gives no second reminder.
  @Test func aFailedResumeSaysWhy() async throws {
    let list = makeList()
    var new: [NeedsYouItem] = []
    list.changed = { new += $1 }
    team.close(try lead)
    list.refresh()
    let item = try #require(list.items.first)
    let version = item.version
    let decision = try #require(NeedsYouDecision(.recover(.resumeLead), to: item, text: ""))
    team.failingResumes = ["lead"]
    for _ in 1...2 {
      let failure = try #require(await list.answer(decision))
      #expect(!failure.message.isEmpty && failure != .other)
      list.refresh()
      #expect(list.items.map(\.version) == [version])
    }
    #expect(new.count == 1)
    team.failingResumes = []
    #expect(await list.answer(decision) == nil)
    team.close(try lead)
    list.refresh()
    // The next loss is a new item about the same Mission.
    #expect(new.count == 2 && list.items.map(\.id) == [mission] && list.items.first?.version != version)
  }

  @Test func aFailedResumeOfTheTreeNamesTheCauseOfTheLead() async throws {
    try team.restart()
    team.failingResumes = ["lead"]
    let failure = try #require(await recover(.resumeMission))
    #expect(!failure.contains("has no lead"))
    // The same button would fail each time, so now there is one more way.
    #expect(try facts().recoveries == [.newSession, .resumeMission])
    #expect(makeList().items.map(\.answers) == [[.recover(.newSession), .recover(.resumeMission)]])
    #expect(await recover(.newSession) == nil)
    #expect(try facts().recoveries.isEmpty && makeList().items.isEmpty)
  }

  @Test func aSecondClickDoesNotStartASecondLead() async throws {
    team.close(try lead)
    let count = team.launches.count
    async let first = recover(.resumeLead)
    async let second = recover(.resumeLead)
    _ = await (first, second)
    #expect(team.launches.count == count + 1)
  }

  /// The CLI brings the lead back, and the click comes before the app removes the buttons.
  @Test(arguments: [MissionRecovery.resumeLead, .newSession])
  func aLateClickDoesNotReplaceTheLead(recovery: MissionRecovery) async throws {
    let list = makeList()
    team.close(try lead)
    list.refresh()
    let item = try #require(list.items.first)
    let decision = try #require(NeedsYouDecision(.recover(recovery), to: item, text: ""))
    #expect(await recover(.resumeLead) == nil)
    let (pane, count) = (try lead, team.launches.count)
    #expect(await list.answer(decision) == .changed)
    // The row in the sidebar has no event, but the lead is there.
    #expect(await recover(recovery) != nil)
    #expect(try lead == pane && team.launches.count == count)
    // The lead is gone again. The person did not see this loss.
    team.close(pane)
    #expect(await list.answer(decision) == .changed)
    #expect(team.launches.count == count)
  }

  // MARK: - With other things that wait

  /// Nobody can return the result without the lead, so the row needs the buttons.
  @Test func aResultHidesTheItemButNotTheButtons() async throws {
    _ = try await team.report("Done", from: lead)
    team.close(try lead)
    let list = makeList()
    #expect(list.items.map(\.answers) == [[.return, .accept]])
    #expect(try facts().recoveries == [.newSession, .resumeLead])
  }

  @Test func theItemIsOnlyForTheMissionsOfThePerson() async throws {
    let child = try await team.start(from: lead, place: .new(.init(repository: "repo"))).mission.id
    team.close(try team.pane(of: "lead", in: child))
    #expect(makeList().items.isEmpty)
    #expect(try facts(child).recoveries == [.newSession, .resumeLead])
  }

  /// The end of a pause does not bring the lead back.
  @Test func aPauseHoldsNeitherTheReminderNorTheResumeOfTheTree() async throws {
    // The list keeps the store, so it must end before the restart.
    func reminders() throws -> Int {
      let list = makeList()
      var new = 0
      list.changed = { new += $1.count }
      team.close(try lead)
      list.refresh()
      return new
    }
    try team.store.setPaused(true, missionID: mission)
    #expect(try reminders() == 1)
    #expect(await recover(.newSession) != nil)
    try team.restart()
    #expect(await recover(.resumeMission) == nil)
    #expect(try facts().recoveries.isEmpty && team.store.pauses.holds(mission))
  }

  @Test func aClosedMissionHasNoItem() throws {
    team.close(try lead)
    #expect(makeList().items.count == 1)
    try team.dispatches.closeMissions([mission], by: .person, actor: "person")
    #expect(makeList().items.isEmpty)
  }
}
