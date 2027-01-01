import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The order, the groups and the mark of the tab of the Missions page (docs-ai 103.045).
@MainActor
struct MissionPageTests {
  nonisolated private static let needsYou = MissionFacts(items: [.question("q", from: .lead)])
  nonisolated private static let result = MissionFacts(items: [.result])
  nonisolated private static let problem = MissionFacts(unseenRoles: [.init(name: "reviewer")])
  nonisolated private static let waiting = MissionFacts()
  nonisolated private static let running = MissionFacts(members: [.init(party: .lead, activity: .init(isWorking: true))]
  )
  nonisolated private static let new = MissionFacts(state: .completed)
  nonisolated private static let done = MissionFacts(state: .completed, isSeen: true)

  nonisolated private static func pause(_ individual: MissionStatusPause.Individual?, all: Bool = false)
    -> MissionStatusPause
  {
    .init(all: all, individual: individual, waitingReports: 0, reason: "Paused.")
  }

  /// `event` is the number of the last event, so a higher one is later.
  private func row(
    _ id: String, _ facts: MissionFacts, event: Int = 0, parent: String? = nil, isLeadWorking: Bool = false,
    isNewStart: Bool = false, isQuiet: Bool = false
  ) throws -> MissionRow {
    MissionRow(
      id: id, name: "Mission \(id)", worktreeID: "/w", summary: try #require(MissionSummary(facts)), leadPane: nil,
      agents: [], parentID: parent, lastEvent: .init(sequence: event, time: Date(timeIntervalSince1970: 0)),
      isLeadWorking: isLeadWorking, isNewStart: isNewStart, isQuiet: isQuiet)
  }

  private func coordinator(
    _ id: String, _ status: MissionCoordinatorStatus, event: Int = 0
  ) -> MissionCoordinator {
    .init(
      id: id, profileID: nil, runtime: nil, status: status,
      lastEvent: .init(sequence: event, time: Date(timeIntervalSince1970: 0)))
  }

  /// The rows from the top, with those of the groups.
  private func order(_ page: MissionPage) -> [String] {
    page.groups.flatMap { [$0.id] + $0.children.map(\.id) }
  }

  // MARK: - Order

  @Test func thePartsHaveTheirOrderAlsoWhenTheirEventsAreOlder() throws {
    let page = MissionPage(missions: [
      try row("done", Self.done, event: 9),
      try row("old", Self.result, event: 8, isQuiet: true),
      try row("paused", .init(pause: Self.pause(.person)), event: 7),
      try row("waiting", Self.waiting, event: 5),
      try row("running", Self.running, event: 6),
      try row("new", Self.new, event: 4),
      try row("problem", Self.problem, event: 3),
      try row("needsYou", Self.needsYou, event: 2),
      try row("start", Self.waiting, event: 1, isNewStart: true),
    ])
    #expect(order(page) == ["start", "needsYou", "problem", "new", "running", "waiting", "paused", "old", "done"])
  }

  /// The tab is as quiet as the bell, and the row still says what it waits for.
  @Test func anOldResultCallsNobody() throws {
    let old = try row("old", Self.result, isQuiet: true)
    let result = try row("result", Self.result)
    #expect(MissionPage(missions: [old]).tabMark == nil)
    #expect(MissionPage(missions: [old, result]).tabMark == .needsPerson(1))
    #expect(old.rank.label == "Needs you" && old.reason == result.reason)
    #expect(old.rank.symbol != MissionRank.needsYou.symbol && old.rank.style != MissionRank.needsYou.style)
    #expect(MissionWorktreeMark.marks(for: [old])["/w"]?.rank == .oldResult)
  }

  @Test(arguments: [needsYou, problem, new, running, done, .init(pause: pause(.person))])
  func theLatestEventIsFirstInAPart(_ facts: MissionFacts) throws {
    let page = MissionPage(missions: [
      try row("b", facts, event: 1), try row("c", facts, event: 3), try row("a", facts, event: 2),
    ])
    #expect(order(page) == ["c", "a", "b"])
  }

  /// Running and waiting change with each turn, so they are one part.
  @Test func aRunningMissionIsNotBeforeAWaitingOne() throws {
    let page = MissionPage(missions: [
      try row("running", Self.running, event: 1), try row("waiting", Self.waiting, event: 2),
    ])
    #expect(order(page) == ["waiting", "running"])
  }

  @Test func rowsWithNoEventKeepOneOrder() throws {
    let rows = [try row("b", Self.waiting), try row("a", Self.waiting)]
    #expect(order(.init(missions: rows)) == order(.init(missions: rows.reversed())))
  }

  @Test(arguments: [MissionFacts(), running])
  func onlyAPauseOfThePersonIsInProgress(_ facts: MissionFacts) throws {
    func rank(_ pause: MissionStatusPause, _ change: (inout MissionFacts) -> Void = { _ in }) throws -> MissionRank {
      var facts = facts
      facts.pause = pause
      change(&facts)
      return try row("m", facts).rank
    }
    #expect(try rank(Self.pause(.person)) == .paused)
    #expect(try rank(Self.pause(nil, all: true)) == .paused)
    #expect(try rank(Self.pause(.automatic)) == .problem)
    #expect(try rank(Self.pause(.automatic, all: true)) == .problem)
    // The pause is not the only cause.
    #expect(try rank(Self.pause(.person)) { $0.items = [.question("q", from: .lead)] } == .needsYou)
    #expect(try rank(Self.pause(.person)) { $0.unseenRoles = [.init(name: "reviewer")] } == .problem)
    #expect(try rank(Self.pause(.person)) { $0.state = .completed } == .new)
  }

  @Test(arguments: [new, done])
  func aCompletedMissionWhoseLeadWorksAgainIsInProgress(_ facts: MissionFacts) throws {
    #expect(try row("m", facts, isLeadWorking: true).rank == .inProgress)
    #expect(try row("m", facts).rank == (facts.isSeen ? .done : .new))
    // A prompt still needs the person.
    var blocked = facts
    blocked.members = [.init(party: .lead, activity: .init(isWorking: true, isBlocked: true))]
    #expect(try row("m", blocked, isLeadWorking: true).rank == .needsYou)
  }

  /// The reason stays, because the marks and the tooltips of the other places use it.
  @Test(arguments: [new, done]) func aPlannedCloseIsFirstInTheRowAndChangesNothingElse(_ facts: MissionFacts) throws {
    let plain = try row("m", facts)
    var planned = plain
    let date = Date(timeIntervalSinceReferenceDate: 0)
    planned.closeNotice = .init(closeAt: date, blockedReason: nil, timerID: UUID())
    let day = date.formatted(.dateTime.month(.abbreviated).day())
    #expect(planned.pageReason == "Closes on \(day). " + plain.reason)
    #expect(planned.reason == plain.reason && planned.rank == plain.rank && planned.place == plain.place)
    // The date is only the next check.
    planned.closeNotice = .init(closeAt: date, blockedReason: "It has local commits.", timerID: UUID())
    #expect(planned.pageReason == "Kept open. It has local commits. " + plain.reason)
    // A narrow row cuts the reason.
    let help = try #require(planned.closeNotice?.help)
    #expect(help.hasPrefix("It has local commits. Prowl tries to close this Mission again"))
  }

  /// A start that needs the person counts in the mark of the tab, as each other one.
  @Test func aNewStartIsFirstUntilItNeedsThePerson() throws {
    let page = MissionPage(
      missions: [try row("needsYou", Self.needsYou, event: 9), try row("start", Self.waiting, isNewStart: true)],
      coordinators: [coordinator("coordinator", .starting, event: 1)])
    #expect(order(page) == ["coordinator", "start", "needsYou"])
    #expect(try row("start", Self.needsYou, isNewStart: true).rank == .needsYou)
    #expect(try row("start", Self.problem, isNewStart: true).rank == .problem)
    #expect(coordinator("c", .prompt).rank == .needsYou && coordinator("c", .failed(.ended)).rank == .problem)
  }

  // MARK: - Groups

  @Test func aGroupHasThePlaceOfItsMostUrgentRowAndTheRootIsFirst() throws {
    let page = MissionPage(
      missions: [
        try row("single", Self.problem, event: 9),
        try row("seen", Self.done, event: 8, parent: "root"),
        try row("asks", Self.needsYou, event: 1, parent: "root"),
        try row("works", Self.running, event: 7, parent: "root"),
        try row("new", Self.new, event: 6),
      ], coordinators: [coordinator("root", .waiting, event: 2)])
    #expect(order(page) == ["root", "asks", "works", "seen", "single", "new"])
    #expect(page.groups.map(\.id) == ["root", "single", "new"])
  }

  /// The event of the urgent row counts, and not a later one of a quiet row.
  @Test func twoGroupsWithTheSamePartCompareTheirUrgentRows() throws {
    let page = MissionPage(
      missions: [
        try row("a", Self.needsYou, event: 1, parent: "first"), try row("b", Self.running, event: 9, parent: "first"),
        try row("c", Self.needsYou, event: 5, parent: "second"),
      ], coordinators: [coordinator("first", .waiting, event: 9), coordinator("second", .waiting, event: 5)])
    #expect(page.groups.map(\.id) == ["second", "first"])
  }

  @Test func theRootCanBeTheMostUrgentRow() throws {
    let page = MissionPage(
      missions: [try row("child", Self.running, event: 2, parent: "root"), try row("new", Self.new, event: 3)],
      coordinators: [coordinator("root", .prompt, event: 1)])
    #expect(page.groups.map(\.id) == ["root", "new"])
  }

  @Test func aMissionOfThePersonIsTheRootOfItsChildMissions() throws {
    let page = MissionPage(missions: [
      try row("grandchild", Self.needsYou, event: 3, parent: "child"),
      try row("child", Self.waiting, event: 2, parent: "root"),
      try row("root", Self.waiting, event: 1),
    ])
    #expect(page.groups.count == 1)
    #expect(order(page) == ["root", "grandchild", "child"])
    // All have one indentation, so a deeper one names its parent.
    #expect(page.groups[0].children.map(\.parentName) == ["Mission child", nil])
  }

  @Test func aMissionWhoseParentHasNoRowIsARoot() throws {
    let page = MissionPage(missions: [try row("m", Self.waiting, parent: "closed")])
    #expect(order(page) == ["m"] && page.groups[0].children.isEmpty)
  }

  @Test func aHeldOrderKeepsThePlacesInAGroupToo() throws {
    let parent = coordinator("root", .waiting)
    let old = MissionPage(
      missions: [
        try row("a", Self.running, event: 3, parent: "root"), try row("b", Self.running, event: 2, parent: "root"),
      ], coordinators: [parent])
    let new = MissionPage(
      missions: [
        try row("a", Self.running, event: 3, parent: "root"), try row("b", Self.needsYou, event: 4, parent: "root"),
        try row("c", Self.problem, event: 5, parent: "root"),
      ], coordinators: [parent])
    #expect(order(new) == ["root", "b", "c", "a"])
    #expect(order(new.keepingOrder(of: old)) == ["root", "a", "b", "c"])
    // A new child stays with its group, and the groups after it move down.
    let last = try row("z", Self.running)
    let before = MissionPage(
      missions: [try row("a", Self.running, event: 3, parent: "root"), last], coordinators: [parent])
    let after = MissionPage(
      missions: [
        try row("a", Self.running, event: 3, parent: "root"), try row("c", Self.problem, event: 5, parent: "root"),
        last,
      ], coordinators: [parent])
    #expect(order(before) == ["root", "a", "z"] && order(after.keepingOrder(of: before)) == ["root", "a", "c", "z"])
    #expect(new.keepingOrder(of: new) == new && new.keepingOrder(of: .init(missions: [])) == new)
  }

  @Test func aCompletedMissionSaysThatItsLeadWorksAgain() throws {
    #expect(try row("m", Self.done, isLeadWorking: true).reason == "The lead is working again.")
    #expect(try row("m", Self.done).reason == "The result is accepted.")
    #expect(try row("m", Self.running, isLeadWorking: true).reason == "The lead is working.")
  }

  // MARK: - The tab

  @Test func theTabCountsTheRowsThatNeedThePerson() throws {
    var two = Self.needsYou
    two.items.append(.result)
    let missions = [
      try row("two", two, parent: "root"), try row("problem", Self.problem),
      try row("automatic", .init(pause: Self.pause(.automatic))), try row("paused", .init(pause: Self.pause(.person))),
      try row("new", Self.new),
    ]
    #expect(MissionPage(missions: missions, coordinators: [coordinator("root", .waiting)]).tabMark == .needsPerson(3))
    #expect(MissionPage(missions: missions, coordinators: [coordinator("root", .prompt)]).tabMark == .needsPerson(4))
  }

  @Test func theTabHasADotOnlyForAnEndThatThePersonDidNotSee() throws {
    let quiet = [try row("done", Self.done), try row("running", Self.running)]
    #expect(MissionPage(missions: quiet).tabMark == nil)
    #expect(MissionPage(missions: quiet + [try row("new", Self.new)]).tabMark == .new)
    #expect(MissionPage(missions: []).tabMark == nil)
  }

  // MARK: - Coordinator

  private func status(
    _ activity: MemberActivity, _ work: MissionCoordinatorStatus.Work, isGone: Bool = false,
    stoppedByQuit: Bool = false, state: MissionState = .running
  ) -> MissionCoordinatorStatus {
    .init(state: state, activity: activity, isGone: isGone, stoppedByQuit: stoppedByQuit, work: work)
  }

  @Test func theStatusOfACoordinator() {
    #expect(status(.init(isWorking: true, isBlocked: true), .completed) == .prompt)
    #expect(status(.init(isWorking: true), .open) == .working)
    #expect(status(.init(hasBackgroundWork: true), .completed) == .working)
    #expect(status(.init(failed: true), .open) == .runtimeError)
    #expect(status(.init(), .open) == .waiting)
    #expect(status(.init(heldMessages: 1), .completed) == .waiting)
    #expect(status(.init(), .completed) == .completed)
    // A resumed agent rests until it gets a line.
    #expect(status(.init(launch: .opening), .completed) == .working)
    #expect(status(.init(launch: .ready), .completed) == .completed)
    #expect(status(.init(launch: .ready), .open) == .waiting)
    #expect(status(.init(), .open, isGone: true) == .gone)
    // Nothing waits for it.
    #expect(status(.init(), .completed, isGone: true) == .completed)
  }

  @Test func theStatusOfACoordinatorBeforeItsFirstMission() {
    #expect(status(.init(), .none, isGone: true, state: .starting) == .starting)
    #expect(status(.init(launch: .unseen), .none, state: .starting) == .unseen)
    #expect(status(.init(isBlocked: true), .none, state: .starting) == .prompt)
    #expect(status(.init(), .none, isGone: true, state: .interrupted) == .failed(.ended))
    #expect(status(.init(launch: .ready), .none) == .reading)
    #expect(status(.init(isWorking: true), .none) == .reading)
    #expect(status(.init(), .none) == .endedWithoutMission)
    #expect(status(.init(), .none, isGone: true) == .goneWithoutMission)
  }

  @Test func aCoordinatorThatStoppedWithProwlSaysSo() {
    let (unfinished, unstarted) = (
      status(.init(), .open, isGone: true, stoppedByQuit: true),
      status(.init(), .none, isGone: true, stoppedByQuit: true)
    )
    #expect(unfinished.state == .problem && unstarted.state == .problem)
    #expect(unfinished.text == "Prowl quit before its Missions were completed.")
    #expect(unstarted.text == "Prowl quit before it started a Mission.")
    #expect(status(.init(), .completed, isGone: true, stoppedByQuit: true) == .completed)
  }

  @Test func theEndOfACoordinatorIsNewOnlyWhileThePersonCanLookAtIt() {
    var row = coordinator("c", .completed)
    #expect(row.rank == .done)
    row.isSeen = false
    #expect(row.rank == .done)
    row.pane = AgentPane(worktreeID: "/w", tabID: TerminalTabID(rawValue: UUID()), surfaceID: UUID())
    #expect(row.rank == .new && MissionPage(missions: [], coordinators: [row]).tabMark == .new)
    row.isSeen = true
    #expect(row.rank == .done)
  }

  @Test func theNameOfACoordinatorIsTheFirstLineWithText() {
    func title(_ text: String) -> String? { NewMissionRequest(text: text, profileID: "p").title }
    #expect(title(" \n\t\n  Fix the bug \r\nin two places") == "Fix the bug")
    #expect(title("One") == "One" && title(" \n") == nil)
  }
}
