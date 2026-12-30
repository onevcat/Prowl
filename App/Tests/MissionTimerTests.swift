import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct MissionTimerTests {
  private let day: TimeInterval = 86_400

  private final class Time {
    var date = Date(timeIntervalSinceReferenceDate: 100_000)
    var elapsed: TimeInterval = 0

    func advance(_ seconds: TimeInterval) {
      date.addTimeInterval(seconds)
      elapsed += seconds
    }
  }

  private func accept(in fixture: MissionTeamFixture) async throws -> String {
    let root = try fixture.openAgent("root")
    let id = try await fixture.start(from: root, brief: "Ship it").mission.id
    let lead = try fixture.pane(of: "lead", in: id)
    let task = try await fixture.report("Shipped", from: lead).task
    try await fixture.decide(.accept, task, assignment: 1, submission: 1, from: root)
    return id
  }

  @Test func onlyAnAcceptedResultStartsTheClock() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await accept(in: fixture)
    let list = MissionList(store: fixture.store, clock: TestClock())
    func timer() throws -> String {
      try fixture.store.database.run(
        "SELECT coalesce(json_type(body, '$.closeTimer'), '') FROM missions WHERE id = ?", [id])[0][0]
    }
    list.refresh()
    #expect(try timer() == "")
    list.start()
    #expect(list.rows?.first?.summary.isSeen == false)
    #expect(try timer() == "object")
    #expect(try fixture.store.needsYouWithoutText(in: id).isEmpty)
  }

  private func list(_ fixture: MissionTeamFixture, _ time: Time, clock: TestClock<Duration> = TestClock())
    -> MissionList
  {
    let list = MissionList(store: fixture.store, clock: clock)
    list.timers.now = { .init(date: time.date, uptime: time.elapsed) }
    list.start(offersCloseNotices: true)
    return list
  }

  @Test func theNoticeNeedsNoLookAndChangesNoAttentionOrOrder() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await accept(in: fixture)
    let time = Time()
    let clock = TestClock<Duration>()
    let list = list(fixture, time, clock: clock)
    let row = try #require(list.rows?.first)
    let log = try fixture.log(id)
    let version = try fixture.store.missionActivityVersion(of: id)
    time.advance(2 * day - 1)
    await clock.advance(by: .seconds(2 * day - 1))
    #expect(list.rows?.first?.closeNotice == nil)
    time.advance(1)
    await clock.advance(by: .seconds(1))
    let notice = try #require(list.rows?.first?.closeNotice)
    #expect(notice.closeAt == time.date.addingTimeInterval(day))
    #expect(notice.blockedReason == nil)
    #expect(list.rows?.first?.summary == row.summary)
    #expect(list.rows?.first?.place == row.place)
    time.advance(day - 1)
    list.refresh()
    #expect(list.timers.due.isEmpty)
    time.advance(1)
    list.refresh()
    #expect(list.timers.due == [id])
    #expect(try fixture.log(id) == log)
    #expect(try fixture.store.needsYouWithoutText(in: id).isEmpty)
    #expect(try fixture.store.missionActivityVersion(of: id) == version)
    #expect(try fixture.store.mission(id: id)?.state == .completed)
  }

  @Test func aMissedNoticeAndTimeOutsideTheAppDoNotCount() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await accept(in: fixture)
    let time = Time()
    do {
      let before = MissionList(store: fixture.store, clock: TestClock())
      before.timers.now = { .init(date: time.date, uptime: time.elapsed) }
      before.start()
      time.advance(5 * day)
      before.refresh()
      #expect(before.rows?.first?.closeNotice == nil && before.timers.due.isEmpty)
    }
    do {
      let first = list(fixture, time)
      #expect(first.rows?.first?.closeNotice?.closeAt == time.date.addingTimeInterval(day))
      time.advance(123)
      first.saveCloseTimers()
    }
    try fixture.restart()
    time.advance(10 * day)
    time.elapsed = 0
    let second = list(fixture, time)
    #expect(second.rows?.first?.closeNotice?.closeAt == time.date.addingTimeInterval(day - 123))
    time.date.addTimeInterval(2 * day)
    second.refresh()
    #expect(second.timers.due.isEmpty)
    time.advance(day - 123)
    second.refresh()
    #expect(second.timers.due == [id])
  }

  @Test func aPostponementIsFromNowAndAnOldButtonCannotDoItAgain() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await accept(in: fixture)
    let time = Time()
    let list = list(fixture, time)
    time.advance(2 * day)
    list.refresh()
    let old = try #require(list.rows?.first?.closeNotice)
    time.advance(123)
    #expect(list.keepOpen(id, notice: old) == .postponed)
    #expect(list.rows?.first?.closeNotice == nil)
    time.advance(2 * day - 1)
    list.refresh()
    #expect(list.rows?.first?.closeNotice == nil)
    time.advance(1)
    list.refresh()
    let next = try #require(list.rows?.first?.closeNotice)
    #expect(next.closeAt == time.date.addingTimeInterval(day))
    #expect(list.keepOpen(id, notice: old) == .stale)
    #expect(list.rows?.first?.closeNotice == next)
    try fixture.store.recordMissionActivity(in: id, person: true)
    time.advance(1)
    #expect(list.keepOpen(id, notice: next) == .stale)
    list.refresh()
    #expect(list.rows?.first?.closeNotice == nil)
    time.advance(day)
    list.refresh()
    #expect(list.rows?.first?.closeNotice == nil && list.timers.due.isEmpty)
  }

  @Test func aVisibleNoticeStillWorksAfterAReadFailure() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await accept(in: fixture)
    let time = Time()
    let list = list(fixture, time)
    time.advance(2 * day)
    list.refresh()
    let notice = try #require(list.rows?.first?.closeNotice)
    time.advance(day - 1)
    list.refresh()
    // The last good row stays on screen. The store recovers before the next scheduled read.
    let database = fixture.store.database
    try database.run("SAVEPOINT unreadable")
    try database.run("UPDATE missions SET body = 'unreadable' WHERE id = ?", [id])
    list.refresh()
    #expect(list.keepOpen(id, notice: notice) == .retry)
    try database.run("ROLLBACK TO unreadable")
    try database.run("RELEASE unreadable")
    #expect(list.rows?.first?.closeNotice == notice)
    #expect(list.keepOpen(id, notice: notice) == .postponed)
    time.advance(1)
    list.refresh()
    #expect(list.timers.due.isEmpty && list.rows?.first?.closeNotice == nil)
    time.advance(2 * day - 1)
    list.refresh()
    #expect(list.rows?.first?.closeNotice?.closeAt == time.date.addingTimeInterval(day))
  }

  @Test(arguments: [false, true])
  func aPostponementCanBeRetriedAfterATemporaryFailure(pendingInput: Bool) async throws {
    let fixture = try MissionTeamFixture()
    let id = try await accept(in: fixture)
    let time = Time()
    let list = list(fixture, time)
    time.advance(2 * day)
    list.refresh()
    let notice = try #require(list.rows?.first?.closeNotice)
    time.advance(day - 1)
    list.refresh()
    let store = fixture.store
    if pendingInput {
      store.pendingActivity.insert("other-pane")
    } else {
      try store.database.run(
        "CREATE TEMP TRIGGER refuse BEFORE UPDATE ON missions BEGIN SELECT RAISE(ABORT, 'test'); END")
    }
    #expect(list.keepOpen(id, notice: notice) == .retry)
    #expect(list.rows?.first?.closeNotice == notice)
    if pendingInput {
      store.pendingActivity.remove("other-pane")
    } else {
      try store.database.run("DROP TRIGGER refuse")
    }
    #expect(list.keepOpen(id, notice: notice) == .postponed)
    time.advance(1)
    list.refresh()
    #expect(list.timers.due.isEmpty && list.rows?.first?.closeNotice == nil)
  }

  @Test(arguments: [false, true])
  func noNoticeForWorkAfterAnAccept(seen: Bool) async throws {
    let fixture = try MissionTeamFixture()
    let id = try await accept(in: fixture)
    if seen { try fixture.store.markMissionSeen(id) }
    let time = Time()
    let list = list(fixture, time)
    time.advance(2 * day)
    list.refresh()
    #expect(list.rows?.first?.closeNotice != nil)
    fixture.store.memberActivity = { _ in .init(isWorking: true) }
    list.refresh()
    #expect(list.rows?.first?.isLeadWorking == true && list.rows?.first?.closeNotice == nil)
    #expect(list.rows?.first?.summary.isSeen == seen)
    fixture.store.memberActivity = { _ in .init(hasBackgroundWork: true) }
    time.advance(4 * day)
    list.refresh()
    #expect(list.rows?.first?.closeNotice == nil)
    fixture.store.memberActivity = { _ in .init() }
    list.refresh()
    #expect(list.rows?.first?.closeNotice == nil && list.rows?.first?.summary.isSeen == seen)
    time.advance(2 * day)
    list.refresh()
    #expect(list.rows?.first?.closeNotice?.closeAt == time.date.addingTimeInterval(day))
  }

  @Test func observingTheTimerDoesNotEndATypingBatch() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await accept(in: fixture)
    let lead = try fixture.pane(of: "lead", in: id)
    let time = Time()
    let list = list(fixture, time)
    time.advance(2 * day)
    list.refresh()
    #expect(list.rows?.first?.closeNotice != nil)
    var commits = 0
    fixture.store.database.didCommit.append { commits += 1 }
    for _ in 0..<5 {
      fixture.queue.personEdited(lead)
      list.refresh()
    }
    #expect(commits == 1)
    #expect(list.rows?.first?.closeNotice == nil)
  }

  @Test func neitherMissingHistoryNorAnUncertainWriteCanMakeATimerDue() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await accept(in: fixture)
    try fixture.store.database.run(
      "UPDATE missions SET changed = 0, body = json_remove(body, '$.activity') WHERE id = ?", [id])
    let time = Time()
    let list = list(fixture, time)
    #expect(list.rows?.first?.closeNotice == nil)
    time.advance(2 * day)
    list.refresh()
    #expect(list.rows?.first?.closeNotice != nil)
    fixture.store.pendingActivity.insert("deferred")
    time.advance(day)
    list.refresh()
    #expect(list.timers.due.isEmpty && list.rows?.first?.closeNotice == nil)
    try fixture.store.recordMissionActivity(in: id)
    fixture.store.pendingActivity.removeAll()
    list.refresh()
    #expect(list.timers.due.isEmpty && list.rows?.first?.closeNotice == nil)
    time.advance(2 * day)
    list.refresh()
    #expect(list.rows?.first?.closeNotice?.closeAt == time.date.addingTimeInterval(day))
  }

  @Test func completionWithoutAnAcceptedBriefIsNotEnough() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await fixture.start(from: fixture.person).mission.id
    try fixture.store.setState(.completed, of: id, actor: "app")
    let time = Time()
    let list = list(fixture, time)
    time.advance(8 * day)
    list.refresh()
    #expect(list.rows?.first?.summary.state == .completed)
    #expect(list.rows?.first?.closeNotice == nil && list.timers.due.isEmpty)
    #expect(list.timers.wakeIn == nil)
  }

  /// The person can hide the Missions, and then no row can show the notice.
  @Test func withoutTheRowsNoTimeOfTheNoticeRuns() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await accept(in: fixture)
    let time = Time()
    let list = list(fixture, time)
    time.advance(2 * day)
    list.refresh()
    let notice = try #require(list.rows?.first?.closeNotice)
    time.advance(3600)
    list.setOffersCloseNotices(false)
    #expect(list.rows?.first?.closeNotice == nil)
    #expect(list.keepOpen(id, notice: notice) == .stale)
    time.advance(9 * day)
    list.refresh()
    #expect(list.timers.due.isEmpty && list.timers.wakeIn == nil)
    list.setOffersCloseNotices(true)
    #expect(list.rows?.first?.closeNotice?.closeAt == time.date.addingTimeInterval(day - 3600))
    #expect(list.timers.due.isEmpty)
  }

  @Test func aCrashKeepsOnlyTheNoticeTimeAlreadySaved() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await accept(in: fixture)
    let time = Time()
    do {
      let list = list(fixture, time)
      time.advance(2 * day)
      list.refresh()
      time.advance(3600)
      list.refresh()
      time.advance(120)
      list.refresh()
    }
    try fixture.restart()
    time.advance(day)
    let list = list(fixture, time)
    #expect(list.rows?.first?.closeNotice?.closeAt == time.date.addingTimeInterval(day - 3600))
    #expect(!list.timers.due.contains(id))
  }
}
