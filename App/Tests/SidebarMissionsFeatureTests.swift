import AppKit
import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import SwiftUI
import Testing

@testable import Prowl

/// The rows of Missions in the sidebar (docs-ai 103.036).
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

  private static func entry(_ surfaceID: UUID, in worktree: String = worktree) -> ActiveAgentEntry {
    ActiveAgentEntry(
      id: surfaceID, worktreeID: worktree, worktreeName: "wt1", workingDirectory: nil,
      tabID: TerminalTabID(rawValue: UUID()), paneTitle: "Agent", surfaceID: surfaceID, paneIndex: 0,
      iconLookupToken: "claude", agent: .claude, rawState: .idle, displayState: .done,
      lastChangedAt: Date(timeIntervalSince1970: 1_000))
  }

  private static let needsYou = MissionFacts(items: [.question("q", from: .lead)])
  private static let problem = MissionFacts(unseenRoles: ["reviewer"])
  private static let completed = MissionFacts(state: .completed)

  /// Records the Missions that the person saw.
  private func makeStore(_ rows: [MissionRow], seen: LockIsolated<[String]> = .init([])) -> TestStoreOf<
    SidebarMissionsFeature
  > {
    TestStore(initialState: .init(rows: rows)) {
      SidebarMissionsFeature()
    } withDependencies: {
      $0[TerminalClient.self].markMissionSeen = { id in seen.withValue { $0.append(id) } }
    }
  }

  @Test func aTapOpensAndClosesTheRow() async throws {
    let seen = LockIsolated<[String]>([])
    let store = makeStore([try Self.row("a"), try Self.row("b", Self.needsYou)], seen: seen)
    await store.send(.rowTapped("b")) { $0.expandedIDs = ["b"] }
    await store.send(.rowTapped("a")) { $0.expandedIDs = ["a", "b"] }
    await store.send(.rowTapped("b")) { $0.expandedIDs = ["a"] }
    await store.send(.rowTapped("gone"))
    #expect(seen.value.isEmpty)
  }

  @Test func onlyTheOpenRowOfACompletedMissionMakesItSeen() async throws {
    let seen = LockIsolated<[String]>([])
    var facts = Self.completed
    facts.isSeen = true
    let store = makeStore([try Self.row("new", Self.completed), try Self.row("old", facts)], seen: seen)
    await store.send(.rowTapped("old")) { $0.expandedIDs = ["old"] }
    #expect(seen.value.isEmpty)
    await store.send(.rowTapped("new")) { $0.expandedIDs = ["old", "new"] }
    await store.finish()
    #expect(seen.value == ["new"])
    await store.send(.rowTapped("new")) { $0.expandedIDs = ["old"] }
    #expect(seen.value == ["new"])
  }

  @Test func aMissionThatEndedIsNotOpenAnyMore() async throws {
    let rows = [try Self.row("a"), try Self.row("b")]
    let store = makeStore(rows)
    await store.send(.rowTapped("a")) { $0.expandedIDs = ["a"] }
    await store.send(.rowTapped("b")) { $0.expandedIDs = ["a", "b"] }
    await store.send(.rowsChanged([rows[1]])) {
      $0.rows = [rows[1]]
      $0.expandedIDs = ["b"]
    }
  }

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

  @Test func theWorktreeHasItsMissionsAndTheMostUrgentState() throws {
    typealias State = SidebarMissionsFeature.State
    let rows = [
      try Self.row("a", Self.problem), try Self.row("b", Self.needsYou), try Self.row("c", in: "/tmp/repo/wt2"),
      try Self.row("d", in: "/tmp/repo/wt3", Self.completed),
    ]
    var state = State(rows: rows)
    #expect(state.rows(in: Self.worktree).map(\.id) == ["a", "b"])
    #expect(state.rows(in: Self.worktree + "/").map(\.id) == ["a", "b"])
    #expect(state.alert(in: Self.worktree) == .needsYou)
    #expect(State(rows: [rows[0]]).alert(in: Self.worktree) == .problem)
    #expect(state.alert(in: "/tmp/repo/wt2") == nil)
    // The completed Mission has its own mark. It does not call the person.
    #expect(state.alert(in: "/tmp/repo/wt3") == nil)
    state.showsRows = false
    #expect(!state.isVisible && state.rows(in: Self.worktree).isEmpty && state.alert(in: Self.worktree) == nil)
    #expect(!State().isVisible && State(rows: []).isVisible)
  }

  @Test func anAgentOfAMissionHasNoSecondRow() throws {
    let (member, visitor, alone) = (UUID(), UUID(), UUID())
    // The pane of a member can be in a different worktree than its Mission.
    let state = SidebarMissionsFeature.State(
      rows: [try Self.row("a", pane: member), try Self.row("b", in: "/tmp/repo/wt2", pane: visitor)])
    let entries = [member, visitor, alone].map { Self.entry($0) } + [Self.entry(UUID(), in: "/tmp/repo/wt2")]
    let agents = SidebarAgentRow.rows(in: Self.worktree, entries: entries, missionPanes: state.missionPanes)
    #expect(agents.map(\.id) == [alone])
    // "Done" is a mark of the Active Agents panel for a pane that the person did not see.
    #expect(agents.first?.state == .idle)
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

  private func height(_ missions: SidebarMissionsFeature.State, agent: UUID) -> CGFloat {
    var state = RepositoriesFeature.State()
    state.missions = missions
    state.activeAgents.entries = [Self.entry(agent)]
    let store = Store(initialState: state) { RepositoriesFeature() }
    return height(SidebarMissionRowsView(worktreeID: Self.worktree, store: store))
  }

  @Test(.dependencies) func theSidebarHasNoSignOfMissionsWhileTheyAreOff() throws {
    let agent = UUID()
    let rows = [try Self.row("a", Self.needsYou)]
    #expect(height(SidebarMissionsFeature.State(), agent: agent) == 0)
    #expect(height(SidebarMissionsFeature.State(rows: rows, showsRows: false), agent: agent) == 0)
    let agentRow = height(SidebarMissionsFeature.State(rows: []), agent: agent)
    let all = height(SidebarMissionsFeature.State(rows: rows), agent: agent)
    let open = height(SidebarMissionsFeature.State(rows: rows, expandedIDs: ["a"]), agent: agent)
    #expect(agentRow > 0 && all > agentRow && open > all)
    // Only the open row has the buttons.
    let lost = [try Self.lost(isParentGone: true)]
    let plain = height(SidebarMissionsFeature.State(rows: [try Self.row("a")], expandedIDs: ["a"]), agent: agent)
    let buttons = height(SidebarMissionsFeature.State(rows: lost, expandedIDs: ["a"]), agent: agent)
    let failed = height(
      SidebarMissionsFeature.State(rows: lost, expandedIDs: ["a"], failures: ["a": "No session"]), agent: agent)
    #expect(plain < buttons && buttons < failed)
    #expect(
      height(SidebarMissionsFeature.State(rows: lost), agent: agent)
        == height(SidebarMissionsFeature.State(rows: [try Self.row("a")]), agent: agent))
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
    state.missions.rows = [try Self.row("a", in: "/tmp/repo/wt2", Self.needsYou)]
    #expect(order.map(\.id) == worktrees.map(\.id) && state.orderedWorktreeRows() == order)
  }
}
