import Foundation
import ProwlCLIShared
import SQLite3
import Testing

@testable import Prowl

/// The durable agent records of docs-ai 103 A6a: when Prowl starts, updates, and retires one.
@MainActor
struct AgentRecordTests {
  @Test func aProfileLaunchStartsARecordAndAPlainTabDoesNot() throws {
    let fixture = try RecordFixture()
    let surfaceID = try fixture.launch()
    let plainTab = try #require(fixture.state.createTab())
    let plainPane = try #require(fixture.state.focusedSurfaceId(in: plainTab))

    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: surfaceID))
    #expect(fixture.owner.inboxOwner(at: surfaceID) == agentID)
    #expect(fixture.owner.inboxOwner(at: plainPane) == nil)
    #expect(fixture.manager.agentRecords.agentID(surfaceID: plainPane) == nil)
    #expect(fixture.manager.agentRecords.agentIDsBySurfaceID == [surfaceID: agentID])
    let record = try #require(try fixture.owner.agents(state: .live).first)
    #expect(record.id == agentID)
    #expect(record.profileID == fixture.profileID.uuidString)
    #expect(record.runtime == "claude")
    #expect(record.sessionID == nil)
    #expect(
      record.worktree == .init(id: "/tmp/repo/records", path: "/tmp/repo/records", root: "/tmp/repo", branch: "records")
    )
    #expect(record.lastPane == surfaceID.uuidString)
    #expect(try fixture.owner.agents(state: .live).count == 1)
    #expect(try fixture.events() == [["agent.started", "app", agentID]])
  }

  @Test func onlyAnExactSessionOfTheLaunchedRuntimeIsSaved() throws {
    let fixture = try RecordFixture()
    let surfaceID = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: surfaceID))
    func report(_ id: String, _ confidence: AgentSession.Confidence, agent: DetectedAgent = .claude) throws {
      fixture.state.onAgentEntryChanged?(try fixture.entry(surfaceID, agent: agent, session: id, confidence))
    }

    try report("guess", .high)
    try report("other-runtime", .exact, agent: .codex)
    #expect(try fixture.sessionID() == nil)
    try report("first", .exact)
    try report("first", .exact)
    #expect(try fixture.sessionID() == "first")
    // A new conversation in the same agent.
    try report("second", .exact)
    #expect(try fixture.sessionID() == "second")
    // The managed hook belongs to the launch; the detector no longer moves the ID after it.
    fixture.manager.agentRecords.hookReported(sessionID: "hooked", surfaceID: surfaceID)
    try report("lagging", .exact)
    #expect(try fixture.sessionID() == "hooked")
    #expect(
      try fixture.events() == [
        ["agent.started", "app", agentID], ["agent.session", "app", agentID], ["agent.session", "app", agentID],
        ["agent.session", "app", agentID],
      ])
  }

  @Test func aClosedPaneAndAnEndedAgentRetireTheirRecordsOnce() throws {
    let fixture = try RecordFixture()
    let closed = try fixture.launch()
    let ended = try fixture.launch()
    let closedID = try #require(fixture.manager.agentRecords.agentID(surfaceID: closed))
    let endedID = try #require(fixture.manager.agentRecords.agentID(surfaceID: ended))

    #expect(fixture.state.closeSurface(id: closed, confirmation: .skip))
    fixture.state.surfaceAgentStates[ended] = PaneAgentState(detectedAgent: .claude)
    fixture.state.removeAgentEntryIfNeeded(surfaceID: ended)
    #expect(fixture.state.surfaceView(for: ended) != nil)
    #expect(fixture.owner.inboxOwner(at: closed) == nil)
    #expect(fixture.owner.inboxOwner(at: ended) == nil)
    // A later agent in the same pane is not the agent of the record.
    fixture.state.onAgentEntryChanged?(try fixture.entry(ended, agent: .claude, session: "later", .exact))
    fixture.state.surfaceAgentStates[ended] = PaneAgentState(detectedAgent: .claude)
    fixture.state.removeAgentEntryIfNeeded(surfaceID: ended)
    #expect(fixture.state.closeSurface(id: ended, confirmation: .skip))

    #expect(fixture.manager.agentRecords.agentIDsBySurfaceID.isEmpty)
    #expect(try fixture.owner.agents(state: .live).isEmpty)
    let gone = try fixture.owner.agents(state: .gone)
    #expect(Set(gone.map(\.id)) == [closedID, endedID])
    #expect(gone.first { $0.id == closedID }?.goneReason == .paneClosed)
    #expect(gone.first { $0.id == endedID }?.goneReason == .agentExit)
    #expect(gone.allSatisfy { $0.sessionID == nil })
    #expect(
      try fixture.events().filter { $0[0] == "agent.gone" } == [
        ["agent.gone", "app.pane-closed", closedID], ["agent.gone", "app.agent-gone", endedID],
      ])
  }

  /// Without `COMMAND_FINISHED`, the next agent can appear before the entry is released.
  @Test func aNewLocalLaunchRootEndsTheRecordAndAnEngineReplacementDoesNot() throws {
    let fixture = try RecordFixture()
    let surfaceID = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: surfaceID))
    fixture.state.onAgentEntryChanged?(try fixture.entry(surfaceID, agent: .claude, session: "original", .exact))
    let launched = PaneAgentState(detectedAgent: .claude, agentProcess: .local(101), launchProcess: .local(100))

    // The same launch root with a new engine process is the same launch.
    let engine = PaneAgentState(detectedAgent: .claude, agentProcess: .local(102), launchProcess: .local(100))
    fixture.state.retireReplacedLocalLaunch(previous: launched, next: engine, surfaceID: surfaceID)
    #expect(fixture.manager.agentRecords.agentID(surfaceID: surfaceID) == agentID)
    #expect(fixture.state.launchProfilesBySurface[surfaceID] != nil)

    // Another agent of the same runtime started by hand, with no probe gap in between.
    let successor = PaneAgentState(detectedAgent: .claude, agentProcess: .local(201), launchProcess: .local(200))
    fixture.state.retireReplacedLocalLaunch(previous: launched, next: successor, surfaceID: surfaceID)
    fixture.state.onAgentEntryChanged?(try fixture.entry(surfaceID, agent: .claude, session: "manual", .exact))
    #expect(fixture.manager.agentRecords.agentID(surfaceID: surfaceID) == nil)
    #expect(fixture.state.launchProfilesBySurface[surfaceID] == nil)
    let gone = try #require(try fixture.owner.agents(state: .gone).first)
    #expect(gone.id == agentID && gone.goneReason == .agentExit && gone.sessionID == "original")
    #expect(try fixture.events().last == ["agent.gone", "app.agent-gone", agentID])
  }

  @Test func aRestartRetiresEveryLiveRecordAndGoneRecordsAreNewestFirst() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let ticks = Ticks()
    let ids: [String]
    do {
      let owner = try CoordinationStore(baseDirectory: root)
      // Early fixed times: the restart, at the real time, is later than each of them.
      let book = AgentRecordBook(store: owner, now: { ticks.next() })
      let panes = [UUID(), UUID(), UUID()]
      for pane in panes {
        book.launched(RecordFixture.plan(UUID()), surfaceID: pane, in: RecordFixture.worktree)
      }
      ids = panes.compactMap { book.agentID(surfaceID: $0) }
      book.hookReported(sessionID: "kept", surfaceID: panes[1])
      book.surfaceClosed(panes[0])
    }
    let owner = try CoordinationStore(baseDirectory: root)
    #expect(try owner.agents(state: .live).isEmpty)
    let gone = try owner.agents(state: .gone)
    #expect(gone.map(\.goneReason) == [.restart, .restart, .paneClosed])
    #expect(Set(gone.prefix(2).map(\.id)) == [ids[1], ids[2]])
    #expect(gone.first { $0.id == ids[1] }?.sessionID == "kept")
    #expect(gone.last?.id == ids[0])
    #expect(try AgentRecordBook(store: owner).goneRecords() == gone)
  }

  @Test func aSecondInstanceKeepsNoRecords() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = try CoordinationStore(baseDirectory: root)
    let fallback = AgentDispatchStore.live(baseDirectory: root)
    #expect(fallback.coordination == nil)
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(), agentDispatchStore: fallback, skipsSurfaceCreationForTesting: true)
    let surfaceID = try manager.launchPreparedAgentProfile(
      RecordFixture.prepared(RecordFixture.plan(UUID())), in: RecordFixture.worktree
    ).get().surfaceID

    #expect(!manager.agentRecords.isDurable)
    #expect(manager.agentRecords.agentID(surfaceID: surfaceID) == nil)
    #expect(try manager.agentRecords.goneRecords() == nil)
    #expect(try owner.agents(state: .live).isEmpty)
    let handler = AgentsCommandHandler(
      snapshotProvider: { throw CoordinationStore.Failure.database },
      goneProvider: { try manager.agentRecords.goneRecords().map { .init(records: $0, profileNamesByID: [:]) } })
    let response = await handler.handle(
      envelope: CommandEnvelope(output: .json, command: .agents(AgentsInput(gone: true))))
    #expect(response.error?.code == CLIErrorCode.agentsFailed)
    #expect(response.command == "agents")
  }
}

@MainActor
private final class RecordFixture {
  static let worktree = Worktree(
    id: "/tmp/repo/records", name: "records", detail: "", workingDirectory: URL(fileURLWithPath: "/tmp/repo/records"),
    repositoryRootURL: URL(fileURLWithPath: "/tmp/repo"))

  let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  let profileID = UUID()
  let owner: CoordinationStore
  let manager: WorktreeTerminalManager
  let state: WorktreeTerminalState

  init() throws {
    owner = try CoordinationStore(baseDirectory: root)
    manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(), agentDispatchStore: AgentDispatchStore(coordination: owner),
      skipsSurfaceCreationForTesting: true)
    state = manager.state(for: Self.worktree)
  }

  deinit {
    try? FileManager.default.removeItem(at: root)
  }

  static func plan(_ profileID: UUID) -> AgentProfileLaunchPlan {
    AgentProfileLaunchPlan(
      profileID: profileID, profileName: "Reviewer", runtime: .claude,
      invocation: AgentInvocation(executable: "claude", arguments: []), commandEnvironment: [], placement: .tab,
      splitDirection: .right, surfaceEnvironment: [:], dedicatedHome: nil)
  }

  static func prepared(_ plan: AgentProfileLaunchPlan) -> PreparedAgentProfileLaunch {
    PreparedAgentProfileLaunch(
      context: FrozenAgentProfileLaunchContext(
        request: AgentProfileLaunchRequest(plan: plan, placement: .tab(background: false)),
        inheritedCWD: URL(fileURLWithPath: "/tmp/repo/records"), anchorSurfaceID: nil),
      warnings: [])
  }

  func launch() throws -> UUID {
    try manager.launchPreparedAgentProfile(Self.prepared(Self.plan(profileID)), in: Self.worktree).get().surfaceID
  }

  func entry(
    _ surfaceID: UUID, agent: DetectedAgent, session: String, _ confidence: AgentSession.Confidence
  ) throws -> ActiveAgentEntry {
    ActiveAgentEntry(
      id: surfaceID, worktreeID: Self.worktree.id, worktreeName: "records", workingDirectory: nil,
      tabID: try #require(state.tabID(containing: surfaceID)), paneTitle: "Agent", surfaceID: surfaceID,
      paneIndex: 1, iconLookupToken: agent.rawValue, agent: agent,
      session: AgentSession(id: session, transcriptPath: nil, source: .processLog, confidence: confidence),
      rawState: .working, displayState: .working, lastChangedAt: Date())
  }

  func sessionID() throws -> String? {
    try owner.agents(state: .live).first?.sessionID
  }

  /// Read beside the live store: its folder lock keeps `CoordinationDatabase` out.
  func events() throws -> [[String]] {
    var handle: OpaquePointer?
    let path = root.appending(path: "state/coordination.sqlite").path
    guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
      throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_close(handle) }
    var statement: OpaquePointer?
    let query = "SELECT kind, actor, record_id FROM events WHERE kind LIKE 'agent.%' ORDER BY sequence"
    guard sqlite3_prepare_v2(handle, query, -1, &statement, nil) == SQLITE_OK else {
      throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_finalize(statement) }
    var rows: [[String]] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      rows.append((0..<3).map { String(cString: sqlite3_column_text(statement, $0)) })
    }
    return rows
  }
}

@MainActor
private final class Ticks {
  private var count = 0.0

  func next() -> Date {
    count += 1
    return Date(timeIntervalSinceReferenceDate: count)
  }
}
