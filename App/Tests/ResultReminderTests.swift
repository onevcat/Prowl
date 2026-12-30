import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// A result that nobody settles stops its reminders after a day of Prowl (docs-ai 103.050).
@MainActor
struct ResultReminderTests {
  private let day: TimeInterval = 86_400

  private final class Time {
    var uptime: TimeInterval = 1_000
  }

  private struct Team {
    let fixture: MissionTeamFixture
    let mission: String
    let lead: UUID
    var brief = ""

    var person: UUID { fixture.person }
  }

  private func makeTeam() async throws -> Team {
    let fixture = try MissionTeamFixture()
    let mission = try await fixture.start(from: fixture.person).mission.id
    return Team(fixture: fixture, mission: mission, lead: try fixture.pane(of: "lead", in: mission))
  }

  private func makeTeamWithResult() async throws -> Team {
    var team = try await makeTeam()
    team.brief = try await team.fixture.report("Shipped", from: team.lead).task
    return team
  }

  private func makeList(_ team: Team, _ time: Time) -> NeedsYouList {
    let list = NeedsYouList(store: team.fixture.store, clock: TestClock())
    list.reminders.uptime = { time.uptime }
    list.start()
    return list
  }

  /// The commit of the clock gives the next read.
  private func pass(_ seconds: TimeInterval, _ time: Time, _ list: NeedsYouList) {
    time.uptime += seconds
    list.refresh()
    list.refresh()
  }

  /// On a slow machine, a task can start its sleep after the clock moved, so one step is not always sufficient.
  private func advance(_ clock: TestClock<Duration>, until condition: () -> Bool) async {
    for _ in 0..<100 {
      if condition() { return }
      await clock.advance(by: .seconds(60))
    }
  }

  private func row(_ team: Team) throws -> MissionRow {
    let list = MissionList(store: team.fixture.store, clock: TestClock())
    list.start()
    return try #require(list.rows?.first { $0.id == team.mission })
  }

  @Test func aResultIsQuietAfterADayAndGivesNoSecondReminder() async throws {
    let team = try await makeTeamWithResult()
    let clock = TestClock()
    let start = clock.now
    let list = NeedsYouList(store: team.fixture.store, clock: clock)
    list.reminders.uptime = { start.duration(to: clock.now) / .seconds(1) }
    list.start()
    // Nothing here refreshes this list: the change itself must reach it.
    let missions = MissionList(store: team.fixture.store, clock: TestClock())
    missions.start()
    var new: [String] = []
    list.changed = { new += $1.map(\.id) }
    let log = try team.fixture.log(team.mission)
    await clock.advance(by: .seconds(day - 1))
    #expect(list.items.map(\.isQuiet) == [false])
    #expect(missions.rows?.map(\.rank) == [.needsYou])
    await advance(clock) { missions.rows?.map(\.rank) == [.oldResult] }
    #expect(list.items.map(\.isQuiet) == [true])
    #expect(missions.rows?.map(\.rank) == [.oldResult])
    // The result, the log and the answers of `prowl mission status` do not change.
    #expect(new.isEmpty)
    #expect(try team.fixture.log(team.mission) == log)
    #expect(try row(team).summary.state == .needsYou)
    #expect(list.items.first?.answers == [.return, .accept])
  }

  @Test func onlyTheTimeInTheAppCounts() async throws {
    let team = try await makeTeamWithResult()
    let time = Time()
    // A list keeps the store open, so each one must go before the restart.
    do {
      let first = makeList(team, time)
      time.uptime += 100
      first.saveReminders()
    }
    try team.fixture.restart()
    // 30 hours later in a new process. The uptime of the Mac says nothing about the time without Prowl.
    time.uptime += 30 * 3_600
    do {
      let second = makeList(team, time)
      #expect(second.items.map(\.isQuiet) == [false])
      pass(day - 101, time, second)
      #expect(second.items.map(\.isQuiet) == [false])
      pass(1, time, second)
      #expect(second.items.map(\.isQuiet) == [true])
    }
    try team.fixture.restart()
    #expect(makeList(team, time).items.map(\.isQuiet) == [true])
  }

  /// A crash loses ten minutes at most.
  @Test func theClockSavesItsTimeWhileItRuns() async throws {
    let team = try await makeTeamWithResult()
    let time = Time()
    pass(600, time, makeList(team, time))
    try team.fixture.restart()
    let list = makeList(team, time)
    pass(day - 601, time, list)
    #expect(list.items.map(\.isQuiet) == [false])
    pass(1, time, list)
    #expect(list.items.map(\.isQuiet) == [true])
  }

  /// Nothing else wakes the list, so a read that fails must start the next one. It counts no time that it cannot check.
  @Test(arguments: [false, true]) func aFailedReadStartsTheNextOne(atStart: Bool) async throws {
    let team = try await makeTeamWithResult()
    let (database, clock) = (team.fixture.store.database, TestClock())
    let start = clock.now
    let list = NeedsYouList(store: team.fixture.store, clock: clock)
    list.reminders.uptime = { start.duration(to: clock.now) / .seconds(1) }
    // The empty table hides the real one.
    func fail() throws { try database.run("CREATE TEMP TABLE questions (id TEXT)") }
    if atStart { try fail() }
    list.start()
    #expect(list.items.isEmpty == atStart)
    await clock.advance(by: .seconds(100))
    if !atStart {
      try fail()
      list.refresh()
    }
    try database.run("DROP TABLE temp.questions")
    // From here only the clock wakes the list.
    await advance(clock) { !list.items.isEmpty }
    // The clock can be one step after the read. The 100 seconds before the failed read do not count.
    await clock.advance(by: .seconds(day - 61))
    #expect(list.items.map(\.isQuiet) == [false])
    await advance(clock) { list.items.first?.isQuiet == true }
    #expect(list.items.map(\.isQuiet) == [true])
  }

  /// The pause holds the reminder, so its time does not count.
  @Test(arguments: [false, true]) func aPauseStopsTheClock(ofAll: Bool) async throws {
    let team = try await makeTeamWithResult()
    let (store, time) = (team.fixture.store, Time())
    let list = makeList(team, time)
    time.uptime += 100
    try store.setPaused(true, missionID: ofAll ? nil : team.mission)
    list.refresh()
    pass(2 * day, time, list)
    #expect(list.items.first { $0.id == team.brief }?.isQuiet == false)
    try store.setPaused(false, missionID: ofAll ? nil : team.mission)
    list.refresh()
    pass(day - 101, time, list)
    #expect(list.items.map(\.isQuiet) == [false])
    pass(1, time, list)
    #expect(list.items.map(\.isQuiet) == [true])
  }

  @Test func aNewSubmissionRemindsAgain() async throws {
    let team = try await makeTeamWithResult()
    let time = Time()
    let list = makeList(team, time)
    pass(day, time, list)
    #expect(list.items.map(\.isQuiet) == [true])
    try await team.fixture.decide(.return, team.brief, assignment: 1, submission: 1, from: team.person)
    list.refresh()
    var new: [String] = []
    list.changed = { new += $1.map(\.version) }
    _ = try await team.fixture.report("Shipped again", from: team.lead)
    list.refresh()
    #expect(new == ["\(team.brief).2.2"] && list.items.map(\.isQuiet) == [false])
    pass(day - 1, time, list)
    #expect(list.items.map(\.isQuiet) == [false])
    pass(1, time, list)
    #expect(list.items.map(\.isQuiet) == [true])
  }

  @Test func aFailedResultAndAQuestionNeverGetQuiet() async throws {
    let failed = try await makeTeam()
    _ = try await failed.fixture.run(
      .report(.init(kind: .result, outcome: .failed, summary: "No access")), from: failed.lead
    ).get(MissionReportPayload.self)
    let asking = try await makeTeam()
    for kind in [MissionQuestionKind.judgment, .approval] {
      _ = try asking.fixture.store.reportQuestion(
        id: "\(kind)", kind: kind, from: (asking.lead, "lead"), taskID: nil, text: "Which one?")
    }
    for (team, count) in [(failed, 1), (asking, 2)] {
      let time = Time()
      let list = makeList(team, time)
      pass(3 * day, time, list)
      #expect(list.items.map(\.isQuiet) == Array(repeating: false, count: count))
      #expect(try row(team).rank == .needsYou)
    }
  }

  /// The row is as loud as the most urgent thing in the Mission.
  @Test func aQuestionOrAnAutomaticPauseBringsTheRowBack() async throws {
    let team = try await makeTeamWithResult()
    let (store, time) = (team.fixture.store, Time())
    pass(day, time, makeList(team, time))
    #expect(try row(team).rank == .oldResult)
    _ = try store.reportQuestion(
      id: "q", kind: .judgment, from: (team.lead, "lead"), taskID: nil, text: "Which one?")
    #expect(try row(team).rank == .needsYou)
    _ = try store.withdrawQuestion(id: "q", by: "lead")
    #expect(try row(team).rank == .oldResult)
    try store.setPaused(true, missionID: team.mission)
    #expect(try row(team).rank == .oldResult)
    try store.setPaused(false, missionID: team.mission)
    for _ in 1...20 { try store.recordWake(in: team.mission, obligations: ["item"], at: .now) }
    #expect(store.pauses.automatic == [team.mission])
    #expect(try row(team).rank == .needsYou)
  }

  /// One field in the JSON of the Mission, so the version of the database stays.
  @Test func anotherVersionOfTheResultHasItsOwnTime() async throws {
    let team = try await makeTeamWithResult()
    let store = team.fixture.store
    try store.saveResultReminder(.init(version: "\(team.brief).1.1", shown: 5), in: team.mission)
    #expect(try store.resultReminder(in: team.mission)?.shown == 5)
    try store.saveResultReminder(.init(version: "\(team.brief).9.9", shown: 2 * day), in: team.mission)
    #expect(try store.needsYou().map(\.isQuiet) == [false])
  }
}
