import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct MissionIdleCloseTests {
  private let day = MissionCloseTimer.day

  @MainActor
  private final class Run {
    let team: MissionTeamFixture
    let id: String
    let lead: UUID
    let clock = TestClock<Duration>()
    let list: MissionList
    var seconds: TimeInterval = 0
    var inspections = 0
    var inspect: () async throws -> MissionIdleHold? = { nil }

    init(enabled: Bool = true) async throws {
      let fixture = try MissionTeamFixture()
      team = fixture
      id = try await fixture.start(from: fixture.person).mission.id
      lead = try fixture.pane(of: "lead", in: id)
      let brief = try await fixture.report("Complete", from: lead)
      try await fixture.decide(.accept, brief.task, assignment: 1, submission: 1, from: fixture.person)
      list = MissionList(store: fixture.store, clock: clock)
      list.timers.now = { [unowned self] in .init(date: Date(timeIntervalSinceReferenceDate: seconds), uptime: seconds)
      }
      list.idleClose = MissionIdleClose(
        inspect: { [unowned self] _ in
          inspections += 1
          return try await inspect()
        },
        closer: { [unowned fixture] in fixture.closer })
      list.start(offersCloseNotices: enabled)
      advance(2 * MissionCloseTimer.day)
    }

    func advance(_ interval: TimeInterval) {
      seconds += interval
      list.refresh()
    }

    func finish() async {
      await list.idleClose?.checks[id]?.value
    }

    var notice: MissionCloseNotice? { list.rows?.first?.closeNotice }
  }

  @Test func closesOnceAndOnlyAfterTheNotice() async throws {
    let run = try await Run()
    run.advance(day - 1)
    #expect(run.team.ended.isEmpty)
    run.advance(1)
    run.list.refresh()
    await run.finish()
    #expect(run.inspections == 1)
    #expect(run.team.ended == [run.lead])
    #expect(try run.team.store.closedMissions().map(\.reason) == [MissionCloseReason(kind: "inactive")])
    #expect(try run.team.store.missions(using: run.team.worktrees[0].id).isEmpty)
  }

  @Test func noOfferMeansNoAction() async throws {
    let run = try await Run(enabled: false)
    run.advance(10 * day)
    await run.finish()
    #expect(run.inspections == 0)
    #expect(run.team.ended.isEmpty)
  }

  @Test(arguments: [false, true])
  func postponingWhileGitRunsInvalidatesBothSuccessAndFailure(blocked: Bool) async throws {
    let run = try await Run()
    let notice = try #require(run.notice)
    let version = try #require(try run.team.store.missionActivityVersion(of: run.id))
    run.inspect = { [unowned run] () async throws -> MissionIdleHold? in
      await Task.yield()
      #expect(run.list.keepOpen(run.id, notice: notice) == .postponed)
      let current = try run.team.store.missionActivityVersion(of: run.id)
      #expect(current == version)
      return blocked ? .unpushed : nil
    }
    run.advance(day)
    await run.finish()
    #expect(run.inspections == 1)
    #expect(run.team.ended.isEmpty)
    #expect(try run.team.store.closedMissions().isEmpty)
    #expect(run.notice == nil)
    run.advance(2 * day)
    let next = try #require(run.notice)
    #expect(next.timerID != notice.timerID && next.blockedReason == nil)
    #expect(next.closeAt == Date(timeIntervalSinceReferenceDate: 6 * day))
  }

  @Test func aProtectedPaneRetriesOnlyTheNextDay() async throws {
    let run = try await Run()
    run.team.protected[run.lead] = [.recentInput]
    run.advance(day)
    await run.finish()
    // There is no more input or manual refresh after the refusal.
    await waitUntil { run.notice?.blockedReason != nil }
    #expect(run.list.timers.due.isEmpty)
    try #require(run.list.timers.wakeIn == day)
    run.team.protected = [:]
    run.seconds += day - 1
    await run.clock.advance(by: .seconds(day - 1))
    #expect(run.team.ended.isEmpty)
    #expect(run.inspections == 1)
    run.seconds += 1
    await run.clock.advance(by: .seconds(1))
    await waitUntil { !run.team.ended.isEmpty }
    #expect(run.inspections == 2)
    #expect(run.team.ended == [run.lead])
  }

  enum Change: CaseIterable { case input, task, pause, reopen, replaced, error }

  @Test(arguments: Change.allCases)
  func aChangeDuringInspectionCannotCloseTheMission(_ change: Change) async throws {
    let run = try await Run()
    run.inspect = { [unowned run] in
      let team = run.team
      switch change {
      case .input: team.queue.personEdited(run.lead)
      case .task: _ = try await team.assignTask("dev", "Fix a typo", from: run.lead)
      case .pause: try team.store.setPaused(true, missionID: run.id)
      case .reopen:
        _ = try await team.closer?.close(run.id, by: .person)
        _ = try await team.run(.reopen(id: run.id), from: team.person).get(MissionReopenPayload.self)
      case .replaced: team.store.worktreeRefusal = { _ in .worktreeChanged }
      case .error: throw CocoaError(.fileReadUnknown)
      }
      return nil
    }
    run.advance(day)
    await run.finish()
    #expect(run.inspections == 1)
    if change == .reopen {
      #expect(try run.team.store.mission(id: run.id)?.state == .running)
      #expect(run.team.ended == [run.lead])
    } else {
      #expect(run.team.ended.isEmpty)
    }
    if change == .error || change == .replaced {
      await waitUntil { run.notice?.blockedReason != nil }
    } else {
      await waitUntil { run.notice == nil }
    }
  }

  /// A pause is an act of the person, so the three days start again at its end. The old reason goes with the old plan.
  @Test(arguments: [false, true]) func aPauseStartsTheThreeDaysAgain(ofAllMissions: Bool) async throws {
    let run = try await Run()
    run.inspect = { .noRemote }
    run.advance(day)
    await run.finish()
    await waitUntil { run.notice?.blockedReason != nil }
    let missionID = ofAllMissions ? nil : run.id
    try run.team.store.setPaused(true, missionID: missionID)
    await waitUntil { run.notice == nil }
    run.advance(4 * day)
    try run.team.store.setPaused(false, missionID: missionID)
    run.list.refresh()
    run.advance(2 * day - 1)
    #expect(run.notice == nil)
    run.advance(1)
    let notice = try #require(run.notice)
    #expect(notice.blockedReason == nil)
    #expect(run.inspections == 1 && run.team.ended.isEmpty)
  }

  @Test func theRetryAndReasonSurviveRestartAndCanBePostponed() async throws {
    let team: MissionTeamFixture
    let id: String
    let notice: MissionCloseNotice
    do {
      let run = try await Run()
      team = run.team
      id = run.id
      run.inspect = { .noRemote }
      run.advance(day)
      await run.finish()
      await waitUntil { run.notice?.blockedReason != nil }
      notice = try #require(run.notice)
      #expect(notice.blockedReason == "There is no remote branch to compare with this worktree.")
      #expect(notice.closeAt == Date(timeIntervalSinceReferenceDate: 4 * day))
    }
    try team.restart()
    let next = MissionList(store: team.store, clock: TestClock())
    next.timers.now = { .init(date: Date(timeIntervalSinceReferenceDate: 4 * day - 1), uptime: 0) }
    next.start(offersCloseNotices: true)
    #expect(next.rows?.first?.closeNotice == notice)
    #expect(next.timers.due.isEmpty)
    #expect(next.keepOpen(id, notice: notice) == .postponed)
    #expect(next.rows?.first?.closeNotice == nil)
  }
}
