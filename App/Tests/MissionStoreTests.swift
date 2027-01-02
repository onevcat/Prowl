import Foundation
import ProwlCLIShared
import SQLite3
import Testing

@testable import Prowl

@MainActor
struct MissionStoreTests {
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aBlockedMergeBelongsToOneCloseOnly(otherTeam: Bool) throws {
    defer { cleanUp() }
    let worktree = try makeWorktree("one")
    let saved = try CoordinationStore.currentWorktree(worktree)
    let reminder = ResultReminder(version: "first-result", shown: 600)
    let blocked = "SELECT id FROM missions WHERE json_extract(body, '$.blockedMerge') IS NOT NULL"
    let merge = BlockedMerge(tree: saved, number: 1, url: "https://github.com/org/app/pull/1", head: "abc")
    do {
      let store = try CoordinationStore(baseDirectory: root)
      let lead = try #require(try store.registerMission(registration("first", worktree)).lead)
      try store.bind(lead, to: UUID(), agentID: "lead")
      try store.rememberBlockedMerge(merge)
      try store.saveResultReminder(reminder, in: "first")
      #expect(try store.database.run(blocked) == [["first"]])
      try store.rememberBlockedMerge(merge)
      if otherTeam {
        // Registration and reopen both enforce exclusive use. Simulate a conflicting record.
        try launch(registration("second", makeWorktree("two")), in: store) { ("another", UUID()) }
        try store.database.run("UPDATE missions SET worktree_id = ? WHERE id = 'second'", [saved.id])
      }
    }
    let store = try CoordinationStore(baseDirectory: root)
    #expect(try store.missions(using: saved.id).count == (otherTeam ? 2 : 1))
    #expect(try store.resultReminder(in: "first") == reminder)
    let closed = try store.closeMissions(["first"], actor: "person")
    #expect(try store.resultReminder(in: "first") == reminder)
    #expect(closed.blockedMerges.map(\.evidence) == (otherTeam ? [] : [merge]))
    #expect(try store.database.run(blocked).isEmpty)
    if !otherTeam {
      let release = try #require(closed.blockedMerges.first)
      #expect(try store.isLatestClose(release))
      try launch(registration("elsewhere", makeWorktree("three")), in: store) { ("elsewhere-lead", UUID()) }
      _ = try store.closeMissions(["elsewhere"], actor: "person")
      #expect(try store.isLatestClose(release))
      let mission = try #require(try store.mission(id: "first"))
      _ = try store.reopenMission(mission, in: worktree, actor: "person")
      let second = try store.closeMissions(["first"], actor: "person")
      #expect(second.blockedMerges.isEmpty)
      #expect(try !store.isLatestClose(release))
    }
  }

  // MARK: - Start

  @Test func aStartRegistersTheUseThenRunsWhenTheLeadHasItsPane() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let worktree = try makeWorktree("one")
    let request = registration("m1", worktree)
    let reservation = try store.registerMission(request)
    let lead = try #require(reservation.lead)
    #expect(reservation.mission.state == .starting)
    #expect(try store.missions(using: worktree.id) == [reservation.mission])
    #expect(reservation.mission.worktree.created != nil)

    let pane = UUID()
    try store.bind(lead, to: pane, agentID: "a-lead")
    #expect(try store.mission(id: "m1")?.state == .running)
    #expect(try store.missionParent(of: "m1") == .person)
    let member = try #require(try store.missionMember(agentID: "a-lead"))
    #expect(try store.missionPane(at: pane) == .member(member))
    #expect(member.isLead && member.name == "lead" && member.state == .live && member.pane == pane)
    #expect(member.launchID == lead.id)
    #expect(try events(store) == ["mission.registered", "member.started", "mission.started"])
  }

  @Test func thePolicyGetsThePlaceOfAPane() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    try startAgent("a-root", in: store)
    let coordinator = UUID()
    store.locateInbox(agentID: "a-root", at: coordinator)
    let panes = (lead: UUID(), dev: UUID(), reviewer: UUID(), childLead: UUID())
    try launch(registration("m1", makeWorktree("one"), parent: .agent(agentID: "a-root")), in: store) {
      ("a-lead", panes.lead)
    }
    let places = try store.reserve([.member(seat: "dev"), .pane(detail: "run")], in: "m1")
    try store.bind(places[0], to: panes.dev, agentID: "a-dev")
    try store.bind(places[1], to: panes.reviewer, agentID: nil)
    try launch(registration("m2", makeWorktree("two"), parent: .agent(agentID: "a-lead")), in: store) {
      ("a-child", panes.childLead)
    }

    let lead = MissionParty(
      agentID: "a-lead", membership: .init(missionID: "m1", isLead: true, parentAgentID: "a-root"))
    #expect(try store.missionPlace(at: panes.lead) == .init(party: lead))
    #expect(try store.missionParty(agentID: "a-lead") == lead)
    #expect(try store.missionPlace(at: panes.dev)?.party.membership?.isLead == false)
    #expect(try store.missionPlace(at: panes.childLead)?.party.membership?.parentAgentID == "a-lead")
    let reviewer = try #require(try store.missionPlace(at: panes.reviewer))
    #expect(!reviewer.isItself && reviewer.party.membership?.missionID == "m1")
    #expect(try store.missionPlace(at: coordinator) == nil)
    #expect(try store.missionParty(agentID: "a-root") == nil)
    // The agent of the member ended, and a shell is left.
    store.endMissionLaunch(at: panes.dev, reason: .agentExit, pendingWrites: writes)
    #expect(try store.missionPlace(at: panes.dev)?.party.agentID == "a-dev")
    #expect(try store.missionPlace(at: panes.dev)?.isItself == true)
    // The member runs again in a new pane: the old pane keeps the limits and loses the authority.
    let member = try #require(try store.missionMember(agentID: "a-dev"))
    let relaunch = try store.reserve([.relaunch(memberID: member.id)], in: "m1")
    #expect(try store.missionPlace(at: panes.dev)?.isItself == false)
    let newPane = UUID()
    try store.bind(relaunch[0], to: newPane, agentID: "a-dev")
    #expect(try store.missionPlace(at: newPane)?.isItself == true)
    #expect(try store.missionPlace(at: panes.dev)?.isItself == false)
  }

  @Test func aFailedStartLeavesNothing() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let worktree = try makeWorktree("one")
    try startAgent("a-root", in: store)
    let request = registration("m1", worktree, parent: .agent(agentID: "a-root"))
    #expect(throws: LaunchFailure.self) {
      try launch(request, in: store) { throw LaunchFailure() }
    }
    for table in ["missions", "mission_members", "mission_panes"] {
      #expect(try store.database.run("SELECT * FROM \(table)").isEmpty, "\(table)")
    }
    #expect(try store.missions(using: worktree.id).isEmpty)
    // The same request can start again.
    try launch(request, in: store) { ("a-lead", UUID()) }
    #expect(try store.mission(id: "m1")?.state == .running)
  }

  @Test func aRegistrationThatCannotBeReadLeavesNothing() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let request = try registration("m1", makeWorktree("one"))
    try store.database.run(
      "CREATE TEMP TRIGGER unreadable AFTER INSERT ON events BEGIN UPDATE missions SET body = 'x'; END")
    #expect(throws: (any Error).self) { try store.registerMission(request) }
    // The caller got no launch to release, so nothing can stay.
    #expect(try store.database.run("SELECT * FROM missions").isEmpty)
    #expect(try livePlaces(store) == 0)
    try store.database.run("DROP TRIGGER unreadable")
    #expect(try store.registerMission(request).lead != nil)
  }

  @Test func aFailedStartKeepsACoordinatorWithAnotherMission() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    try startAgent("a-root", in: store)
    let pane = UUID()
    store.locateInbox(agentID: "a-root", at: pane)
    #expect(try store.missionPane(at: pane) == .none)
    let parent = MissionParent.agent(agentID: "a-root")
    try launch(registration("m1", makeWorktree("one"), parent: parent), in: store) { ("a1", UUID()) }
    #expect(throws: LaunchFailure.self) {
      try launch(registration("m2", makeWorktree("two"), parent: parent), in: store) { throw LaunchFailure() }
    }
    let coordinator = try #require(try store.mission(id: "m1")?.parentMissionID)
    #expect(try store.missionPane(at: pane) == .coordinator(missionID: coordinator))
    #expect(try store.childMissions(of: coordinator).map(\.id) == ["m1"])
    #expect(try store.mission(id: coordinator) == nil)
    #expect(try store.openMissions().map(\.id) == ["m1"])
  }

  @Test func aRepeatedRequestGetsTheFirstMissionAndNoLaunch() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let worktree = try makeWorktree("one")
    let request = registration("m1", worktree)
    let first = try store.registerMission(request)
    #expect(try store.registerMission(request) == MissionReservation(mission: first.mission, lead: nil))
    try store.bind(#require(first.lead), to: UUID(), agentID: "a1")
    let replay = try store.registerMission(request)
    #expect(replay.lead == nil && replay.mission.state == .running)
    #expect(try events(store).filter { $0 == "mission.registered" }.count == 1)
    for other in [
      registration("m1", try makeWorktree("two")),
      registration("m1", worktree, seats: [MissionSeat(name: "lead", profileID: "other")]),
    ] {
      #expect(throws: MissionRefusal.duplicateID) { try store.registerMission(other) }
    }
  }

  @Test func aWorktreeHasOneMissionUntilItCloses() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let worktree = try makeWorktree("one")
    _ = try store.registerMission(registration("m1", worktree))
    // The ID of a missing folder has no last slash.
    #expect(try store.missions(using: PathPolicy.trimmingTrailingSlashes(worktree.id)).map(\.id) == ["m1"])
    for state in [MissionState.starting, .running, .interrupted, .completed] {
      try store.database.run("UPDATE missions SET state = ?", [state.rawValue])
      #expect(throws: MissionRefusal.worktreeInUse(try store.openMissions())) {
        try store.registerMission(registration("m2", worktree))
      }
    }
    try store.closeMissions(["m1"], actor: "app")
    #expect(try store.missions(using: worktree.id).isEmpty)
    _ = try store.registerMission(registration("m2", worktree))
  }

  @Test func theLastCheckSeesTheWorktreeAndCanRefuse() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let worktree = try makeWorktree("one")
    var seen: [MissionWorktree] = []
    store.worktreeRefusal = {
      seen.append($0)
      return .worktreeBusy("archive")
    }
    #expect(throws: MissionRefusal.worktreeBusy("archive")) {
      try store.registerMission(registration("m1", worktree))
    }
    #expect(seen.map(\.path) == [worktree.location.path])
    #expect(seen.first?.branch == "one")
    #expect(try store.openMissions().isEmpty)
    #expect(try events(store).isEmpty)

    try FileManager.default.removeItem(at: #require(worktree.location.localURL))
    #expect(throws: MissionRefusal.worktreeMissing) { try store.registerMission(registration("m1", worktree)) }
  }

  @Test func aNewWorktreeAtTheSamePathIsNotTheSame() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let worktree = try makeWorktree("one")
    let old = try store.registerMission(registration("m1", worktree)).mission.worktree
    #expect(try store.mission(id: "m1")?.worktree == old)
    try store.closeMissions(["m1"], actor: "app")
    try FileManager.default.removeItem(at: #require(worktree.location.localURL))
    _ = try makeWorktree("one", created: Date(timeIntervalSince1970: 1_000))
    let new = try store.registerMission(registration("m2", worktree)).mission.worktree
    #expect(old.isSame(as: new) == false)
    #expect(new.isSame(as: new) == true)
    let unknown = MissionWorktree(id: new.id, path: new.path, root: new.root, branch: new.branch, created: nil)
    #expect(new.isSame(as: unknown) == nil && unknown.isSame(as: new) == nil)
    let switched = MissionWorktree(id: new.id, path: new.path, root: new.root, branch: "x", created: new.created)
    #expect(new.isSame(as: switched) == true)
  }

  // MARK: - Limits

  @Test func aFourthLevelIsRefusedAndACoordinatorUsesOneLevel() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    try startAgent("a-root", in: store)
    for (index, parent) in [MissionParent.person, .agent(agentID: "p1"), .agent(agentID: "p2")].enumerated() {
      let level = index + 1
      try launch(registration("p\(level)", makeWorktree("p\(level)"), parent: parent), in: store) {
        ("p\(level)", UUID())
      }
    }
    #expect(throws: MissionRefusal.depthLimit) {
      try store.registerMission(registration("p4", makeWorktree("p4"), parent: .agent(agentID: "p3")))
    }
    for (index, parent) in ["a-root", "c1"].enumerated() {
      let level = index + 1
      try launch(registration("c\(level)", makeWorktree("c\(level)"), parent: .agent(agentID: parent)), in: store) {
        ("c\(level)", UUID())
      }
    }
    #expect(throws: MissionRefusal.depthLimit) {
      try store.registerMission(registration("c3", makeWorktree("c3"), parent: .agent(agentID: "c2")))
    }
    #expect(try store.childMissions(of: "p1").map(\.id) == ["p2"])
  }

  @Test func aSeventhMemberIsRefusedAndPlacesAreAllOrNone() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    try launch(registration("m1", makeWorktree("one")), in: store) { ("a0", UUID()) }
    let launches = try store.reserve([.member(seat: "dev"), .member(seat: "dev")], in: "m1")
    #expect(try store.missionMembers(of: "m1").map(\.name) == ["lead", "dev-1", "dev-2"])
    #expect(try store.missionMembers(of: "m1").map(\.state) == [.live, .starting, .starting])
    #expect(launches.count == 2)
    let four = Array(repeating: MissionPlace.member(seat: "dev"), count: 4)
    #expect(throws: MissionRefusal.memberLimit) { try store.reserve(four, in: "m1") }
    #expect(try store.missionMembers(of: "m1").count == 3)
    _ = try store.reserve(Array(four.dropLast()), in: "m1")
    #expect(throws: MissionRefusal.memberLimit) { try store.reserve([.member(seat: "dev")], in: "m1") }
    // Another pane is not a member.
    _ = try store.reserve([.pane(detail: "run/reviewer")], in: "m1")
    for seat in ["qa", "lead"] {
      #expect(throws: MissionRefusal.unknownSeat(seat)) { try store.reserve([.member(seat: seat)], in: "m1") }
    }
  }

  @Test func onlyALaunchWithNoPaneGivesItsPlaceBack() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    try launch(registration("m1", makeWorktree("one")), in: store) { ("a0", UUID()) }
    let place = MissionPlace.pane(detail: "")
    let launches = try store.reserve([place, place], in: "m1")
    try store.bind(launches[0], to: UUID(), agentID: nil)
    for launch in launches { store.release(launch, onlyUnstarted: true, pendingWrites: writes) }
    #expect(try livePlaces(store) == 2)
    store.release(launches[0], pendingWrites: writes)
    #expect(try livePlaces(store) == 1)
  }

  @Test func theTwentyFirstLivePlaceIsRefusedUntilOneEnds() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let pane = UUID()
    try launch(registration("m1", makeWorktree("one")), in: store) { ("a0", pane) }
    let place = MissionPlace.pane(detail: "")
    #expect(throws: MissionRefusal.liveLimit) {
      try store.reserve(Array(repeating: place, count: 20), in: "m1")
    }
    #expect(try livePlaces(store) == 1)
    let launches = try store.reserve(Array(repeating: place, count: 19), in: "m1")
    let next = try registration("m2", makeWorktree("two"))
    #expect(throws: MissionRefusal.liveLimit) { try store.registerMission(next) }
    #expect(throws: MissionRefusal.liveLimit) { try store.reserve([.member(seat: "dev")], in: "m1") }
    store.release(launches[0], pendingWrites: writes)
    store.release(launches[0], pendingWrites: writes)
    #expect(try livePlaces(store) == 19)
    _ = try store.registerMission(next)
    store.endMissionLaunch(at: pane, reason: .agentExit, pendingWrites: writes)
    _ = try store.reserve([place], in: "m1")
  }

  @Test func aWorkflowPaneOfAMemberTakesAPlaceInItsMission() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let lead = UUID()
    let reviewer = UUID()
    try launch(registration("m1", makeWorktree("one")), in: store) { ("a-lead", lead) }
    let pane = MissionWorkflowPane(runID: UUID(), role: "second reviewer")
    #expect(try store.reserve(pane, startedBy: nil) == nil)
    #expect(try store.reserve(pane, startedBy: .init(surfaceID: UUID(), agentID: "a-outsider")) == nil)

    let maker = PaneMaker(surfaceID: lead, agentID: "a-lead")
    let place = try #require(try store.reserve(pane, startedBy: maker))
    try store.bind(place, to: reviewer, agentID: nil)
    guard case .other("m1", let detail) = try store.missionPane(at: reviewer) else {
      Issue.record("The pane is not in the Mission.")
      return
    }
    var saved = pane
    saved.startedBy = "a-lead"
    #expect(MissionWorkflowPane(detail: detail) == saved)
    #expect(MissionWorkflowPane(detail: "gate \(UUID()) a-lead lead") == nil)
    func panes() throws -> [MissionStatusWorkflowPane] {
      try MissionCommandHandler.status(of: #require(try store.mission(id: "m1")), in: store).workflowPanes
    }
    #expect(
      try panes() == [
        .init(
          runID: pane.runID.uuidString, role: "second reviewer", member: "lead", state: .live,
          paneID: reviewer.uuidString)
      ])

    _ = try store.reserve(Array(repeating: .pane(detail: ""), count: 18), in: "m1")
    #expect(throws: MissionRefusal.liveLimit) { try store.reserve(pane, startedBy: maker) }
    // A start that fails, or a pane that closes, gives the place back.
    store.release(place, pendingWrites: writes)
    #expect(try panes().isEmpty)
    let next = try #require(try store.reserve(pane, startedBy: maker))
    #expect(try panes().map(\.state) == [.starting])
    #expect(try panes().map(\.paneID) == [nil])
    // The same after a bind that fails: the pane of the lead has a record already.
    #expect(throws: (any Error).self) { try store.bind(next, to: lead, agentID: nil) }
    store.release(next, pendingWrites: writes)
    #expect(try store.reserve(pane, startedBy: maker) != nil)
  }

  // MARK: - Panes and launches

  @Test(arguments: [AgentRecord.GoneReason.paneClosed, .agentExit])
  func aGoneMemberKeepsItsPaneIdentityAndGetsANewLaunch(_ reason: AgentRecord.GoneReason) throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    try launch(registration("m1", makeWorktree("one")), in: store) { ("a0", UUID()) }
    let first = try store.reserve([.member(seat: "dev")], in: "m1")[0]
    let memberID = try #require(first.memberID)
    #expect(throws: MissionRefusal.memberNotGone) { try store.reserve([.relaunch(memberID: memberID)], in: "m1") }
    let (oldPane, newPane) = (UUID(), UUID())
    try store.bind(first, to: oldPane, agentID: "a1")
    let book = AgentRecordBook(store: store, pendingWrites: writes)
    if reason == .paneClosed { book.surfaceClosed(oldPane) } else { book.agentEnded(oldPane) }
    // Undo Close can bring the pane back, and an ended agent leaves a shell: neither is the person.
    guard case .member(let gone) = try store.missionPane(at: oldPane) else {
      Issue.record("The pane lost its member")
      return
    }
    #expect(gone.state == .gone && gone.agentID == "a1")
    #expect(
      try store.database.run("SELECT actor FROM events WHERE kind = 'member.gone'") == [[reason.actor]])

    let second = try store.reserve([.relaunch(memberID: memberID)], in: "m1")[0]
    #expect(second.id != first.id)
    #expect(throws: MissionRefusal.launchEnded) { try store.bind(first, to: UUID(), agentID: "a1") }
    // The agent of a member never changes. A refused bind changes nothing.
    #expect(throws: (any Error).self) { try store.bind(second, to: newPane, agentID: "other") }
    #expect(throws: MissionRefusal.memberNotDurable) { try store.bind(second, to: newPane, agentID: nil) }
    #expect(try store.missionPane(at: newPane) == .none)
    try store.bind(second, to: newPane, agentID: "a1")
    let member = try #require(try store.missionMember(agentID: "a1"))
    #expect(member.launchID == second.id && member.state == .live && member.name == "dev-1")
    #expect(try store.missionPane(at: oldPane) == .member(member))
    #expect(try store.missionPanes(of: "m1").suffix(2) == [oldPane, newPane])
  }

  @Test func aReleasedLaunchRemovesOnlyANewMember() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    try launch(registration("m1", makeWorktree("one")), in: store) { ("a0", UUID()) }
    let first = try store.reserve([.member(seat: "dev")], in: "m1")[0]
    store.release(first, pendingWrites: writes)
    #expect(try store.missionMembers(of: "m1").map(\.name) == ["lead"])
    #expect(throws: MissionRefusal.launchEnded) { try store.bind(first, to: UUID(), agentID: "a1") }

    let second = try store.reserve([.member(seat: "dev")], in: "m1")[0]
    let pane = UUID()
    try store.bind(second, to: pane, agentID: "a1")
    store.endMissionLaunch(at: pane, reason: .paneClosed, pendingWrites: writes)
    let relaunch = try store.reserve([.relaunch(memberID: #require(second.memberID))], in: "m1")[0]
    store.release(relaunch, pendingWrites: writes)
    #expect(try store.missionMembers(of: "m1").map(\.state) == [.live, .gone])
    #expect(try store.mission(id: "m1")?.state == .running)
    // The log shows both failures. The first one has no member: its name is free again.
    let failures = try store.missionEvents(of: "m1", after: 0, limit: 100).filter { $0.kind == "member.start_failed" }
    #expect(failures.map(\.member) == [nil, "dev-1"])
  }

  @Test func anotherPaneBelongsToTheMission() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    try launch(registration("m1", makeWorktree("one")), in: store) { ("a0", UUID()) }
    let place = try store.reserve([.pane(detail: "run/reviewer")], in: "m1")[0]
    let pane = UUID()
    try store.bind(place, to: pane, agentID: nil)
    #expect(try store.missionPane(at: pane) == .other(missionID: "m1", detail: "run/reviewer"))
    #expect(try livePlaces(store) == 2)
    store.endMissionLaunch(at: pane, reason: .paneClosed, pendingWrites: writes)
    #expect(try livePlaces(store) == 1)
    #expect(try store.missionPane(at: UUID()) == .none)
  }

  @Test func aReleaseWaitsForALock() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let lead = try #require(try store.registerMission(registration("m1", makeWorktree("one"))).lead)
    var other: OpaquePointer?
    #expect(sqlite3_open(root.appending(path: "state/coordination.sqlite").path, &other) == SQLITE_OK)
    defer { sqlite3_close(other) }
    #expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
    store.release(lead, pendingWrites: writes)
    #expect(try store.openMissions().count == 1)
    #expect(sqlite3_exec(other, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
    writes.retry()
    #expect(try store.openMissions().isEmpty)
  }

  // MARK: - Close, parent and restart

  @Test func aCloseFreesThePlacesAndWaitsForChildren() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let pane = UUID()
    try launch(registration("m1", makeWorktree("one")), in: store) { ("a0", pane) }
    try launch(registration("m2", makeWorktree("two"), parent: .agent(agentID: "a0")), in: store) { ("a1", UUID()) }
    let waiting = try store.reserve([.member(seat: "dev")], in: "m1")[0]
    #expect(throws: MissionRefusal.openChildren(["m2"])) { try store.closeMissions(["m1"], actor: "app") }
    #expect(throws: MissionRefusal.notFound) { try store.closeMissions(["none"], actor: "app") }
    try store.closeMissions(["m2"], actor: "app")
    try store.closeMissions(["m1"], actor: "pane:x")
    try store.closeMissions(["m1"], actor: "pane:x")
    #expect(try livePlaces(store) == 0)
    #expect(throws: MissionRefusal.launchEnded) { try store.bind(waiting, to: UUID(), agentID: "a2") }
    store.release(waiting, pendingWrites: writes)
    #expect(try store.mission(id: "m1")?.state == .closed)
    #expect(
      try store.database.run("SELECT actor FROM events WHERE kind = 'mission.closed' AND record_id = 'm1'")
        == [["pane:x"]])
    // The pane can still be open.
    guard case .member(let member) = try store.missionPane(at: pane) else {
      Issue.record("The pane lost its member")
      return
    }
    #expect(member.state == .gone)
    #expect(throws: MissionRefusal.wrongState(.closed)) { try store.reserve([.pane(detail: "")], in: "m1") }
    #expect(throws: MissionRefusal.wrongState(.closed)) {
      try store.registerMission(registration("m3", makeWorktree("three"), parent: .agent(agentID: "a0")))
    }
  }

  @Test func aCloseDuringTheStartStopsTheLaunch() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let lead = try #require(try store.registerMission(registration("m1", makeWorktree("one"))).lead)
    try store.closeMissions(["m1"], actor: "app")
    #expect(throws: MissionRefusal.launchEnded) { try store.bind(lead, to: UUID(), agentID: "a0") }
    store.release(lead, pendingWrites: writes)
    #expect(try store.mission(id: "m1")?.state == .closed)
  }

  @Test func aParentNeedsALiveRecordAndASession() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    try startAgent("no-session", sessionID: nil, in: store)
    try startAgent("gone", in: store)
    try store.retireAgent(id: "gone", reason: .agentExit, at: Date())
    for id in ["no-session", "gone", "unknown"] {
      #expect(throws: MissionRefusal.parentNotDurable) {
        try store.registerMission(registration("m1", makeWorktree(id), parent: .agent(agentID: id)))
      }
    }
    #expect(try store.database.run("SELECT * FROM missions").isEmpty)
  }

  @Test func aRestartInterruptsOnceAndForgetsAnUnfinishedStart() throws {
    defer { cleanUp() }
    let pane = UUID()
    let worktree = try makeWorktree("one")
    do {
      let store = try CoordinationStore(baseDirectory: root)
      try startAgent("a-root", in: store)
      try launch(registration("m1", worktree, parent: .agent(agentID: "a-root")), in: store) { ("a0", pane) }
      let member = try store.reserve([.member(seat: "dev"), .member(seat: "dev")], in: "m1")[0]
      try store.bind(member, to: UUID(), agentID: "a1")
      _ = try store.registerMission(registration("m2", makeWorktree("two")))
      for (id, state) in [("m3", "completed"), ("m4", "closed")] {
        try launch(registration(id, makeWorktree(id)), in: store) { (id, UUID()) }
        try store.database.run("UPDATE missions SET state = ? WHERE id = ?", [state, id])
      }
    }
    var last = 0
    for restart in 1...2 {
      let store = try CoordinationStore(baseDirectory: root)
      #expect(try store.openMissions().map(\.id) == ["m1", "m3"])
      #expect(try store.openMissions().map(\.state) == [.interrupted, .completed])
      #expect(try store.mission(id: "m4")?.state == .closed)
      #expect(try store.missions(using: worktree.id).map(\.id) == ["m1"])
      #expect(try store.missionMembers(of: "m1").map(\.name) == ["lead", "dev-1"])
      #expect(try store.missionMembers(of: "m1").allSatisfy { $0.state == .gone && $0.pane == nil })
      #expect(try livePlaces(store) == 0)
      #expect(try store.missionPane(at: pane) == .none)
      // The tree is in the store and does not need a pane.
      #expect(try store.missionParent(of: "m1") == .agent(agentID: "a-root"))
      let coordinator = try #require(try store.mission(id: "m1")?.parentMissionID)
      #expect(try store.childMissions(of: coordinator).map(\.id) == ["m1"])
      #expect(
        try store.database.run(
          "SELECT kind, count(*) FROM events WHERE actor = 'app.restart' AND kind != 'agent.gone' GROUP BY kind")
          == [["member.gone", "4"], ["mission.interrupted", "1"], ["mission.start_failed", "1"]])
      if restart == 1 { last = try store.lastEvent() } else { #expect(try store.lastEvent() == last) }
      // An interrupted Mission can get its members back.
      if restart == 2 {
        let lead = try #require(try store.missionMember(agentID: "a0"))
        let launch = try store.reserve([.relaunch(memberID: lead.id)], in: "m1")[0]
        try store.bind(launch, to: UUID(), agentID: "a0")
        #expect(try store.mission(id: "m1")?.state == .running)
      }
    }
  }

  @Test func version10KeepsItsMissionsAndRejectsFutureFormats() throws {
    defer { cleanUp() }
    do {
      let store = try CoordinationStore(baseDirectory: root)
      let started = try store.registerMission(registration("m1", makeWorktree("one")))
      let lead = try #require(started.lead)
      try store.bind(lead, to: UUID(), agentID: "a-lead")
      try store.dropCoordinatorHistory()
      try store.database.run("PRAGMA user_version = 10")
    }
    do {
      let store = try CoordinationStore(baseDirectory: root)
      #expect(try store.database.run("PRAGMA user_version") == [["12"]])
      #expect(try store.mission(id: "m1")?.state == .interrupted)
      try store.database.run("PRAGMA user_version = 13")
    }
    #expect(throws: CoordinationStore.Failure.self) { try CoordinationStore(baseDirectory: root) }
  }

  @Test func version8GainsMissionsAndKeepsItsRows() throws {
    defer { cleanUp() }
    do {
      let store = try CoordinationStore(baseDirectory: root)
      try startAgent("a", in: store)
      try store.dropMissionTables()
      try store.database.run("PRAGMA user_version = 8")
    }
    let store = try CoordinationStore(baseDirectory: root)
    #expect(try store.database.run("PRAGMA user_version") == [["12"]])
    #expect(try store.agent(id: "a")?.state == .gone)
    _ = try store.registerMission(registration("m1", makeWorktree("one")))
  }

  @Test func bothPauseMenusUseTheSameOpenMissionsAndDisappearWithoutTheFeature() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    var state = RepositoriesFeature.State()
    func commands(_ source: CoordinationStore?) -> [MissionPauseCommand] {
      let menu = MissionPauseCommand.commands(in: source)
      state.activeAgents.missionPauseCommands = menu
      let palette = CommandPaletteFeature.commandPaletteItems(from: state).filter { $0.id.hasPrefix("mission.") }
      #expect(palette.map(\.id) == menu.map(\.id))
      #expect(palette.map(\.title) == menu.map(\.title))
      return menu
    }
    #expect(commands(nil).isEmpty)
    #expect(commands(store).map(\.id) == ["mission.pause.all"])
    try launch(registration("m1", makeWorktree("one")), in: store) { ("a0", UUID()) }
    try launch(registration("m2", makeWorktree("two")), in: store) { ("a1", UUID()) }
    try store.closeMissions(["m2"], actor: "person")
    try store.setPaused(true, missionID: "m1")
    try store.setPaused(true)
    #expect(commands(store).map(\.id) == ["mission.continue.all", "mission.continue.one.m1"])
    try store.setPaused(false)
    #expect(commands(store).map(\.id) == ["mission.pause.all", "mission.continue.one.m1"])
    #expect(commands(nil).isEmpty)
  }

  @Test func anUnreadableTeamCannotHideOrReverseTheGlobalPause() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    try launch(registration("m1", makeWorktree("one")), in: store) { ("a0", UUID()) }
    let body = try #require(try store.database.run("SELECT body FROM missions WHERE id = 'm1'").first?.first)
    try store.setPaused(true, missionID: "m1")
    try store.setPaused(true)
    try store.database.run("UPDATE missions SET body = '{}' WHERE id = 'm1'")
    #expect(throws: DecodingError.self) { try store.openMissions() }
    let commands = MissionPauseCommand.commands(in: store)
    #expect(commands.map(\.id) == ["mission.continue.all"])
    let resume = try #require(commands.first)
    try store.setPaused(resume.paused, missionID: resume.missionID)
    #expect(!store.pauses.all)
    #expect(store.pauses.holds("m1"))
    try store.database.run("UPDATE missions SET body = ? WHERE id = 'm1'", [body])
    #expect(MissionPauseCommand.commands(in: store).map(\.id) == ["mission.pause.all", "mission.continue.one.m1"])
  }

  @Test func onlyACommittedChangePublishesTheNewPause() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    var changes: [Bool] = []
    store.pausesChanged = { [unowned store] in changes.append(store.pauses.all) }
    try store.setPaused(true)
    try store.setPaused(true)
    try store.database.run("CREATE TRIGGER refuse BEFORE INSERT ON events BEGIN SELECT RAISE(ABORT, 'test'); END")
    #expect(throws: SQLiteFailure.self) { try store.setPaused(false) }
    #expect(store.pauses.all)
    #expect(changes == [true])
    try store.database.run("DROP TRIGGER refuse")
    try store.setPaused(false)
    #expect(changes == [true, false])
    #expect(try events(store) == ["missions.paused", "missions.continued"])
  }

  @Test func aGlobalPauseSurvivesRestartAndRefusesANewMissionBeforeItTakesAPlace() throws {
    defer { cleanUp() }
    do {
      let store = try CoordinationStore(baseDirectory: root)
      try store.setPaused(true)
    }
    let store = try CoordinationStore(baseDirectory: root)
    let request = registration("m1", try makeWorktree("one"))
    #expect(throws: MissionRefusal.allPaused) { try store.checkStart(parent: .person) }
    #expect(throws: MissionRefusal.allPaused) { try store.registerMission(request) }
    #expect(try store.openMissions().isEmpty)
    #expect(try livePlaces(store) == 0)
  }

  @Test func endingTheGlobalPauseDoesNotLetAPausedTeamLaunchOrBlockItsRecovery() throws {
    defer { cleanUp() }
    do {
      let store = try CoordinationStore(baseDirectory: root)
      try launch(registration("m1", makeWorktree("one")), in: store) { ("a0", UUID()) }
      try store.setPaused(true, missionID: "m1")
      try store.setPaused(true)
      try store.setPaused(false)
    }
    let store = try CoordinationStore(baseDirectory: root)
    try store.checkStart(parent: .person)
    let lead = try #require(try store.missionMember(agentID: "a0"))
    let place = try store.reserve([.relaunch(memberID: lead.id)], in: "m1")[0]
    try store.bind(place, to: UUID(), agentID: "a0")
    #expect(try store.mission(id: "m1")?.state == .running)
    #expect(throws: MissionRefusal.paused("m1")) { try store.reserve([.member(seat: "dev")], in: "m1") }
    #expect(throws: MissionRefusal.paused("m1")) { try store.reserve([.pane(detail: "run")], in: "m1") }
    #expect(throws: MissionRefusal.paused("m1")) { try store.checkStart(parent: .agent(agentID: "a0")) }
    #expect(try livePlaces(store) == 1)
    try store.closeMissions(["m1"], actor: "person")
    #expect(try store.openMissions().isEmpty)
  }

  // MARK: - Commands

  @Test func statusAndLogShowTheMissionAndItsMembers() async throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let worktree = try makeWorktree("one")
    let pane = UUID()
    try launch(registration("m1", worktree), in: store) { ("a0", pane) }
    try launch(registration("m2", makeWorktree("two")), in: store) { ("a1", UUID()) }
    _ = try store.reserve([.member(seat: "dev")], in: "m1")
    try store.closeMissions(["m2"], actor: "app")

    let all = try #require(await run(.status(id: nil), store).data).decode(as: MissionStatusPayload.self)
    let mission = try #require(all.missions.first)
    #expect(all.missions.count == 1)
    #expect(mission.id == "m1" && mission.state == .running && mission.parent == .init(agentID: nil))
    #expect(mission.worktree.path == worktree.location.path)
    #expect(
      mission.members == [
        .init(name: "lead", seat: "lead", lead: true, state: .live, agentID: "a0", paneID: pane.uuidString),
        .init(name: "dev-1", seat: "dev", lead: false, state: .starting, agentID: nil, paneID: nil),
      ])
    let closed = try #require(await run(.status(id: "m2"), store).data).decode(as: MissionStatusPayload.self)
    #expect(closed.missions.map(\.state) == [.closed])

    let page = try #require(await run(.log(.init(id: "m1", limit: 2)), store).data).decode(as: MissionLogPayload.self)
    #expect(page.events.map(\.kind) == ["mission.registered", "member.started"])
    #expect(page.events.map(\.member) == [nil, "lead"])
    let next = try #require(page.next)
    let rest = try #require(await run(.log(.init(id: "m1", after: next)), store).data)
      .decode(as: MissionLogPayload.self)
    #expect(rest.events.map(\.kind) == ["mission.started"])
    #expect(rest.next == nil)
  }

  @Test func aDebugOverrideExplainsWhyTheSettingDoesNotWork() async throws {
    let flags = FeatureFlags(environment: ["PROWL_MISSIONS": "0"], missionsEnabled: true)
    let handler = MissionCommandHandler(store: nil, flags: flags)
    let result = await handler.handle(envelope: CommandEnvelope(output: .json, command: .mission(.status(id: nil))))
    #if DEBUG
      #expect(result.error?.code == CLIErrorCode.missionsDisabled)
      #expect(result.error?.message.contains("Unset PROWL_MISSIONS") == true)
    #else
      #expect(result.error?.code == CLIErrorCode.missionFailed)
    #endif
  }

  @Test func commandsFailWithTheSwitchOffOrAnUnknownMission() async throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    for input in [MissionInput.status(id: "x"), .log(.init(id: "x"))] {
      let off = await run(input, store, isEnabled: false).error
      #expect(off?.code == CLIErrorCode.missionsDisabled)
      #expect(off?.message.contains("Settings > Advanced") == true)
      #expect(off?.message.contains("Close Missions") == true)
      #expect(off?.message.contains("PROWL_MISSIONS") == false)
      #expect(await run(input, store).error?.code == CLIErrorCode.missionNotFound)
      #expect(await run(input, nil).error?.code == CLIErrorCode.missionFailed)
    }
    #expect(await run(.log(.init(id: "x", limit: 0)), store).error?.code == CLIErrorCode.invalidArgument)
  }

  // MARK: - Helpers

  private struct LaunchFailure: Error {}

  private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  private let writes = CoordinationPendingWrites()

  private func cleanUp() {
    try? FileManager.default.removeItem(at: root)
  }

  /// Starts a Mission as the launcher does: register, open the pane, then bind, or release after a failure.
  private func launch(
    _ request: MissionRegistration, in store: CoordinationStore, open: () throws -> (String, UUID)
  ) throws {
    let lead = try #require(try store.registerMission(request).lead)
    do {
      let (agentID, pane) = try open()
      try store.bind(lead, to: pane, agentID: agentID)
    } catch {
      store.release(lead, pendingWrites: writes)
      throw error
    }
  }

  private func run(
    _ input: MissionInput, _ store: CoordinationStore?, isEnabled: Bool = true
  ) async -> CommandResponse {
    let flags = FeatureFlags(environment: [:], missionsEnabled: isEnabled)
    let router = CLICommandRouter(missionHandler: MissionCommandHandler(store: store, flags: flags))
    return await router.route(CommandEnvelope(output: .json, command: .mission(input)))
  }

  private func registration(
    _ id: String, _ worktree: Worktree, parent: MissionParent = .person,
    seats: [MissionSeat] = [.init(name: "lead", profileID: "p1"), .init(name: "dev", profileID: "p2")]
  ) -> MissionRegistration {
    MissionRegistration(id: id, name: "Work", worktree: worktree, parent: parent, seats: seats)
  }

  private func makeWorktree(_ name: String, created: Date? = nil) throws -> Worktree {
    var url = root.appending(path: "worktrees/\(name)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    if let created {
      var values = URLResourceValues()
      values.creationDate = created
      try url.setResourceValues(values)
    }
    return Worktree(
      name: name, detail: "", location: .local(url),
      repositoryLocation: .local(root.appending(path: "repo", directoryHint: .isDirectory)))
  }

  private func startAgent(_ id: String, sessionID: String? = "session", in store: CoordinationStore) throws {
    try store.startAgent(
      AgentRecord(
        id: id, created: Date(), changed: Date(), state: .live, profileID: "p", runtime: "claude",
        sessionID: sessionID, worktree: .init(id: "/w", path: "/w", root: "/w", branch: "main"),
        lastPane: UUID().uuidString))
  }

  private func livePlaces(_ store: CoordinationStore) throws -> Int {
    try store.database.run("SELECT 1 FROM mission_panes WHERE state != 'ended'").count
  }

  private func events(_ store: CoordinationStore) throws -> [String] {
    try store.database.run("SELECT kind FROM events ORDER BY sequence").map { $0[0] }
  }
}
