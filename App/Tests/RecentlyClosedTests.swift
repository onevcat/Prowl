import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// Recently Closed on the Missions page (docs-ai 103.045). `ClosedMissionTests` has the store and the command.
@Suite(.dependencies)
@MainActor
struct RecentlyClosedTests {
  private static func closed(_ id: String, _ sequence: Int = 1, blocker: String? = nil) -> ClosedMissionRow {
    let worktree = MissionWorktree(id: "/r/\(id)", path: "/r/\(id)", root: "/r", branch: id, created: nil)
    return .init(
      mission: .init(
        id: id, name: id, worktree: worktree, sequence: sequence, time: Date(timeIntervalSinceReferenceDate: 0),
        reason: nil),
      blocker: blocker)
  }

  private static func row(_ id: String, _ recoveries: [MissionRecovery] = []) throws -> MissionRow {
    MissionRow(
      id: id, name: id, worktreeID: "/r/\(id)", summary: try #require(MissionSummary(MissionFacts())), leadPane: nil,
      agents: [], recoveries: recoveries)
  }

  /// The history that the client reads, and the number of teams that each read asked for.
  private final class History {
    var rows: [ClosedMissionRow]
    var fails = false
    private(set) var reads: [Int] = []

    init(_ rows: [ClosedMissionRow] = []) { self.rows = rows }

    func read(_ limit: Int) -> ClosedMissionPage? {
      reads.append(limit)
      return fails ? nil : .init(rows: Array(rows.prefix(limit)), hasMore: rows.count > limit)
    }
  }

  private func makeStore(
    _ history: History, rows: [MissionRow] = [], isOpen: Bool = true, arriving: Set<String> = [],
    reopen: @escaping @MainActor @Sendable (ClosedMission) async -> MissionReopenResult = { _ in .failed("?") }
  ) -> TestStoreOf<SidebarMissionsFeature> {
    var state = SidebarMissionsFeature.State(rows: rows)
    state.arriving = arriving
    if isOpen {
      state.closed.isOpen = true
      state.closed.page = .init(
        rows: Array(history.rows.prefix(ClosedMissionList.pageSize)),
        hasMore: history.rows.count > ClosedMissionList.pageSize)
    }
    let store = TestStore(initialState: state) {
      SidebarMissionsFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0[TerminalClient.self].closedMissions = { history.read($0) }
      $0[TerminalClient.self].reopenMission = reopen
    }
    store.exhaustivity = .off
    return store
  }

  // MARK: - Reading

  @Test func nothingReadsTheHistoryBeforeTheSectionOpens() async throws {
    let history = History([Self.closed("a")])
    let store = makeStore(history, rows: [try Self.row("m")], isOpen: false)
    await store.send(.rowsChanged([]))
    await store.finish()
    #expect(history.reads.isEmpty)
    await store.send(.closed(.headerTapped))
    await store.receive(\.closed.pageRead) { $0.closed.page = .init(rows: [Self.closed("a")]) }
    await store.send(.closed(.headerTapped)) { $0.closed = .init() }
    await store.send(.rowsChanged([try Self.row("m")]))
    await store.finish()
    #expect(history.reads == [20])
  }

  @Test func showMoreKeepsTheListAndItsNewLength() async throws {
    let history = History((0..<45).map { Self.closed("\($0)", 100 - $0) })
    let store = makeStore(history)
    #expect(store.state.closed.page?.rows.count == 20 && store.state.closed.page?.hasMore == true)
    await store.send(.closed(.showMoreTapped))
    await store.receive(\.closed.pageRead)
    #expect(store.state.closed.page?.rows.count == 40 && store.state.closed.page?.hasMore == true)
    // A Mission closes: the list must not become short again.
    await store.send(.rowsChanged([try Self.row("m")]))
    await store.receive(\.closed.pageRead)
    #expect(history.reads == [40, 40])
  }

  @Test func aReadThatFailsIsNotAnEmptyHistory() async throws {
    let history = History([Self.closed("a")])
    history.fails = true
    let store = makeStore(history, isOpen: false)
    await store.send(.closed(.headerTapped))
    await store.receive(\.closed.pageRead) {
      $0.closed.didFail = true
      $0.closed.page = nil
    }
    history.fails = false
    await store.send(.closed(.headerTapped))
    await store.send(.closed(.headerTapped))
    await store.receive(\.closed.pageRead) {
      $0.closed.didFail = false
      $0.closed.page = .init(rows: [Self.closed("a")])
    }
  }

  @Test func onlyAMissionThatOpensOrClosesReadsTheHistoryAgain() async throws {
    let history = History()
    let (first, second) = (try Self.row("a"), try Self.row("b"))
    let store = makeStore(history, rows: [first, second])
    var changed = first
    changed.isLeadWorking = true
    await store.send(.rowsChanged([changed, second]))
    await store.finish()
    #expect(history.reads.isEmpty)
    history.rows = [Self.closed("b")]
    await store.send(.rowsChanged([changed]))
    await store.receive(\.closed.pageRead) { $0.closed.page = .init(rows: [Self.closed("b")]) }
  }

  /// A new row at the top would move a different button below the pointer.
  @Test func thePointerHoldsTheReadUntilItRests() async throws {
    let history = History([Self.closed("a")])
    let store = makeStore(history, rows: [try Self.row("b"), try Self.row("c")])
    await store.send(.orderHeld(true))
    history.rows = [Self.closed("b", 2), Self.closed("a")]
    await store.send(.rowsChanged([try Self.row("c")]))
    history.rows.insert(Self.closed("c", 3), at: 0)
    await store.send(.rowsChanged([]))
    await store.finish()
    #expect(history.reads.isEmpty && store.state.closed.page?.rows.map(\.id) == ["a"])
    await store.send(.orderHeld(false))
    await store.receive(\.closed.pageRead)
    #expect(store.state.closed.page?.rows.map(\.id) == ["c", "b", "a"])
    // Nothing is left to read.
    await store.send(.orderHeld(true))
    await store.send(.orderHeld(false))
    await store.finish()
    #expect(history.reads == [20])
  }

  /// The Missions stay the same, but the check of a worktree has a new answer.
  @Test func aWorktreeThatComesBackReadsTheHistoryAgain() async throws {
    let history = History([Self.closed("a", blocker: "Archived")])
    let root = URL(filePath: "/r")
    let worktree = Worktree(
      id: "/r/a", name: "a", detail: "", workingDirectory: root.appending(path: "a"), repositoryRootURL: root)
    var state = RepositoriesFeature.State()
    state.repositories = [Repository(id: "/r", rootURL: root, name: "r", worktrees: [worktree])]
    state.archivedWorktrees = [ArchivedWorktree(id: worktree.id, archivedAt: Date(timeIntervalSince1970: 0))]
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0[TerminalClient.self].closedMissions = { history.read($0) }
    }
    store.exhaustivity = .off
    // Nothing reads the history while the section is closed.
    await store.send(.worktreeLifecycle(.unarchiveWorktree(worktree.id)))
    await store.finish()
    #expect(history.reads.isEmpty)

    await store.send(.missions(.closed(.headerTapped)))
    await store.finish()
    #expect(history.reads == [20])
    history.rows = [Self.closed("a", blocker: "Archived")]
    await store.send(.worktreeLifecycle(.archiveWorktreeApply(worktree.id, "/r")))
    await store.finish()
    await store.skipReceivedActions()
    #expect(store.state.missions.closed.page?.rows.first?.blocker == "Archived")
    let reads = history.reads.count

    // The pointer holds this read too.
    await store.send(.missions(.orderHeld(true)))
    history.rows = [Self.closed("a")]
    await store.send(.worktreeLifecycle(.unarchiveWorktree(worktree.id)))
    await store.finish()
    await store.skipReceivedActions()
    #expect(history.reads.count == reads)
    await store.send(.missions(.orderHeld(false)))
    await store.finish()
    await store.skipReceivedActions()
    #expect(history.reads.count == reads + 1)
    #expect(store.state.missions.closed.page?.rows.first?.blocker == nil)
  }

  // MARK: - Reopen

  @Test func aReopenedMissionShowsItsRow() async throws {
    let history = History([Self.closed("a")])
    let (results, result) = AsyncStream.makeStream(of: MissionReopenResult.self)
    let store = makeStore(history) { _ in
      for await result in results { return result }
      return .failed("?")
    }
    await store.send(.orderHeld(true))
    await store.send(.closed(.reopenTapped("a"))) { $0.closed.reopening = ["a"] }
    // A second click starts nothing.
    await store.send(.closed(.reopenTapped("a")))
    history.rows = []
    // The Mission is open while its team starts, and the person waits for this change of the list.
    await store.send(.rowsChanged([try Self.row("a")])) {
      $0.highlightedID = "a"
      $0.reveal = .init(count: 1, missionID: "a")
    }
    await store.receive(\.closed.pageRead) { $0.closed.page = .init() }
    result.yield(.reopened(warnings: []))
    await store.receive(\.closed.reopenFinished) { $0.closed.reopening = [] }
    await store.finish()
    #expect(store.state.reopenNotes.isEmpty && store.state.expandedIDs.isEmpty && store.state.reveal?.count == 1)
  }

  @Test(arguments: [true, false])
  func theRowNamesWhoDidNotComeBack(isResultFirst: Bool) async throws {
    let history = History([Self.closed("a")])
    let store = makeStore(history, arriving: ["a"])
    let row = try Self.row("a")
    let steps: [SidebarMissionsFeature.Action] = [
      .closed(.reopenFinished(Self.closed("a").mission, .reopened(warnings: ["dev-1: gone", "dev-2: gone"]))),
      .rowsChanged([row]),
    ]
    for step in isResultFirst ? steps : steps.reversed() { await store.send(step) }
    await store.finish()
    #expect(store.state.failure(of: row) == "dev-1: gone\ndev-2: gone")
    #expect(store.state.expandedIDs == ["a"] && store.state.reveal?.missionID == "a")
    // It stays until the person closes the row.
    await store.send(.rowsChanged([row]))
    #expect(store.state.failure(of: row) != nil)
    await store.send(.chevronTapped("a"))
    #expect(store.state.failure(of: row) == nil)
  }

  @Test func aMissionWithoutItsLeadSaysWhyUntilTheLeadIsBack() async throws {
    let history = History([Self.closed("a")])
    let store = makeStore(history) { _ in .interrupted("No session") }
    let gone = try Self.row("a", [.newSession, .resumeLead])
    await store.send(.closed(.reopenTapped("a")))
    await store.receive(\.closed.reopenFinished)
    history.rows = []
    await store.send(.rowsChanged([gone]))
    await store.finish()
    #expect(store.state.failure(of: gone) == "No session" && store.state.expandedIDs == ["a"])
    #expect(store.state.closed.failures.isEmpty)
    let back = try Self.row("a")
    await store.send(.rowsChanged([back]))
    await store.finish()
    #expect(store.state.failure(of: back) == nil)
  }

  @Test func aRefusalStaysInTheRowOfThisClose() async throws {
    let history = History([Self.closed("a", 4)])
    let store = makeStore(history) { _ in .failed("A Mission uses this worktree.") }
    await store.send(.closed(.reopenTapped("a")))
    await store.receive(\.closed.reopenFinished) {
      $0.closed.failures = [4: "A Mission uses this worktree."]
      $0.closed.reopening = []
      $0.arriving = []
    }
    // The read after a failure can have a newer cause.
    history.rows = [Self.closed("a", 4, blocker: "Gone")]
    await store.receive(\.closed.pageRead)
    // A later reopen from a command does not move the page.
    await store.send(.rowsChanged([try Self.row("a")]))
    await store.finish()
    #expect(store.state.reveal == nil && store.state.reopenNotes.isEmpty)
  }

  @Test func aMissionWithoutItsWorktreeDoesNotReopen() async throws {
    let store = makeStore(History([Self.closed("a", blocker: "Gone")]))
    await store.send(.closed(.reopenTapped("a")))
    await store.send(.closed(.reopenTapped("other")))
    #expect(store.state.closed.reopening.isEmpty && store.state.arriving.isEmpty)
  }

  // MARK: - The log

  @Test func theLogAddsPagesInTheirOrder() async throws {
    let mission = Self.closed("a", 120).mission
    let asked = LockIsolated<[Int]>([])
    let fails = LockIsolated(false)
    let store = TestStore(initialState: ClosedMissionLogFeature.State(mission: mission)) {
      ClosedMissionLogFeature()
    } withDependencies: {
      $0[TerminalClient.self].closedMissionEvents = { _, last, limit in
        asked.withValue { $0.append(last) }
        guard !fails.value else { return nil }
        return (last + 1...120).prefix(limit).map {
          MissionLogEvent(sequence: $0, time: "", actor: "app", kind: "mission.started", member: nil)
        }
      }
    }
    store.exhaustivity = .off
    await store.send(.task)
    await store.receive(\.eventsRead)
    #expect(store.state.events.map(\.sequence) == Array(1...50) && store.state.hasMore)
    // A page that fails keeps what the person reads.
    fails.setValue(true)
    await store.send(.showMoreTapped)
    await store.receive(\.eventsRead)
    #expect(store.state.didFail && store.state.events.count == 50)
    fails.setValue(false)
    for _ in 0..<2 {
      await store.send(.showMoreTapped)
      await store.receive(\.eventsRead)
    }
    #expect(store.state.events.map(\.sequence) == Array(1...120) && !store.state.hasMore && !store.state.didFail)
    #expect(asked.value == [0, 50, 50, 100])
  }

  @Test func aSecondClickDoesNotReadTheSamePageTwice() async {
    var state = ClosedMissionLogFeature.State(mission: Self.closed("a").mission)
    state.isReading = true
    let store = TestStore(initialState: state) { ClosedMissionLogFeature() }
    await store.send(.showMoreTapped)
  }

  @Test func showLogIsAboutTheCloseOfTheRow() async throws {
    let store = makeStore(History([Self.closed("a", 7)]))
    await store.send(.closed(.logTapped("other")))
    #expect(store.state.closedLog == nil)
    await store.send(.closed(.logTapped("a"))) { $0.closedLog = .init(mission: Self.closed("a", 7).mission) }
  }

  // MARK: - Text

  @Test(arguments: [
    (MissionCloseReason(kind: "manual"), "Closed by you"),
    (.init(kind: "command"), "Closed by a command"),
    (.init(kind: "parent"), "Closed by its parent agent"),
    (.init(kind: "inactive"), "Closed after three days without work"),
    (.init(kind: "merged", reference: "PR #72"), "Closed when PR #72 merged"),
    (.init(kind: "merged"), "Closed when its pull request merged"),
    (.init(kind: "future"), "Closed"), (nil, "Closed"),
  ])
  func theReasonSaysWhoClosedIt(reason: MissionCloseReason?, text: String) {
    var mission = Self.closed("a").mission
    mission = .init(
      id: mission.id, name: mission.name, worktree: mission.worktree, sequence: 1, time: mission.time, reason: reason)
    #expect(mission.reasonText == text)
  }

  @Test func aForgottenWorktreeKeepsItsNames() {
    let names = SidebarListView.activeAgentWorktreeMetadata(repositories: [], customTitles: [:])
    #expect(MissionRowPlace(Self.closed("fix").mission.worktree, names: names).text == "r · fix")
  }
}
