import AppKit
import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import SwiftUI
import Testing

@testable import Prowl

/// The Missions page of the sidebar (docs-ai 103.045).
@Suite(.dependencies)
@MainActor
struct SidebarMissionsFeatureTests {
  private static let worktree = "/tmp/repo/wt1"

  private static func row(
    _ id: String = "m", in worktree: String = worktree, _ facts: MissionFacts = .init(), pane: UUID? = nil
  ) throws -> MissionRow {
    let lead = pane.map { AgentPane(worktreeID: worktree, tabID: TerminalTabID(rawValue: UUID()), surfaceID: $0) }
    return MissionRow(
      id: id, name: id, worktreeID: worktree, summary: try #require(MissionSummary(facts)), leadPane: lead,
      agents: [.init(id: id + "-lead", name: "lead", state: .idle, pane: lead)])
  }

  nonisolated private static func member(_ name: String, _ activity: MemberActivity) -> MissionFacts.Member {
    .init(party: .member(name), activity: activity)
  }

  nonisolated private static let rolePane = UUID()

  nonisolated private static func role(_ name: String) -> MissionFacts.Role { .init(name: name, surfaceID: rolePane) }

  /// A lead, a member and a role, each in its own pane.
  private static func teamRow(_ facts: MissionFacts, role: String = "reviewer") throws -> MissionRow {
    func agent(_ name: String, isBlocked: Bool, in surfaceID: UUID = UUID()) -> MissionRowAgent {
      let pane = AgentPane(worktreeID: worktree, tabID: TerminalTabID(rawValue: UUID()), surfaceID: surfaceID)
      return .init(id: pane.surfaceID.uuidString, name: name, state: isBlocked ? .blocked : .idle, pane: pane)
    }
    let lead = agent("lead", isBlocked: false)
    return MissionRow(
      id: "m", name: "m", worktreeID: worktree, summary: try #require(MissionSummary(facts)), leadPane: lead.pane,
      agents: [
        lead, agent("dev-1", isBlocked: facts.members.contains(where: \.activity.isBlocked)),
        agent(role, isBlocked: !facts.blockedRoles.isEmpty, in: rolePane),
      ])
  }

  private static let needsYou = MissionFacts(items: [.question("q", from: .lead)])
  private static let problem = MissionFacts(unseenRoles: [.init(name: "reviewer")])
  private static let completed = MissionFacts(state: .completed)

  private static func coordinator(_ id: String, pane: AgentPane? = nil) -> MissionCoordinator {
    .init(id: id, profileID: nil, runtime: "claude", status: .waiting, pane: pane)
  }

  private static func child(_ id: String, of parent: String, _ facts: MissionFacts = .init()) throws -> MissionRow {
    var row = try row(id, facts)
    row.parentID = parent
    return row
  }

  /// Records the Missions that the person saw.
  private func makeStore(
    _ rows: [MissionRow], coordinators: [MissionCoordinator] = [], seen: LockIsolated<[String]> = .init([]),
    clock: some Clock<Duration> = ImmediateClock()
  ) -> TestStoreOf<SidebarMissionsFeature> {
    TestStore(initialState: .init(rows: rows, coordinators: coordinators)) {
      SidebarMissionsFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0[TerminalClient.self].markMissionSeen = { id in seen.withValue { $0.append(id) } }
    }
  }

  // MARK: - The rows

  @Test func theChevronOpensAndClosesTheRow() async throws {
    let seen = LockIsolated<[String]>([])
    let store = makeStore([try Self.row("a"), try Self.row("b", Self.needsYou, pane: UUID())], seen: seen)
    await store.send(.chevronTapped("b")) { $0.expandedIDs = ["b"] }
    await store.send(.chevronTapped("a")) { $0.expandedIDs = ["a", "b"] }
    await store.send(.chevronTapped("b")) { $0.expandedIDs = ["a"] }
    await store.send(.chevronTapped("gone"))
    #expect(seen.value.isEmpty)
  }

  @Test func aTapShowsThePaneOfTheLead() async throws {
    let row = try Self.row("a", pane: UUID())
    let store = makeStore([row])
    await store.send(.rowTapped("a"))
    await store.receive(\.delegate.openPane, try #require(row.leadPane))
    await store.send(.rowTapped("gone"))
  }

  /// The reason can tell the person to look at a pane that is not the one of the lead.
  @Test(arguments: [
    (MissionFacts(members: [Self.member("dev-1", .init(isBlocked: true))]), "dev-1"),
    (.init(blockedRoles: [Self.role("reviewer")]), "reviewer"),
    (.init(members: [Self.member("dev-1", .init(failed: true))]), "dev-1"),
    (.init(members: [Self.member("dev-1", .init(launch: .unseen))]), "dev-1"),
    (.init(failedRoles: [Self.role("reviewer")]), "reviewer"),
    (.init(unseenRoles: [Self.role("reviewer")]), "reviewer"),
    (.init(items: [.question("q", from: .member("dev-1"))]), "lead"),
  ]) func aTapShowsThePaneThatTheReasonNames(facts: MissionFacts, name: String) async throws {
    let row = try Self.teamRow(facts)
    let store = makeStore([row])
    await store.send(.rowTapped("m"))
    await store.receive(\.delegate.openPane, try #require(row.agents.first { $0.name == name }?.pane))
  }

  /// A role can have the name of a member.
  @Test func aTapKeepsARoleAndAMemberWithTheSameNameApart() async throws {
    for (facts, index) in [
      (MissionFacts(members: [Self.member("dev-1", .init(failed: true))]), 1),
      (.init(failedRoles: [Self.role("dev-1")]), 2),
    ] {
      let row = try Self.teamRow(facts, role: "dev-1")
      let store = makeStore([row])
      await store.send(.rowTapped("m"))
      await store.receive(\.delegate.openPane, try #require(row.agents[index].pane))
    }
  }

  /// The buttons for the lead stay behind the chevron while a member waits for the person.
  @Test func aTapShowsThePromptAlsoWhenTheLeadIsGone() async throws {
    var row = try Self.teamRow(.init(members: [Self.member("dev-1", .init(isBlocked: true))]))
    row.recoveries = [.newSession, .resumeLead]
    let store = makeStore([row])
    await store.send(.rowTapped("m"))
    await store.receive(\.delegate.openPane, try #require(row.agents[1].pane))
  }

  /// The open row has the buttons that bring the lead back. A second click must not hide them.
  @Test func aTapOpensTheRowWhenTheLeadIsGone() async throws {
    var gone = try Self.row("ended", pane: UUID())
    gone.recoveries = [.newSession, .resumeLead]
    let store = makeStore([gone, try Self.row("closed")])
    await store.send(.rowTapped("ended")) { $0.expandedIDs = ["ended"] }
    await store.send(.rowTapped("ended"))
    await store.send(.rowTapped("closed")) { $0.expandedIDs = ["ended", "closed"] }
  }

  @Test func aCoordinatorShowsItsPaneAndItsChevronHidesItsMissions() async throws {
    let pane = AgentPane(worktreeID: "/c", tabID: TerminalTabID(rawValue: UUID()), surfaceID: UUID())
    let coordinators = [Self.coordinator("open", pane: pane), Self.coordinator("gone")]
    let store = makeStore(
      [try Self.child("a", of: "open"), try Self.child("b", of: "gone")], coordinators: coordinators)
    await store.send(.rowTapped("open"))
    await store.receive(\.delegate.openPane, pane)
    await store.send(.chevronTapped("gone")) { $0.closedCoordinatorIDs = ["gone"] }
    await store.send(.chevronTapped("open")) { $0.closedCoordinatorIDs = ["gone", "open"] }
    await store.send(.chevronTapped("open")) { $0.closedCoordinatorIDs = ["gone"] }
    await store.send(.rowTapped("gone")) { $0.closedCoordinatorIDs = [] }
  }

  @Test(arguments: [false, true]) func theFirstLookAtACompletedMissionMakesItSeen(byChevron: Bool) async throws {
    let seen = LockIsolated<[String]>([])
    var facts = Self.completed
    facts.isSeen = true
    let rows = [try Self.row("new", Self.completed, pane: UUID()), try Self.row("old", facts, pane: UUID())]
    let store = makeStore(rows, seen: seen)
    store.exhaustivity = .off
    for id in ["old", "new"] { await store.send(byChevron ? .chevronTapped(id) : .rowTapped(id)) }
    await store.finish()
    #expect(seen.value == ["new"])
    if byChevron { await store.send(.chevronTapped("new")) }
    await store.finish()
    #expect(seen.value == ["new"])
  }

  @Test func aRowThatEndedIsNotOpenAnyMore() async throws {
    let rows = [try Self.row("a"), try Self.row("b")]
    let store = makeStore(rows, coordinators: [Self.coordinator("c")])
    store.exhaustivity = .off
    for id in ["a", "b", "c"] { await store.send(.chevronTapped(id)) }
    await store.send(.rowsChanged([rows[1]]))
    #expect(store.state.expandedIDs == ["b"] && store.state.closedCoordinatorIDs.isEmpty)
    #expect(store.state.page.rowIDs == ["b"])
  }

  // MARK: - The pages

  @Test func thePageStaysForTheNextStart() async throws {
    let store = makeStore([])
    #expect(store.state.selectedPage == .repositories)
    await store.send(.pageSelected(.missions)) { $0.$selectedPage.withLock { $0 = .missions } }
    #expect(SidebarMissionsFeature.State(rows: []).selectedPage == .missions)
  }

  @Test func theMissionsPageIsThereOnlyWithTheSwitchAndTheSetting() async throws {
    let row = try Self.row("a", Self.needsYou)
    for state in [SidebarMissionsFeature.State(), .init(rows: [row], showsMissions: false)] {
      #expect(!state.isVisible && state.mark(in: Self.worktree) == nil)
      let store = TestStore(initialState: state) { SidebarMissionsFeature() }
      await store.send(.pageSelected(.missions))
      await store.send(.markTapped(Self.worktree))
    }
    #expect(SidebarMissionsFeature.State(rows: []).isVisible)
  }

  @Test func theFirstListTurnsThePageOn() async throws {
    let store = TestStore(initialState: SidebarMissionsFeature.State()) { SidebarMissionsFeature() }
    store.exhaustivity = .off
    await store.send(.rowsChanged([]))
    #expect(store.state.isVisible)
  }

  @Test func theCommandThatShowsTheWorktreeGoesToTheRepositories() async throws {
    let worktree = Worktree(
      id: Self.worktree, name: "wt1", detail: "", workingDirectory: URL(filePath: Self.worktree),
      repositoryRootURL: URL(filePath: "/tmp/repo"))
    var state = RepositoriesFeature.State(repositories: [
      Repository(id: "/tmp/repo", rootURL: URL(filePath: "/tmp/repo"), name: "repo", worktrees: [worktree])
    ])
    state.missions = .init(rows: [])
    state.missions.select(.missions)
    let store = TestStore(initialState: state) { RepositoriesFeature() }
    store.exhaustivity = .off
    // Nothing is selected, so there is nothing to show.
    await store.send(.revealSelectedWorktreeInSidebar)
    #expect(store.state.missions.selectedPage == .missions)
    await store.send(.selectWorktree(worktree.id))
    #expect(store.state.missions.selectedPage == .missions)
    await store.send(.revealSelectedWorktreeInSidebar)
    #expect(store.state.missions.selectedPage == .repositories)
    await store.finish()
  }

  // MARK: - The marks

  @Test func aWorktreeHasTheMarkOfItsMostUrgentMission() throws {
    let state = SidebarMissionsFeature.State(rows: [
      try Self.row("a", Self.problem), try Self.row("b", Self.needsYou), try Self.row("c", in: "/tmp/repo/wt2"),
      try Self.row("d", in: "/tmp/repo/wt3", Self.completed),
    ])
    let mark = try #require(state.mark(in: Self.worktree))
    #expect(
      mark.missionID == "b" && mark.rank == .needsYou
        && mark.reason == "The lead asks you a question. Read it in Needs You.")
    #expect(state.mark(in: Self.worktree + "/") == mark)
    #expect(state.mark(in: "/tmp/repo/wt2")?.rank == .inProgress && state.mark(in: "/tmp/repo/wt3")?.rank == .new)
    #expect(state.mark(in: "/tmp/repo/wt4") == nil)
  }

  @Test func aMarkGoesToTheRowOfItsMission() async throws {
    let clock = TestClock()
    let store = makeStore(
      [try Self.child("a", of: "c", Self.needsYou), try Self.row("b")], coordinators: [Self.coordinator("c")],
      clock: clock)
    await store.send(.chevronTapped("c")) { $0.closedCoordinatorIDs = ["c"] }
    await store.send(.markTapped(Self.worktree)) {
      $0.$selectedPage.withLock { $0 = .missions }
      $0.closedCoordinatorIDs = []
      $0.reveal = .init(count: 1, missionID: "a")
      $0.highlightedID = "a"
    }
    await clock.advance(by: .seconds(1))
    // It scrolls again, and the time of the highlight starts again.
    await store.send(.markTapped(Self.worktree)) { $0.reveal = .init(count: 2, missionID: "a") }
    await clock.advance(by: .seconds(1))
    #expect(store.state.highlightedID == "a")
    await clock.advance(by: .milliseconds(500))
    await store.receive(\.highlightEnded) { $0.highlightedID = nil }
    await store.send(.markTapped("/tmp/repo/wt4"))
  }

  // MARK: - The order under the pointer

  @Test func noRowMovesWhileThePointerMoves() async throws {
    let store = makeStore([try Self.row("a", Self.needsYou), try Self.row("b"), try Self.row("c")])
    store.exhaustivity = .off
    #expect(store.state.page.rowIDs == ["a", "b", "c"])
    await store.send(.orderHeld(true))
    // "c" is urgent now, "a" is not, "new" started, and "b" ended.
    let rows = [try Self.row("a"), try Self.row("c", Self.needsYou), try Self.row("new", Self.problem)]
    await store.send(.rowsChanged(rows))
    #expect(store.state.page.rowIDs == ["a", "c", "new"])
    // The content and the marks do not wait.
    #expect(store.state.page.groups[0].root == .mission(rows[0]) && store.state.page.tabMark == .needsPerson(2))
    await store.send(.orderHeld(false))
    #expect(store.state.page.rowIDs == ["c", "new", "a"])
  }

  @Test func theOrderWaitsUntilThePointerRests() async {
    let clock = TestClock()
    let pointer = PointerRest(clock: clock)
    var changes: [Bool] = []
    pointer.onChange = { changes.append($0) }
    pointer.left()
    #expect(changes.isEmpty)
    pointer.moved()
    await clock.advance(by: .milliseconds(1_500))
    pointer.moved()
    await clock.advance(by: .milliseconds(1_500))
    #expect(changes == [true])
    await clock.advance(by: .milliseconds(500))
    #expect(changes == [true, false])
    pointer.moved()
    pointer.left()
    await clock.advance(by: .seconds(3))
    #expect(changes == [true, false, true, false])
  }

  // MARK: - The panes

  /// Active Agents and the island show the same reason as the row.
  @Test(.dependencies) func theReasonsOfTheAgentsThatWaitReachActiveAgents() async throws {
    let (lead, coordinator) = (UUID(), UUID())
    let pane = AgentPane(worktreeID: Self.worktree, tabID: TerminalTabID(rawValue: UUID()), surfaceID: lead)
    let summary = try Self.row("a").summary
    let row = MissionRow(
      id: "a", name: "a", worktreeID: Self.worktree, summary: summary, leadPane: pane,
      agents: [.init(id: "1", name: "lead", state: .waiting, pane: pane, wait: "It waits for dev-1.")],
      coordinator: .init(surfaceID: coordinator, reason: "It waits for the Mission."))
    let store = TestStore(initialState: RepositoriesFeature.State()) { RepositoriesFeature() }
    store.exhaustivity = .off
    await store.send(.missions(.rowsChanged([row])))
    #expect(store.state.activeAgents.waits == [lead: "It waits for dev-1.", coordinator: "It waits for the Mission."])
    await store.send(.missions(.rowsChanged([])))
    #expect(store.state.activeAgents.waits.isEmpty)
  }

  @Test func aTapOnAnAgentShowsItsPane() async throws {
    let store = makeStore([])
    let pane = AgentPane(
      worktreeID: Self.worktree, tabID: TerminalTabID(rawValue: UUID()), surfaceID: UUID())
    await store.send(.agentTapped(pane))
    await store.receive(\.delegate.openPane, pane)
  }

  enum Place: CaseIterable {
    case worktree, folder, workspace
  }

  /// The click on the row of an agent, its Needs You item and its banner go to the same place.
  @Test(.dependencies, arguments: Place.allCases, [false, true])
  func aPaneOpensWhereItIs(_ place: Place, isShowingCanvas: Bool) async throws {
    let root = URL(filePath: "/tmp/repo")
    let worktree = Worktree(
      id: Self.worktree, name: "wt1", detail: "", workingDirectory: URL(filePath: Self.worktree),
      repositoryRootURL: root)
    let repository = Repository(
      id: "/tmp/repo", rootURL: root, name: "repo", kind: place == .worktree ? .git : .plain,
      worktrees: place == .worktree ? [worktree] : [],
      workspace: place == .workspace ? ProjectWorkspace(title: "Workspace", repositories: []) : nil)
    let id = place == .worktree ? worktree.id : repository.id
    let pane = AgentPane(worktreeID: id, tabID: TerminalTabID(rawValue: UUID()), surfaceID: UUID())
    let target: SidebarSelection = place == .worktree ? .worktree(id) : .repository(id)
    let actions: [AppFeature.Action] = [
      .repositories(.missions(.agentTapped(pane))), .needsYou(.delegate(.openPane(pane))),
      .systemNotificationTapped(worktreeID: id, surfaceID: pane.surfaceID),
    ]
    // The banner leaves the canvas, as before.
    for action in isShowingCanvas ? Array(actions.dropLast()) : actions {
      var repositories = RepositoriesFeature.State(repositories: [repository])
      repositories.snapshotPersistencePhase = .active
      if isShowingCanvas { repositories.selection = .canvas }
      let focused = LockIsolated<[AgentPane]>([])
      let store = TestStore(initialState: AppFeature.State(repositories: repositories)) {
        AppFeature()
      } withDependencies: {
        $0.terminalClient.focusSurface = { worktreeID, surfaceID in
          focused.withValue { $0.append(.init(worktreeID: worktreeID, tabID: pane.tabID, surfaceID: surfaceID)) }
          return true
        }
      }
      store.exhaustivity = .off
      await store.send(action)
      await store.finish()
      await store.skipReceivedActions()
      #expect(focused.value == [pane])
      #expect(store.state.repositories.selection == (isShowingCanvas ? .canvas : target))
      #expect(
        store.state.repositories.pendingCanvasFocusRequest?.target == (isShowingCanvas ? .tab(pane.tabID) : nil))
    }
  }

  /// The bell is in the toolbar of a terminal and of the canvas. In another place the pane of the item brings it.
  @Test(arguments: [SidebarSelection.canvas, .worktree("/tmp/repo/wt"), nil])
  func anAnswerOpensThePaneOnlyWithoutABell(_ selection: SidebarSelection?) async {
    let root = URL(filePath: "/tmp/repo")
    let worktree = Worktree(
      id: "/tmp/repo/wt", name: "wt", detail: "", workingDirectory: root.appending(path: "wt"), repositoryRootURL: root)
    let repository = Repository(id: "/tmp/repo", rootURL: root, name: "repo", kind: .git, worktrees: [worktree])
    let item = NeedsYouItem(
      id: "q", kind: .question(.judgment), time: .now, missionID: "m", agentID: "lead", task: nil, text: "Text",
      missionName: "Work")
    let pane = AgentPane(worktreeID: worktree.id, tabID: TerminalTabID(rawValue: UUID()), surfaceID: UUID())
    var repositories = RepositoriesFeature.State(repositories: [repository])
    repositories.snapshotPersistencePhase = .active
    repositories.selection = selection
    var state = AppFeature.State(repositories: repositories)
    state.needsYou.items = [item]
    let focused = LockIsolated<[AgentPane]>([])
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.agentPane = { $0 == "lead" ? pane : nil }
      $0.terminalClient.focusSurface = { worktreeID, surfaceID in
        focused.withValue { $0.append(.init(worktreeID: worktreeID, tabID: pane.tabID, surfaceID: surfaceID)) }
        return true
      }
    }
    store.exhaustivity = .off
    await store.send(.needsYou(.showTapped(version: item.version)))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(focused.value == (selection == nil ? [pane] : []))
    #expect(store.state.repositories.selection == selection ?? .worktree(worktree.id))
    // The popover comes after the pane, so it still has its item.
    #expect(store.state.needsYou.shown == item.version)
  }

  nonisolated private struct BellCase: CustomTestStringConvertible, Sendable {
    let testDescription: String
    var selected: Set<Worktree.ID> = []
    var deleting: Set<Worktree.ID> = []
    var hasPane = true
    var missionWorktree = "/tmp/repo/asks"
    /// Nil when nothing can show the question.
    var shows: Worktree.ID? = "/tmp/repo/asks/"
  }

  nonisolated private static let bellCases: [BellCase] = [
    .init(testDescription: "two selected worktrees", selected: ["/tmp/repo/one/", "/tmp/repo/two/"]),
    .init(
      testDescription: "the selected worktree goes away", selected: ["/tmp/repo/one/"], deleting: ["/tmp/repo/one/"]),
    .init(testDescription: "a closed pane", hasPane: false),
    .init(
      testDescription: "two selected worktrees and a closed pane", selected: ["/tmp/repo/one/", "/tmp/repo/two/"],
      hasPane: false),
    .init(testDescription: "no pane and no worktree", hasPane: false, missionWorktree: "/tmp/gone", shows: nil),
    .init(testDescription: "the worktree of the pane goes away", deleting: ["/tmp/repo/asks/"], shows: nil),
  ]

  /// A request that no popover can take must not open one at a later selection.
  @Test(arguments: bellCases)
  private func anAnswerBringsTheBellOrEnds(_ test: BellCase) async throws {
    let root = URL(filePath: "/tmp/repo")
    let worktrees = ["one", "two", "asks"].map {
      Worktree(
        id: "/tmp/repo/\($0)/", name: $0, detail: "", workingDirectory: root.appending(path: $0),
        repositoryRootURL: root)
    }
    var repositories = RepositoriesFeature.State(repositories: [
      Repository(id: "/tmp/repo", rootURL: root, name: "repo", kind: .git, worktrees: .init(uniqueElements: worktrees))
    ])
    repositories.snapshotPersistencePhase = .active
    repositories.selection = test.selected.isEmpty ? nil : .worktree("/tmp/repo/one/")
    repositories.sidebarSelectedWorktreeIDs = test.selected
    repositories.deletingWorktreeIDs = test.deleting
    repositories.missions = .init(rows: [try Self.row(in: test.missionWorktree)])
    let item = NeedsYouItem(
      id: "q", kind: .question(.judgment), time: .now, missionID: "m", agentID: "lead", task: nil, text: "Text")
    var state = AppFeature.State(repositories: repositories)
    state.needsYou.items = [item]
    let pane = AgentPane(worktreeID: "/tmp/repo/asks/", tabID: TerminalTabID(rawValue: UUID()), surfaceID: UUID())
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.terminalClient.agentPane = { _ in test.hasPane ? pane : nil }
      $0.terminalClient.focusSurface = { _, _ in true }
    }
    store.exhaustivity = .off
    #expect(!store.state.repositories.showsNotificationsBell)

    await store.send(.needsYou(.showTapped(version: item.version)))
    if test.shows == nil {
      await store.receive(\.repositories.showToast)
    }
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(store.state.repositories.showsNotificationsBell == (test.shows != nil))
    #expect(store.state.needsYou.shown == (test.shows == nil ? nil : item.version))
    if let shows = test.shows {
      #expect(store.state.repositories.selection == .worktree(shows))
    }
  }

  /// Needs You does not move a result to Older Results while the person uses it, so its row must not move either.
  @Test func aRowBecomesOldTogetherWithItsItemInNeedsYou() async throws {
    var rows = [try Self.row("a", .init(items: [.result])), try Self.row("b", .init(items: [.result]))]
    var items = ["a", "b"].map {
      NeedsYouItem(
        id: $0, kind: .result(.succeeded), time: .now, missionID: $0, agentID: "lead",
        task: .init(id: $0, assignment: 1, submission: 1), text: "Text")
    }
    let version = items[1].version
    var state = AppFeature.State(repositories: .init())
    state.repositories.missions = .init(rows: rows)
    let store = TestStore(initialState: state) { AppFeature() }
    store.exhaustivity = .off
    var missions: SidebarMissionsFeature.State { store.state.repositories.missions }
    func ranks() -> [String: MissionRank] {
      missions.page.groups.reduce(into: [:]) { ranks, group in
        if case .mission(let row) = group.root { ranks[row.id] = row.rank }
      }
    }
    await store.send(.needsYou(.itemsChanged(items)))
    await store.send(.needsYou(.writingStarted(version: version)))
    for index in rows.indices { (rows[index].isQuiet, items[index].isQuiet) = (true, true) }
    // The two lists come one after the other.
    await store.send(.repositories(.missions(.rowsChanged(rows))))
    await store.send(.needsYou(.itemsChanged(items)))
    #expect(ranks() == ["a": .oldResult, "b": .needsYou])
    #expect(missions.page.rowIDs == ["b", "a"] && missions.page.tabMark == .needsPerson(1))
    #expect(missions.marks.values.map(\.rank) == [.needsYou])

    await store.send(.needsYou(.writingEnded(version: version)))
    await store.send(.needsYou(.popoverClosed))
    #expect(ranks() == ["a": .oldResult, "b": .oldResult])
    #expect(missions.page.tabMark == nil)
    // An old result stays old when the person opens its field.
    await store.send(.needsYou(.writingStarted(version: version)))
    await store.send(.needsYou(.itemsChanged(items)))
    #expect(ranks()["b"] == .oldResult)
  }

  // MARK: - A lead or a parent that is gone

  private static func lost(_ id: String = "a", isParentGone: Bool = false) throws -> MissionRow {
    var row = try row(id)
    (row.recoveries, row.isParentGone) = ([.newSession, .resumeLead], isParentGone)
    return row
  }

  @Test func aSecondClickWaitsForTheFirstRecovery() async throws {
    let calls = LockIsolated<[String]>([])
    let (answers, answer) = AsyncStream.makeStream(of: String?.self)
    let store = makeStore([try Self.lost()])
    store.dependencies.terminalClient.recoverMission = { id, recovery in
      calls.withValue { $0.append("\(id) \(recovery)") }
      for await failure in answers { return failure }
      return nil
    }
    // The row does not offer it.
    await store.send(.recoveryTapped("a", .resumeMission))
    await store.send(.recoveryTapped("a", .resumeLead)) { $0.recovering = ["a"] }
    await store.send(.recoveryTapped("a", .newSession))
    answer.yield("No session")
    await store.receive(\.recoveryFinished) {
      $0.recovering = []
      $0.failures = ["a": "No session"]
    }
    // The next click starts without the old failure.
    await store.send(.recoveryTapped("a", .newSession)) {
      $0.recovering = ["a"]
      $0.failures = [:]
    }
    answer.yield(nil)
    await store.receive(\.recoveryFinished) { $0.recovering = [] }
    #expect(calls.value == ["a resumeLead", "a newSession"])
  }

  @Test func aFailureGoesWithItsCause() async throws {
    let store = makeStore([])
    store.exhaustivity = .off
    for rows in [[try Self.row("a")], []] {
      await store.send(.rowsChanged([try Self.lost()]))
      await store.send(.recoveryFinished("a", failure: "No session"))
      #expect(store.state.failures == ["a": "No session"])
      await store.send(.rowsChanged(rows))
      #expect(store.state.failures.isEmpty)
    }
    // The Mission closed during the click.
    await store.send(.recoveryFinished("a", failure: "No session"))
    #expect(store.state.failures.isEmpty)
  }

  private static func planned(_ timerID: UUID = UUID(), blockedReason: String? = nil) throws -> MissionRow {
    var row = try row("a", completed)
    row.closeNotice = .init(
      closeAt: Date(timeIntervalSinceReferenceDate: 0), blockedReason: blockedReason, timerID: timerID)
    return row
  }

  /// Only a time that was not saved needs the person. The row shows the other results itself.
  @Test func keepOpenSendsTheNoticeOfTheRowAndSaysWhenItWasNotSaved() async throws {
    let row = try Self.planned()
    let notice = try #require(row.closeNotice)
    let (calls, results) = (LockIsolated<[MissionCloseNotice]>([]), LockIsolated([MissionKeepOpenResult]()))
    let store = makeStore([row])
    store.dependencies[TerminalClient.self].keepMissionOpen = { _, notice in
      calls.withValue { $0.append(notice) }
      return results.withValue { $0.removeFirst() }
    }
    store.exhaustivity = .off
    for result in [MissionKeepOpenResult.retry, .stale, .retry, .postponed] {
      results.setValue([result])
      await store.send(.keepOpenTapped("a", notice))
      await store.receive(\.keepOpenFinished)
      #expect((store.state.failure(of: row) != nil) == (result == .retry))
    }
    #expect(calls.value == Array(repeating: notice, count: 4))
  }

  /// Other work that Prowl must still write takes the notice away for a moment, and the date can still apply.
  @Test func theFailureToKeepOpenStaysWithItsPlan() async throws {
    let plan = UUID()
    let row = try Self.planned(plan)
    let store = makeStore([row])
    store.exhaustivity = .off
    func fail() async { await store.send(.keepOpenFinished("a", timerID: plan, .retry)) }
    func message(after row: MissionRow) async -> String? {
      await store.send(.rowsChanged([row]))
      return store.state.failure(of: row)
    }
    await fail()
    #expect(await message(after: try Self.planned(plan, blockedReason: "It has local commits.")) != nil)
    #expect(await message(after: try Self.row("a", Self.completed)) == nil)
    #expect(await message(after: row) != nil)
    // A different plan, and then not the old message again.
    #expect(await message(after: try Self.planned()) == nil)
    #expect(await message(after: row) == nil)
    // The failure of a plan is not one of the lead.
    await fail()
    #expect(await message(after: try Self.lost()) == nil)
    // The answer about an old plan comes after the new one.
    let new = try Self.planned()
    await store.send(.rowsChanged([new]))
    await fail()
    #expect(store.state.failure(of: new) == nil)
    await store.send(.rowsChanged([]))
    #expect(store.state.keepOpenFailures.isEmpty)
    await fail()
    #expect(store.state.keepOpenFailures.isEmpty)
  }

  private static func offer(_ agents: [String], questions: [String] = []) -> MissionAdoptionOffer {
    .init(
      missionID: "a", missionName: "a", handover: .init(questions: questions),
      candidates: agents.map { .init(id: $0, surfaceID: UUID(), runtime: "claude", branch: "main") })
  }

  @Test func theSheetMovesAMissionOnlyAfterTheClick() async throws {
    let (old, new) = (Self.offer(["x", "y"]), Self.offer(["y"], questions: ["q"]))
    let offers = LockIsolated([old, new])
    let calls = LockIsolated<[String]>([])
    let store = makeStore([try Self.lost(isParentGone: true), try Self.lost("b")])
    store.dependencies.terminalClient.missionAdoption = { _ in offers.withValue { $0.removeFirst() } }
    store.dependencies.terminalClient.adoptMission = { offer, agent in
      calls.withValue { $0.append("\(offer.handover.questions.count) \(agent)") }
      return offer == old ? "It changed" : nil
    }
    await store.send(.newParentTapped("b"))
    await store.send(.newParentTapped("a"))
    await store.receive(\.adoptionOffered) { $0.adoption = .init(offer: old) }
    await store.send(.adoption(.presented(.confirmTapped)))
    await store.send(\.adoption.binding.selection, "y") { $0.adoption?.selection = "y" }
    #expect(calls.value.isEmpty)
    await store.send(.adoption(.presented(.confirmTapped)))
    // The person reads the new facts before the second click.
    await store.receive(\.adoption.presented.adoptionFailed) {
      $0.adoption?.offer = new
      $0.adoption?.failure = "It changed"
    }
    await store.send(.adoption(.presented(.confirmTapped))) { $0.adoption?.failure = nil }
    await store.receive(\.adoption.dismiss) { $0.adoption = nil }
    #expect(calls.value == ["0 y", "1 y"])
  }

  // MARK: - Views

  private func height(_ view: some View) -> CGFloat {
    NSHostingController(rootView: VStack(spacing: 0) { view }).sizeThatFits(in: CGSize(width: 260, height: 2_000))
      .height
  }

  private func height(_ row: MissionRow, isExpanded: Bool = false, failure: String? = nil, width: CGFloat = 260)
    -> CGFloat
  {
    let names = ActiveAgentWorktreeMetadata(
      repositoryNamesByWorktreeID: [:], branchNamesByWorktreeID: [:], repositoryColorsByWorktreeID: [:])
    let view = MissionPageRowView(
      row: row, place: .init(worktreeID: row.worktreeID, names: names),
      isExpanded: isExpanded, isSelected: false, isHighlighted: false, isRecovering: false, failure: failure,
      needsYou: nil, pause: nil, onClose: {}, onTap: {}, onToggle: {}, onOpenPane: { _ in }, onRecover: { _ in },
      onChooseParent: {}, onPause: { _ in }, onKeepOpen: { _ in }, onWriting: { _ in })
    return NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 2_000)).height
  }

  @Test func onlyTheOpenRowHasTheAgentsAndTheButtons() throws {
    let (plain, lost) = (try Self.row("a"), try Self.lost(isParentGone: true))
    #expect(height(plain) == height(lost))
    #expect(height(plain) < height(plain, isExpanded: true))
    #expect(height(plain, isExpanded: true) < height(lost, isExpanded: true))
    #expect(height(lost, isExpanded: true) < height(lost, isExpanded: true, failure: "No session"))
  }

  /// A row that does not call the person has one line of its reason, also in a narrow sidebar.
  @Test func onlyAnUrgentRowHasTwoLinesOfItsReason() throws {
    let (quiet, urgent) = (try Self.row("a"), try Self.row("a", Self.needsYou))
    #expect(height(quiet, width: 220) == height(quiet, width: 600))
    #expect(height(urgent, width: 220) > height(quiet, width: 220))
    #expect(abs(height(urgent, width: 220) - height(urgent, width: 100)) <= 1)
  }

  @Test func theThirdLineNamesTheParentAndTheWorktree() {
    let names = ActiveAgentWorktreeMetadata(
      repositoryNamesByWorktreeID: ["/r/w": "shop", "/f/": "notes"],
      branchNamesByWorktreeID: ["/r/w": "fix", "/f/": "notes"], repositoryColorsByWorktreeID: [:])
    #expect(MissionRowPlace(worktreeID: "/r/w", names: names).text == "shop · fix")
    #expect(MissionRowPlace(parentName: "Release", worktreeID: "/r/w", names: names).text == "for Release · shop · fix")
    // The ID of a folder can have a slash at its end, and a folder has one name.
    #expect(MissionRowPlace(worktreeID: "/f", names: names).text == "notes")
    #expect(MissionRowPlace(worktreeID: "/gone", names: names).text.isEmpty)
  }

  @Test func theSettingIsThereOnlyWithTheSwitch() {
    func height(_ value: String) -> CGFloat {
      withDependencies {
        $0.featureFlags = FeatureFlags(environment: [MissionSwitch.name: value])
      } operation: {
        self.height(SidebarMissionsSection(isOn: .constant(true)))
      }
    }
    #expect(height("0") == 0)
    #expect(height("1") > 0)
  }

  /// The hotkeys of worktrees count these rows.
  @Test func missionsDoNotChangeTheOrderOfWorktrees() throws {
    let worktrees = ["wt1", "wt2"].map { name in
      Worktree(
        id: "/tmp/repo/" + name, name: name, detail: "", workingDirectory: URL(filePath: "/tmp/repo/" + name),
        repositoryRootURL: URL(filePath: "/tmp/repo"))
    }
    let repository = Repository(
      id: "/tmp/repo", rootURL: URL(filePath: "/tmp/repo"), name: "repo", worktrees: .init(uniqueElements: worktrees))
    var state = RepositoriesFeature.State()
    state.repositories = [repository]
    state.repositoryRoots = [.local(URL(filePath: "/tmp/repo"))]
    let order = state.orderedWorktreeRows()
    state.missions = .init(rows: [try Self.row("a", in: "/tmp/repo/wt2", Self.needsYou)])
    #expect(order.map(\.id) == worktrees.map(\.id) && state.orderedWorktreeRows() == order)
  }

  // MARK: - Writing

  /// A field that moves away or closes while the person types would lose the keys.
  @Test func theOrderWaitsWhileThePersonWrites() async throws {
    let (first, second) = (try Self.row("a"), try Self.row("b"))
    let urgent = try Self.row("b", Self.needsYou)
    let store = makeStore([first, second])
    store.exhaustivity = .off
    await store.send(.writingChanged("a", true))
    #expect(store.state.isWriting)
    await store.send(.rowsChanged([first, urgent]))
    #expect(store.state.page.rowIDs == ["a", "b"])
    // The field of a different row lost the focus before.
    await store.send(.writingChanged("b", false))
    #expect(store.state.isWriting)
    await store.send(.writingChanged("a", false))
    #expect(!store.state.isWriting)
    #expect(store.state.page.rowIDs == ["b", "a"])
  }

  /// Otherwise the hotkeys of the sidebar would stay off.
  @Test func theWritingEndsWithItsRow() async throws {
    let store = makeStore([try Self.row("a"), try Self.row("b")])
    store.exhaustivity = .off
    await store.send(.writingChanged("a", true))
    await store.send(.rowsChanged([try Self.row("b")]))
    #expect(!store.state.isWriting)
  }

  @Test func theRowSaysWhichWorkStopsTheAccept() throws {
    let blocked = MissionFacts(
      tasks: [.init(isBrief: true, holder: .lead, giver: .person, state: .submitted(.blocked))], items: [.result],
      openWork: [.working(agentID: "x")])
    #expect(blocked.resultBlocker != nil)
    let free = MissionFacts(
      tasks: [.init(isBrief: true, holder: .lead, giver: .person, state: .submitted(.acceptable))], items: [.result])
    #expect(free.resultBlocker == nil)

    func answers(_ kind: NeedsYouItem.Kind, blocker: String?) throws -> [NeedsYouAnswer] {
      var row = try Self.row("a")
      row.resultBlocker = blocker
      return row.answers(
        to: .init(
          id: "t", kind: kind, time: .now, missionID: "a", agentID: "lead", task: nil, text: "Text", missionName: "a",
          outcome: .succeeded))
    }
    #expect(try answers(.result(.succeeded), blocker: nil) == [.accept, .return])
    #expect(try answers(.result(.succeeded), blocker: "Tests run") == [.return])
    #expect(try answers(.result(.failed), blocker: nil) == [.return, .cancel])
    // The question about a review is not the one about the result.
    #expect(try answers(.question(.returnLimit), blocker: "Tests run") == [.accept, .return, .cancel])
  }
}
