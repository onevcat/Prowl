import Clocks
import Foundation
import ProwlCLIShared
import SQLite3
import Testing

@testable import Prowl

@MainActor
struct MissionWakeTests {
  /// Only a submitted line counts. Two pointers on one line are one opportunity to make progress.
  @Test func aLoopPausesOnlyItsMissionUntilThePersonActs() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    let owner = try #require(team.agentID(lead))
    func send() throws {
      let item = InboxItem(id: UUID().uuidString, kind: .message, sender: "Peer", wake: true)
      _ = try team.queue.enqueueInbox(item, body: "Again", target: lead.uuidString, recipient: owner)
    }
    for _ in 1...19 {
      try send()
      try send()
      await team.queue.flushAll()
    }
    #expect(team.typed.count == 19)
    #expect(!team.store.pauses.holds(mission))
    try send()
    await team.queue.flushAll()
    #expect(team.store.pauses.holds(mission))
    #expect(!team.store.pauses.all)
    try send()
    await team.queue.flushAll()
    #expect(team.typed.count == 20)
    try team.store.setPaused(true)
    try team.store.setPaused(false)
    #expect(team.store.pauses.holds(mission))
    try team.restart()
    #expect(team.store.pauses.holds(mission))
    _ = try await team.run(.resume(id: mission), from: team.person).get(MissionResumePayload.self)
    #expect(team.store.pauses.holds(mission))
    let current = try #require(try team.store.mission(id: mission))
    let pause = try #require(try team.store.pauseStatus(of: current))
    #expect(pause.reason.contains(current.name) && pause.reason.contains("20") && pause.reason.contains("in 1 minute"))
    #expect(pause.reason.contains("Active Agents"))
    #expect(pause.reason.contains("One inbox item is waiting"))
    try team.store.setPaused(false, missionID: mission)
    await team.queue.flushAll()
    #expect(!team.store.pauses.holds(mission))
  }

  /// The pause of all Missions holds the reminder. The automatic one is its reason.
  @Test(arguments: [false, true])
  func anAutomaticPauseIsOneItemForThePerson(isHeld: Bool) async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let lead = try #require(team.agentID(try team.pane(of: "lead", in: mission)))
    let message = InboxItem(id: "message", kind: .message, sender: "Codex", senderAgentID: "outside", wake: true)
    try team.store.insertInbox(message, for: lead, name: "", actor: "app")
    let list = NeedsYouList(store: team.store)
    var new: [String] = []
    list.changed = { new += $1.map(\.id) }
    list.refresh()
    let first = Date.now.addingTimeInterval(-130)
    try team.store.recordWake(in: mission, obligations: ["gone"], agent: lead, at: first)
    for _ in 1...18 { try team.store.recordWake(in: mission, obligations: ["gone"], agent: lead, at: .now) }
    list.refresh()
    #expect(list.items.isEmpty)
    if isHeld { try team.store.setPaused(true) }
    try team.store.recordWake(in: mission, obligations: ["message"], agent: lead, at: .now)
    list.refresh()
    let item = try #require(list.items.first)
    #expect(item.kind == .paused && item.agentID == lead && item.missionID == mission)
    let record = try #require(try team.store.mission(id: mission))
    // The sidebar and the CLI show the same numbers.
    #expect(try team.store.pauseStatus(of: record)?.reason.contains("20 times in 3 minutes") == true)
    #expect(item.text.contains("20 times in 3 minutes") && item.text.contains("“Codex” woke “lead”"))
    #expect(new == (isHeld ? [] : [item.id]))
    try team.store.setPaused(false)
    for _ in 1...2 { list.refresh() }
    #expect(new == [item.id])

    let answer = try #require(NeedsYouDecision(.continueMission, to: item, text: ""))
    #expect(!item.takesText && item.answers == [.continueMission])
    #expect(await list.answer(answer) == nil)
    #expect(!team.store.pauses.holds(mission))
    list.refresh()
    #expect(list.items.isEmpty)
    // The pause of the person is no item, and a late click does not end it.
    try team.store.setPaused(true, missionID: mission)
    list.refresh()
    #expect(list.items.isEmpty && new.count == 1)
    #expect(await list.answer(answer) == .changed)
    #expect(team.store.pauses.holds(mission))
  }

  @Test(arguments: [false, true])
  func aReopenShowsTheAutomaticPauseAgainWithNoReminder(isRestarted: Bool) async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    for _ in 1...20 { try team.store.recordWake(in: mission, obligations: ["item"], at: .now) }
    let item = try #require(try team.store.needsYou().first)
    var list = NeedsYouList(store: team.store)
    list.refresh()
    _ = try await team.run(.close(id: mission), from: team.person).get(MissionClosePayload.self)
    if isRestarted {
      // The old store is the owner of the folder until nothing holds it.
      list = NeedsYouList(store: nil)
      try team.restart()
      list = NeedsYouList(store: team.store)
    }
    var new = 0
    list.changed = { new += $1.count }
    list.refresh()
    #expect(list.items.isEmpty)
    _ = try await team.run(.reopen(id: mission), from: team.person).get(MissionReopenPayload.self)
    list.refresh()
    #expect(list.items == [item] && new == 0)
  }

  @Test func aPauseHasNoPaneToOpenAfterItsLeadIsGone() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    for _ in 1...20 { try team.store.recordWake(in: mission, obligations: ["item"], at: .now) }
    func pause() throws -> NeedsYouItem? { try team.store.needsYou().first { $0.kind == .paused } }
    let lead = try team.pane(of: "lead", in: mission)
    #expect(try pause()?.agentID == team.agentID(lead))
    team.close(lead)
    let item = try pause()
    #expect(item != nil && item?.agentID == nil)
  }

  /// An old record has no agent, and the sender can be gone.
  @Test func theReasonOfAPauseNamesOnlyWhatProwlKnows() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person, brief: "Work").mission.id
    let lead = try #require(team.agentID(try team.pane(of: "lead", in: mission)))
    let brief = try #require(try team.tasks(mission).first?.id)
    try team.store.insertInbox(
      InboxItem(id: "notice", kind: .reminder, sender: "Prowl", wake: true), for: lead, name: "", actor: "app")
    func reason(_ agent: String?, _ obligation: String) throws -> String {
      for _ in 1...20 {
        try team.store.recordWake(in: mission, obligations: [obligation], agent: agent, at: .now)
      }
      let items = try team.store.needsYou()
      try team.store.setPaused(false, missionID: mission)
      return items.first { $0.kind == .paused }?.text ?? ""
    }
    let old = try reason(nil, brief)
    #expect(old.contains("20 times in 1 minute without") && !old.contains("The last time"))
    #expect(try reason(lead, "gone").contains("it woke “lead”"))
    #expect(try reason(lead, "notice").contains("Prowl woke “lead”"))
    #expect(try reason(lead, brief).contains("you woke “lead”"))
  }

  @Test(arguments: [3_599.0, 3_600.0, 3_601.0])
  func onlyWakesWithinAnHourCount(seconds: Double) async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let first = Date(timeIntervalSinceReferenceDate: 1234)
    try team.store.recordWake(in: mission, obligations: ["first"], at: first)
    try team.restart()
    let last = first.addingTimeInterval(seconds)
    for index in 1...19 {
      try team.store.recordWake(in: mission, obligations: ["item-\(index)"], at: last)
    }
    #expect(team.store.pauses.holds(mission) == (seconds <= 3_600))
    try team.store.recordWake(in: mission, obligations: ["last"], at: last)
    #expect(try team.log(mission).filter { $0 == "mission.paused" }.count == 1)
    try team.store.setPaused(true)
    try team.store.setPaused(false, missionID: mission)
    #expect(team.store.pauses.holds(mission))
    try team.store.setPaused(false)
    try team.store.recordWake(in: mission, obligations: ["again"], at: last)
    #expect(!team.store.pauses.holds(mission))
  }

  @Test func failedWritesCannotPublishOrForgetThePause() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    func wake() throws { try team.store.recordWake(in: mission, obligations: ["item"], at: .now) }
    for _ in 1...19 { try wake() }
    func refuse(_ kind: String) throws {
      try team.store.database.run(
        """
        CREATE TRIGGER refuse BEFORE INSERT ON events WHEN NEW.kind='\(kind)'
        BEGIN SELECT RAISE(ABORT, 'test'); END
        """)
    }
    try refuse("mission.paused")
    #expect(throws: SQLiteFailure.self) { try wake() }
    #expect(!team.store.pauses.holds(mission))
    try team.store.database.run("DROP TRIGGER refuse")
    try wake()
    try refuse("mission.continued")
    #expect(throws: SQLiteFailure.self) { try team.store.setPaused(false, missionID: mission) }
    #expect(team.store.pauses.holds(mission))
    try team.restart()
    #expect(team.store.pauses.automatic.contains(mission))
  }

  @Test(arguments: [false, true])
  func aTaskSubmissionOrAnAnswerStartsANewWindow(answer: Bool) async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person, brief: "Work").mission.id
    let lead = try team.pane(of: "lead", in: mission)
    if answer {
      _ = try team.store.reportQuestion(id: "q", kind: .approval, from: (lead, "lead"), taskID: nil, text: "OK?")
    }
    for _ in 1...18 { try team.store.recordWake(in: mission, obligations: ["old"], at: .now) }
    if answer {
      _ = try team.store.replyToQuestion(id: "q", by: CoordinationStore.personID, sender: "Person", text: "Yes")
    } else {
      _ = try await team.report("Done", from: lead)
    }
    for _ in 1...2 { try team.store.recordWake(in: mission, obligations: ["new"], at: .now) }
    #expect(!team.store.pauses.holds(mission))
  }

  @Test func theTaskLineCountsOnceButReadingItDoesNotResetTheWindow() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person, brief: "Work").mission.id
    let lead = try team.pane(of: "lead", in: mission)
    let brief = try #require(try team.tasks(mission).first?.id)
    for _ in 1...18 { try team.store.recordWake(in: mission, obligations: ["old"], at: .now) }
    _ = try await team.read(brief, from: lead)
    #expect(!team.store.pauses.holds(mission))
    try team.store.recordWake(in: mission, obligations: ["last"], at: .now)
    #expect(team.store.pauses.automatic.contains(mission))
  }

  @Test func aLateWriteCannotMoveAWakePastATaskSubmission() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person, brief: "Work").mission.id
    let pane = try team.pane(of: "lead", in: mission)
    let before = Date.now
    _ = try await team.report("Done", from: pane)
    try team.store.recordWake(in: mission, obligations: ["late"], at: before)
    for _ in 1...19 { try team.store.recordWake(in: mission, obligations: ["new"], at: .now) }
    #expect(!team.store.pauses.holds(mission))
    try team.store.recordWake(in: mission, obligations: ["last"], at: .now)
    #expect(team.store.pauses.automatic == [mission])
  }

  @Test func aFailedTwentiethWakeRetriesTheWriteNotTheLine() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let pane = try team.pane(of: "lead", in: mission)
    let owner = try #require(team.agentID(pane))
    func send() async throws {
      let item = InboxItem(id: UUID().uuidString, kind: .message, sender: "Peer", wake: true)
      _ = try team.queue.enqueueInbox(item, body: "Again", target: pane.uuidString, recipient: owner)
      await team.queue.flushAll()
    }
    for _ in 1...19 { try await send() }
    try team.store.database.run(
      """
      CREATE TRIGGER refuse BEFORE INSERT ON events WHEN NEW.kind = 'mission.paused'
      BEGIN SELECT RAISE(ABORT, 'test'); END
      """)
    let before = Date.now
    try await send()
    let after = Date.now
    #expect(team.typed.count == 20)
    #expect(!team.store.pauses.holds(mission))
    // The pane need not be there when the database accepts the write.
    team.close(pane)
    try team.store.database.run("DELETE FROM mission_panes WHERE surface_id = ? AND state = 'ended'", [pane.uuidString])
    #expect(try team.store.missionPane(at: pane) == .none)
    try team.store.database.run("DROP TRIGGER refuse")
    await team.queue.flushAll()
    await team.queue.flushAll()
    #expect(team.typed.count == 20)
    #expect(team.store.pauses.automatic == [mission])
    let rows = try team.store.database.run(
      "SELECT time FROM events WHERE kind = 'mission.paused' AND record_id = ?", [mission])
    try #require(rows.count == 1)
    let time = try #require(Double(rows[0][0]))
    #expect((before.timeIntervalSinceReferenceDate...after.timeIntervalSinceReferenceDate).contains(time))
  }

  @Test(arguments: [false, true])
  func aTripNotifiesTheParentOnceUnlessThePersonAlreadyResumed(held: Bool) async throws {
    let team = try MissionTeamFixture()
    let parent = try await team.start(from: team.person).mission
    let lead = try team.pane(of: "lead", in: parent.id)
    let owner = try #require(team.agentID(lead))
    let child = try await team.start(from: lead, place: .new(.init(repository: "repo"))).mission
    if held { try team.store.setPaused(true, missionID: parent.id) }
    for _ in 1...21 { try team.store.recordWake(in: child.id, obligations: ["msg"], at: .now) }
    await team.queue.flushAll()
    let notices = try team.store.unreadInbox(for: owner).filter { $0.kind.rawValue == "mission_paused" }
    try #require(notices.count == 1)
    let item = notices[0]
    #expect(item.wake && item.missionID == child.id && item.state == (held ? .queued : .delivered))
    let command = try #require(MissionPauseCommand.commands(in: team.store).first { $0.missionID == child.id })
    #expect(command.title.contains("Automatic Pause") && command.title.contains(child.name))
    team.queue.targetChanged(lead.uuidString, state: .working)
    team.queue.targetChanged(lead.uuidString, state: .done)
    await team.queue.flushAll()
    if !held {
      let body = try #require(try team.store.readInbox(id: item.id, for: owner)?.body)
      #expect(body.contains(child.name) && body.contains("Only the person"))
    }
    try team.store.setPaused(false, missionID: child.id)
    if held { try team.store.setPaused(false, missionID: parent.id) }
    await team.queue.flushAll()
    #expect(try team.store.unreadInbox(for: owner).allSatisfy { $0.id != item.id })
    #expect(team.typed.count { $0.line.contains(item.id) } == (held ? 0 : 1))
  }

  @Test(arguments: [false, true])
  func aChildPauseDoesNotCountAsWorkForItsParent(mixed: Bool) async throws {
    let team = try MissionTeamFixture()
    let parent = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: parent)
    let owner = try #require(team.agentID(lead))
    let child = try await team.start(from: lead, place: .new(.init(repository: "repo"))).mission.id
    try team.store.setPaused(true, missionID: parent)
    for _ in 1...20 { try team.store.recordWake(in: child, obligations: ["item"], at: .now) }
    let notice = try #require(try team.store.unreadInbox(for: owner).first { $0.kind == .missionPaused })
    let other = InboxItem(id: "other", kind: .message, sender: "Peer", wake: true)
    if mixed {
      _ = try team.queue.enqueueInbox(other, body: "Hello", target: lead.uuidString, recipient: owner)
    }
    try team.store.setPaused(false, missionID: parent)
    for _ in 1...19 { try team.store.recordWake(in: parent, obligations: ["before"], at: .now) }
    await team.queue.flushAll()
    let lines = team.typed.filter { $0.line.contains(notice.id) }
    try #require(lines.count == 1)
    #expect(lines[0].line.contains(other.id) == mixed)
    #expect(team.store.pauses.automatic.contains(parent) == mixed)
    if !mixed {
      try team.store.recordWake(in: parent, obligations: ["next"], at: .now)
      #expect(team.store.pauses.automatic.contains(parent))
    }
  }

  @Test(arguments: [false, true])
  func aClosedMissionGetsNoWakeFromAnOutsideSessionOrALateWrite(late: Bool) async throws {
    let team = try MissionTeamFixture()
    let root = try team.openAgent("root")
    let started = try await team.start(from: root)
    let mission = started.mission.id
    let lead = try team.pane(of: "lead", in: mission)
    let owner = try #require(team.agentID(lead))
    _ = try await team.report("Done", from: lead)
    try await team.decide(.accept, #require(started.brief), assignment: 1, submission: 1, from: root)
    for _ in 1...19 { try team.store.recordWake(in: mission, obligations: ["earlier"], at: .now) }
    func send(to pane: UUID) async throws {
      let item = InboxItem(id: "twentieth", kind: .message, sender: "Peer", wake: true)
      _ = try team.queue.enqueueInbox(item, body: "Hello", target: pane.uuidString, recipient: owner)
      await team.queue.flushAll()
      #expect(team.typed.count { $0.pane == pane && $0.line.contains(item.id) } == 1)
      _ = try team.store.readInbox(id: item.id, for: owner)
    }
    if late {
      try team.store.database.run(
        """
        CREATE TRIGGER refuse BEFORE INSERT ON events WHEN NEW.kind = 'mission.paused'
        BEGIN SELECT RAISE(ABORT, 'test'); END
        """)
      try await send(to: lead)
      #expect(!team.store.pauses.holds(mission))
    }
    _ = try await team.run(.close(id: mission), from: root).get(MissionClosePayload.self)
    if late {
      try team.store.database.run("DROP TRIGGER refuse")
      await team.queue.flushAll()
    } else {
      let outside = try team.resumeOutside(owner)
      try await send(to: outside)
      team.close(outside)
    }
    #expect(!team.store.pauses.holds(mission))
    #expect(try team.store.unreadInbox(for: "root").allSatisfy { $0.kind != .missionPaused })
    #expect(try !team.log(mission).contains("mission.paused"))
    let reopened = try await team.run(.reopen(id: mission), from: root).get(MissionReopenPayload.self)
    #expect(reopened.pause == nil)
  }

  @Test(arguments: [false, true])
  func aReopenAndEndingAnAutomaticPauseBothExcludeOldWrites(tripped: Bool) async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    let owner = try #require(team.agentID(lead))
    func wake() throws { try team.store.recordWake(in: mission, obligations: ["item"], at: .now) }
    for _ in 1...19 { try wake() }
    if tripped { try wake() }
    _ = try await team.run(.close(id: mission), from: team.person).get(MissionClosePayload.self)
    let outside = try team.resumeOutside(owner)

    // The write queue stops on a lock just as the outside session receives a line.
    let writes = CoordinationPendingWrites()
    let queue = HeldMessageQueue(store: team.store, pendingWrites: writes, clock: TestClock())
    queue.attempt = { _ in
      var first = true
      writes.save(id: "lock", onFailure: "Test lock") {
        guard first else { return }
        first = false
        throw SQLiteFailure(code: SQLITE_BUSY)
      }
      return .delivered
    }
    let item = InboxItem(id: "outside", kind: .message, sender: "Peer", wake: true)
    _ = try queue.enqueueInbox(item, body: "Hello", target: outside.uuidString, recipient: owner)
    await queue.flushAll()
    try #require(writes.hasWrite(withPrefix: "wake:"))
    _ = try team.store.readInbox(id: item.id, for: owner)
    team.close(outside)
    let reopened = try await team.run(.reopen(id: mission), from: team.person).get(MissionReopenPayload.self)
    #expect((reopened.pause?.individual == .automatic) == tripped)
    if tripped { try team.store.setPaused(false, missionID: mission) }
    await queue.flushAll()
    #expect(writes.isEmpty)
    for _ in 1...19 { try wake() }
    #expect(!team.store.pauses.holds(mission))
    try wake()
    #expect(team.store.pauses.automatic == [mission])
  }
}
