import Clocks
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

  // MARK: - Resume

  @Test func aResumeReusesTheRecordWithTheCurrentProfileSettings() async throws {
    let fixture = try RecordFixture()
    let (agentID, oldPane) = try fixture.goneRecord()
    // The Profile changed its model after the first launch: the resume uses the new one.
    let handler = fixture.resumeHandler(profile: fixture.profile(model: "claude-haiku-5-5")) { pane in
      fixture.reportExactSession("S1", in: pane)
    }

    let response = await handler.handle(envelope: RecordFixture.resume(agentID))

    let payload = try #require(try response.data?.decode(as: AgentsResumePayload.self))
    let pane = try #require(fixture.launchedPanes.first)
    #expect(fixture.launchedPanes.count == 1 && pane != oldPane)
    #expect(fixture.launchedPlans.map(\.invocation.arguments) == [["--model", "claude-haiku-5-5", "--resume", "S1"]])
    #expect(
      payload
        == AgentsResumePayload(
          agentID: agentID, pane: .init(id: pane.uuidString, handle: fixture.state.paneHandle(for: pane)),
          runtime: "claude", sessionID: "S1",
          profile: .init(id: fixture.profileID.uuidString, name: "Reviewer", settings: "current")))
    #expect(fixture.manager.agentRecords.agentIDsBySurfaceID == [pane: agentID])
    #expect(!fixture.manager.agentRecords.isResuming(agentID))
    let record = try #require(try fixture.owner.agents(state: .live).first)
    #expect(record.id == agentID && record.lastPane == pane.uuidString && record.sessionID == "S1")
    #expect(try fixture.owner.agents(state: .gone).isEmpty)
    #expect(try fixture.events().last == ["agent.resumed", "app", agentID])
    // The resumed record lives on by the usual rules.
    #expect(fixture.state.closeSurface(id: pane, confirmation: .skip))
    #expect(try fixture.owner.agents(state: .gone).first?.goneReason == .paneClosed)
  }

  /// The pane hosts the agent of the record only when it reports the session of the record, and
  /// the record becomes live with the actor of the call, after the call left the router.
  @Test func aResumeWaitsForTheSessionOfTheRecordAndASecondResumeIsRefused() async throws {
    let fixture = try RecordFixture()
    let (agentID, _) = try fixture.goneRecord()
    let clock = TestClock()
    let handler = fixture.resumeHandler(profile: fixture.profile(), clock: clock)
    let task = Task {
      await CoordinationStore.$actor.withValue("cli:42") {
        await handler.handle(envelope: RecordFixture.resume(agentID))
      }
    }
    await waitUntil { fixture.launchedPanes.count == 1 }
    let pane = try #require(fixture.launchedPanes.first)
    #expect(fixture.manager.agentRecords.resumeProgress(agentID: agentID) == .waiting(surfaceID: pane))

    let second = await handler.handle(envelope: RecordFixture.resume(agentID))
    #expect(second.error?.code == CLIErrorCode.agentResumeRefused)
    #expect(try second.error?.details?.decode(as: AgentsResumeErrorDetails.self).reason == "resuming")
    #expect(fixture.launchedPanes.count == 1)

    // An idle screen without the session, or another session, is no proof.
    fixture.state.onAgentEntryChanged?(try fixture.entry(pane, agent: .claude, session: "S2", .exact))
    fixture.state.onAgentEntryChanged?(try fixture.entry(pane, agent: .claude, session: "S1", .high))
    #expect(fixture.manager.agentRecords.resumeProgress(agentID: agentID) == .waiting(surfaceID: pane))
    fixture.manager.agentRecords.hookReported(sessionID: "S1", surfaceID: pane)

    let response = try #require(await advance(clock, by: .milliseconds(200), until: task))
    #expect(response.ok)
    #expect(try fixture.owner.agents(state: .live).first?.lastPane == pane.uuidString)
    #expect(try fixture.events().last == ["agent.resumed", "cli:42", agentID])
  }

  @Test func aResumeThatTimesOutOrWhoseAgentExitsLeavesTheRecordGoneAndThePaneOpen() async throws {
    let fixture = try RecordFixture()
    let (agentID, _) = try fixture.goneRecord()
    let handler = fixture.resumeHandler(profile: fixture.profile(), clock: YieldingClock())

    let timedOut = await handler.handle(envelope: RecordFixture.resume(agentID, timeout: 1))
    #expect(timedOut.error?.code == CLIErrorCode.agentResumeFailed)
    let first = try #require(fixture.launchedPanes.first)
    let details = try #require(try timedOut.error?.details?.decode(as: AgentsResumeErrorDetails.self))
    #expect(details.cause == "timeout" && details.pane?.id == first.uuidString)
    #expect(fixture.state.surfaceView(for: first) != nil)
    #expect(!fixture.manager.agentRecords.isResuming(agentID))
    // A late session in that pane does not take the record back.
    fixture.state.onAgentEntryChanged?(try fixture.entry(first, agent: .claude, session: "S1", .exact))
    #expect(fixture.manager.agentRecords.agentID(surfaceID: first) == nil)

    // The agent starts and exits without the session (a missing session file).
    let exiting = fixture.resumeHandler(profile: fixture.profile(), clock: YieldingClock()) { pane in
      fixture.reportExactSession("new", in: pane)
      fixture.state.surfaceAgentStates[pane] = PaneAgentState(detectedAgent: .claude)
      fixture.state.removeAgentEntryIfNeeded(surfaceID: pane)
    }
    let exited = await exiting.handle(envelope: RecordFixture.resume(agentID))
    let second = try #require(fixture.launchedPanes.last)
    let exitDetails = try #require(try exited.error?.details?.decode(as: AgentsResumeErrorDetails.self))
    #expect(exited.error?.code == CLIErrorCode.agentResumeFailed)
    #expect(exitDetails.cause == "agent-exit" && exitDetails.pane?.id == second.uuidString)
    #expect(try fixture.owner.agents(state: .live).isEmpty)
    #expect(try fixture.owner.agents(state: .gone).first?.id == agentID)
    #expect(try fixture.events().filter { $0[0] == "agent.resumed" }.isEmpty)
  }

  @Test func eachRefusalOpensNoPane() async throws {
    let fixture = try RecordFixture()
    func refusal(_ handler: AgentResumeCommandHandler, _ agentID: String) async throws -> String? {
      let response = await handler.handle(envelope: RecordFixture.resume(agentID))
      #expect(response.error?.code == CLIErrorCode.agentResumeRefused)
      return try response.error?.details?.decode(as: AgentsResumeErrorDetails.self).reason
    }
    let profile = fixture.profile()
    let (agentID, _) = try fixture.goneRecord()
    #expect(try await refusal(fixture.resumeHandler(profile: nil), agentID) == "profile-deleted")
    var codex = profile
    codex.runtime = .codex
    #expect(try await refusal(fixture.resumeHandler(profile: codex), agentID) == "runtime-changed")
    #expect(
      try await refusal(fixture.resumeHandler(profile: profile, worktree: .missing), agentID) == "worktree-missing")
    #expect(
      try await refusal(fixture.resumeHandler(profile: profile, worktree: .changed), agentID) == "worktree-changed")

    let (unknownSession, _) = try fixture.goneRecord(session: nil)
    #expect(try await refusal(fixture.resumeHandler(profile: profile), unknownSession) == "session-unknown")

    // The agent of a live record still runs.
    let livePane = try fixture.launch()
    let liveID = try #require(fixture.manager.agentRecords.agentID(surfaceID: livePane))
    fixture.state.onAgentEntryChanged?(try fixture.entry(livePane, agent: .claude, session: "S1", .exact))
    fixture.state.surfaceAgentStates[livePane] = PaneAgentState(detectedAgent: .claude)
    #expect(try await refusal(fixture.resumeHandler(profile: profile), liveID) == "live")

    // The last pane stays and hosts an agent again; with only a shell it does not refuse.
    let (endedID, endedPane) = try fixture.endedRecord()
    fixture.state.surfaceAgentStates[endedPane] = PaneAgentState(detectedAgent: .codex)
    #expect(try await refusal(fixture.resumeHandler(profile: profile), endedID) == "pane-live")
    #expect(fixture.launchedPanes.isEmpty)
    fixture.state.surfaceAgentStates[endedPane] = PaneAgentState()
    let shell = fixture.resumeHandler(profile: profile, clock: YieldingClock())
    #expect(
      await shell.handle(envelope: RecordFixture.resume(endedID, timeout: 1)).error?.code
        == CLIErrorCode.agentResumeFailed)
    #expect(fixture.launchedPanes.count == 1)

    let missing = await fixture.resumeHandler(profile: profile).handle(envelope: RecordFixture.resume("nope"))
    #expect(missing.error?.code == CLIErrorCode.agentNotFound)
  }

  @Test func aRuntimeWithoutAResumeFormAndASecondInstanceAreRefused() async throws {
    let fixture = try RecordFixture()
    let record = AgentRecord(
      id: "pi-agent", created: Date(), changed: Date(), state: .live, profileID: fixture.profileID.uuidString,
      runtime: "pi", sessionID: "S1",
      worktree: .init(id: "/tmp/repo/records", path: "/tmp/repo/records", root: "/tmp/repo", branch: "records"),
      lastPane: UUID().uuidString)
    try fixture.owner.startAgent(record)
    try fixture.owner.retireAgent(id: "pi-agent", reason: .agentExit)
    let unsupported = await fixture.resumeHandler(profile: fixture.profile()).handle(
      envelope: RecordFixture.resume("pi-agent"))
    #expect(unsupported.error?.code == CLIErrorCode.agentResumeUnsupported)
    #expect(unsupported.command == "agents.resume")

    let secondInstance = AgentResumeCommandHandler(
      records: AgentRecordBook(store: nil), paneHostsAgent: { _ in nil }, profile: { _ in nil },
      worktree: { _ in .missing }, launch: { _, _, _ in .failure(.createFailed("unused")) }, paneHandle: { _ in nil })
    let response = await secondInstance.handle(envelope: RecordFixture.resume("pi-agent"))
    #expect(response.error?.code == CLIErrorCode.agentsFailed)
  }

  /// The agent ended before the detector first saw it: the record ends as `agent-exit` first.
  @Test func aLiveRecordWithoutAnAgentEndsAndTheResumeGoesOn() async throws {
    let fixture = try RecordFixture()
    let pane = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: pane))
    fixture.manager.agentRecords.hookReported(sessionID: "S1", surfaceID: pane)
    let handler = fixture.resumeHandler(profile: fixture.profile()) { newPane in
      fixture.reportExactSession("S1", in: newPane)
    }

    let response = await handler.handle(envelope: RecordFixture.resume(agentID))

    #expect(response.ok)
    let newPane = try #require(fixture.launchedPanes.first)
    #expect(fixture.manager.agentRecords.agentIDsBySurfaceID == [newPane: agentID])
    #expect(
      try fixture.events() == [
        ["agent.started", "app", agentID], ["agent.session", "app", agentID],
        ["agent.gone", "app.agent-gone", agentID],
        ["agent.resumed", "app", agentID],
      ])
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

  // MARK: Resume

  private(set) var launchedPanes: [UUID] = []
  private(set) var launchedPlans: [AgentProfileLaunchPlan] = []

  static func resume(_ agentID: String, timeout: Int = AgentsResumeInput.defaultTimeoutSeconds) -> CommandEnvelope {
    CommandEnvelope(output: .json, command: .agentsResume(AgentsResumeInput(agentID: agentID, timeoutSeconds: timeout)))
  }

  func profile(model: String? = nil) -> AgentProfile {
    AgentProfile(id: profileID, name: "Reviewer", runtime: .claude, model: model)
  }

  func reportExactSession(_ session: String, in pane: UUID) {
    guard let entry = try? self.entry(pane, agent: .claude, session: session, .exact) else { return }
    state.onAgentEntryChanged?(entry)
  }

  /// A record whose pane closed after the detector saw its session.
  func goneRecord(session: String? = "S1") throws -> (agentID: String, pane: UUID) {
    let pane = try launch()
    let agentID = try #require(manager.agentRecords.agentID(surfaceID: pane))
    if let session { state.onAgentEntryChanged?(try entry(pane, agent: .claude, session: session, .exact)) }
    #expect(state.closeSurface(id: pane, confirmation: .skip))
    return (agentID, pane)
  }

  /// A record whose agent ended while its pane stays, with only a shell.
  func endedRecord() throws -> (agentID: String, pane: UUID) {
    let pane = try launch()
    let agentID = try #require(manager.agentRecords.agentID(surfaceID: pane))
    state.onAgentEntryChanged?(try entry(pane, agent: .claude, session: "S1", .exact))
    state.surfaceAgentStates[pane] = PaneAgentState(detectedAgent: .claude)
    state.removeAgentEntryIfNeeded(surfaceID: pane)
    return (agentID, pane)
  }

  /// The handler with the launch boundary of the app: the resume plan of the Profile, launched
  /// through `launchPreparedAgentProfile`. `launched` stands in for the detector of the new pane.
  func resumeHandler(
    profile: AgentProfile?,
    worktree check: AgentResumeCommandHandler.WorktreeCheck = .ready(RecordFixture.worktree),
    clock: any Clock<Duration> = YieldingClock(),
    launched: @escaping @MainActor (UUID) -> Void = { _ in }
  ) -> AgentResumeCommandHandler {
    AgentResumeCommandHandler(
      records: manager.agentRecords,
      paneHostsAgent: { [manager] in manager.paneHostsAgent($0) },
      profile: { id in profile?.id.uuidString == id ? profile : nil },
      worktree: { _ in check },
      launch: { [self] profile, worktree, resume in
        let plan: AgentProfileLaunchPlan
        do {
          plan = try AgentProfileLaunchPlanner.plan(
            for: profile, intent: .resume(sessionID: resume.sessionID), homeBaseDirectory: root)
        } catch {
          return .failure(.createFailed("The resume could not be planned."))
        }
        launchedPlans.append(plan)
        switch manager.launchPreparedAgentProfile(Self.prepared(plan), in: worktree, resuming: resume.agentID) {
        case .success(let surface):
          launchedPanes.append(surface.surfaceID)
          launched(surface.surfaceID)
          return .success(surface.surfaceID)
        case .failure:
          return .failure(.createFailed("The resume could not open a pane."))
        }
      },
      paneHandle: { [state] in state.paneHandle(for: $0) },
      clock: clock)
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
