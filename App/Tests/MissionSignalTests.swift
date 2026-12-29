import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct MissionSignalTests {
  private func summary(_ team: MissionTeamFixture, _ id: String) throws -> MissionSummary {
    let mission = try #require(try team.store.mission(id: id))
    return try #require(try team.store.missionSummary(of: mission, needsYou: []))
  }

  @Test func oneLeadNoticePerPermissionPrompt() async throws {
    let team = try MissionTeamFixture()
    team.store.memberActivity = { [weak queue = team.queue] in queue?.activity(in: $0.uuidString) ?? .init() }
    let mission = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    let owner = try #require(team.agentID(lead))
    _ = try await team.assignTask("dev", "One", from: lead)
    let dev = try team.pane(of: "dev-1", in: mission).uuidString
    func change(_ reason: ProgramStatusReason) {
      team.queue.targetChanged(dev, state: .blocked, reason: .programStatus(reason))
    }
    func notices() throws -> [InboxItem] {
      try team.store.unreadInbox(for: owner, forDelivery: true).filter { $0.kind.rawValue == "member_blocked" }
    }
    for kind in [GhosttyProgramStatusReport.Kind.auth, .question, nil] { change(.blocked(kind)) }
    #expect(try notices().isEmpty)
    try team.store.setPaused(true, missionID: mission)
    change(.blocked(.permission))
    change(.blocked(.permission))
    await team.queue.flushAll()
    let first = try #require(try notices().first)
    #expect(try notices().count == 1 && first.state == .queued && !first.wake)
    #expect(try summary(team, mission).text.contains("One inbox item is waiting"))
    #expect(try summary(team, mission).state == .needsYou)
    team.queue.targetChanged(dev, state: .working)
    try team.store.setPaused(false, missionID: mission)
    await team.queue.flushAll()
    #expect(try notices().isEmpty)
    #expect(!team.typed.contains { $0.line.contains(first.id) })
    change(.childBlocked(.permission))
    change(.childBlocked(.permission))
    await team.queue.flushAll()
    let next = try #require(try notices().first)
    #expect(next.id != first.id && next.state == .queued && !next.wake)
    #expect(!team.typed.contains { $0.pane == lead })
    let message = InboxItem(id: "real", kind: .message, sender: "Peer", wake: true)
    _ = try team.queue.enqueueInbox(message, body: "Work", target: lead.uuidString, recipient: owner)
    await team.queue.flushAll()
    let lines = team.typed.filter { $0.pane == lead }
    #expect(lines.count == 1 && lines[0].line.contains(next.id) && lines[0].line.contains("real"))
    let body = try #require(try team.store.readInbox(id: next.id, for: owner)?.body)
    #expect(body.contains("dev-1") && body.contains("permission"))
    team.queue.targetChanged(lead.uuidString, state: .blocked, reason: .programStatus(.blocked(.permission)))
    #expect(try notices().isEmpty)
  }

  @Test(arguments: [false, true])
  func onlyAFailedTurnShowsARuntimeError(hook: Bool) async throws {
    let team = try MissionTeamFixture()
    team.store.memberActivity = { [weak queue = team.queue] in queue?.activity(in: $0.uuidString) ?? .init() }
    let mission = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: mission).uuidString
    func turn(_ end: AgentTurnEnd, id: String) {
      team.queue.targetChanged(lead, state: .working, hookCountsTurns: hook)
      if hook {
        team.queue.hookEndedTurn(lead, turn: .init(session: "lead", id: id, hookStartedAt: .now), end: end)
      }
      team.queue.targetChanged(lead, state: .done, hookCountsTurns: hook) { end }
    }
    turn(.interrupted, id: "interrupted")
    #expect(try summary(team, mission).state != .problem)
    turn(.failed, id: "failed")
    team.queue.targetChanged(lead, state: .idle, hookCountsTurns: hook)
    let failed = try summary(team, mission)
    #expect(failed.state == .problem && failed.text.contains("error"))
    if hook {
      func finish(_ id: String) {
        team.queue.hookEndedTurn(lead, turn: .init(session: "lead", id: id, hookStartedAt: .now), end: .finished)
      }
      finish("failed")
      #expect(try summary(team, mission).state == .problem)
      finish("retry")
    } else {
      turn(.finished, id: "retry")
    }
    #expect(try summary(team, mission).state != .problem)
  }

  @Test func aRoleCanWaitForPermissionOrEndWithAnError() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    let owner = try #require(team.agentID(lead))
    let run = UUID()
    try team.store.saveWorkflowRun(
      .init(
        id: run, name: "Pair", worktreeID: "wt", root: "/w",
        status: .init(state: "running", step: nil, dependent: nil, attention: nil), startedAt: .now, updatedAt: .now,
        finishedAt: nil, directory: "pair", sourcePaneID: lead, participants: [:], sessions: [:]))
    let launch = try #require(
      try team.store.reserve(
        MissionWorkflowPane(runID: run, role: "reviewer"), startedBy: .init(surfaceID: lead, agentID: owner)))
    let pane = UUID()
    try team.store.bind(launch, to: pane, agentID: nil)
    team.store.memberActivity = { [weak queue = team.queue] in queue?.activity(in: $0.uuidString) ?? .init() }
    let target = pane.uuidString
    team.queue.targetChanged(target, state: .blocked, reason: .programStatus(.blocked(.permission)))
    await team.queue.flushAll()
    #expect(try summary(team, mission).state == .needsYou)
    #expect(try team.store.unreadInbox(for: owner).count { $0.kind.rawValue == "member_blocked" } == 1)
    team.queue.targetChanged(target, state: .working)
    team.queue.targetChanged(target, state: .done) { .failed }
    let failure = try summary(team, mission)
    #expect(failure.state == .problem && failure.text.contains("reviewer"))
    team.queue.targetClosed(target)
    #expect(try summary(team, mission).state != .problem)
  }

  @Test func aPromptCannotSurviveItsPane() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    let owner = try #require(team.agentID(lead))
    _ = try await team.assignTask("dev", "One", from: lead)
    let dev = try team.pane(of: "dev-1", in: mission).uuidString
    try team.store.setPaused(true, missionID: mission)
    team.queue.targetChanged(dev, state: .blocked, reason: .programStatus(.blocked(.permission)))
    let id = try #require(try team.store.unreadInbox(for: owner).first { $0.kind.rawValue == "member_blocked" }?.id)
    try team.restart()
    #expect(try team.store.unreadInbox(for: owner).allSatisfy { $0.id != id })
    let old = try #require(try team.store.readInbox(id: id, for: owner))
    #expect(old.item.historical == true && old.body.contains("no longer active"))
  }

  @Test func anEmptyRetryNudgesOnlyTheHolder() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    let task = try await team.assignTask("dev", "One", from: lead)
    let dev = try team.pane(of: "dev-1", in: mission)
    let giver = try #require(team.agentID(lead))
    let holder = try #require(team.agentID(dev))
    func finish(_ end: AgentTurnEnd) {
      team.queue.targetChanged(dev.uuidString, state: .working)
      if end == .failed {
        team.queue.targetChanged(dev.uuidString, state: .blocked, reason: .programStatus(.blocked(.permission)))
      }
      team.queue.targetChanged(dev.uuidString, state: .done) { end }
    }
    finish(.failed)
    await team.queue.flushAll()
    let report = try #require(try team.store.unreadInbox(for: giver).first { $0.task?.id == task })
    #expect(report.kind == .noAction && report.state == .delivered)
    _ = try team.store.readInbox(id: report.id, for: giver)
    #expect(try team.store.unreadInbox(for: holder).isEmpty)
    finish(.finished)
    await team.queue.flushAll()
    let retry = try team.store.unreadInbox(for: holder)
    #expect(retry.map(\.kind) == [.reminder] && retry.first?.task?.id == task)
    #expect(try team.store.unreadInbox(for: giver).isEmpty)
    #expect(team.typed.count { $0.pane == lead } == 1)
  }

  @Test(arguments: [true, false])
  func aDelayedNoticeStillRequiresTheSamePrompt(active: Bool) async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    let owner = try #require(team.agentID(lead))
    _ = try await team.assignTask("dev", "One", from: lead)
    let dev = try team.pane(of: "dev-1", in: mission).uuidString
    try team.store.database.run(
      """
      CREATE TRIGGER refuse BEFORE INSERT ON inbox_items WHEN json_extract(NEW.header, '$.kind') = 'member_blocked'
      BEGIN SELECT RAISE(ABORT, 'test'); END
      """)
    team.queue.targetChanged(dev, state: .blocked, reason: .programStatus(.blocked(.permission)))
    #expect(try team.store.unreadInbox(for: owner).isEmpty)
    if !active { team.queue.targetChanged(dev, state: .working) }
    try team.store.database.run("DROP TRIGGER refuse")
    await team.queue.flushAll()
    await team.queue.flushAll()
    let items = try team.store.unreadInbox(for: owner)
    #expect(items.map(\.kind) == (active ? [.memberBlocked] : []))
    #expect(!team.typed.contains { $0.pane == lead })
  }

  @Test func aFailedWithdrawalCannotDeliverAStalePrompt() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    let owner = try #require(team.agentID(lead))
    _ = try await team.assignTask("dev", "One", from: lead)
    let dev = try team.pane(of: "dev-1", in: mission).uuidString
    try team.store.setPaused(true, missionID: mission)
    team.queue.targetChanged(dev, state: .blocked, reason: .programStatus(.blocked(.permission)))
    let item = try #require(try team.store.unreadInbox(for: owner).first)
    try team.store.database.run(
      """
      CREATE TRIGGER refuse BEFORE UPDATE ON inbox_items WHEN json_extract(NEW.header, '$.historical') = 1
      BEGIN SELECT RAISE(ABORT, 'test'); END
      """)
    team.queue.targetChanged(dev, state: .working)
    try team.store.setPaused(false, missionID: mission)
    await team.queue.flushAll()
    #expect(try team.store.unreadInbox(for: owner).isEmpty)
    #expect(try team.store.inboxEntry(id: item.id, for: owner)?.0.historical == true)
    try team.store.database.run("DROP TRIGGER refuse")
    await team.queue.flushAll()
    #expect(!team.typed.contains { $0.line.contains(item.id) })
    #expect(try team.store.unreadInbox(for: owner).isEmpty)
  }

  @Test func permissionPromptsDoNotStartTurnsOrTripTheBreaker() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    _ = try await team.assignTask("dev", "One", from: lead)
    let dev = try team.pane(of: "dev-1", in: mission).uuidString
    for _ in 1...20 {
      team.queue.targetChanged(dev, state: .blocked, reason: .programStatus(.blocked(.permission)))
      await team.queue.flushAll()
      team.queue.targetChanged(dev, state: .idle)
    }
    #expect(!team.typed.contains { $0.pane == lead })
    #expect(!team.store.pauses.holds(mission))
  }
}
