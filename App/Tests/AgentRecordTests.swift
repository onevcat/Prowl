import Clocks
import ConcurrencyExtras
import DependenciesTestSupport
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

  /// The row of a coordinator goes away with its pane, also when the agent ended first.
  @Test func aPaneOfACoordinatorThatClosesAfterItsAgentIsSaved() throws {
    let fixture = try RecordFixture()
    let pane = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: pane))
    let request = NewMissionRequest(text: "Fix it", profileID: fixture.profileID.uuidString)
    try fixture.owner.bindCoordinator(fixture.owner.registerCoordinator(request).id, agentID: agentID)
    fixture.endAgent(in: pane)
    #expect(try fixture.owner.agent(id: agentID)?.goneReason == .agentExit)
    #expect(fixture.state.closeSurface(id: pane, confirmation: .skip))
    #expect(try fixture.owner.agent(id: agentID)?.goneReason == .paneClosed)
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

  /// For example a command that is not installed: no probe ever sees an agent.
  @Test func aLaunchThatEndsBeforeAProbeSeesItEndsTheRecord() throws {
    let fixture = try RecordFixture()
    let surfaceID = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: surfaceID))
    #expect(fixture.state.surfaceAgentStates[surfaceID]?.detectedAgent == nil)
    fixture.state.handleCommandFinished(exitCode: 127, durationNs: 1_000_000, surfaceId: surfaceID)
    #expect(fixture.manager.agentRecords.agentID(surfaceID: surfaceID) == nil)
    #expect(try fixture.owner.agents(state: .gone).map(\.goneReason) == [.agentExit])
    // The next command in this pane is one of the person.
    fixture.state.handleCommandFinished(exitCode: 0, durationNs: 1_000_000, surfaceId: surfaceID)
    #expect(try fixture.events().filter { $0[0] == "agent.gone" } == [["agent.gone", "app.agent-gone", agentID]])
  }

  /// A prompt that returns below a running agent is not the end of the launch.
  @Test func aLaunchThatAProbeSeesEndsOnlyWithItsProcess() async throws {
    let fixture = try RecordFixture()
    let surfaceID = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: surfaceID))
    let surface = try #require(fixture.state.surfaceView(for: surfaceID))
    let tabID = try #require(fixture.state.tabID(containing: surfaceID))
    let pid = getpid()
    var job: ForegroundJob? = ForegroundJob(
      processGroupID: pid,
      processes: [
        ForegroundProcess(pid: pid, parentProcessID: getppid(), name: "claude", argv0: "claude", cmdline: "claude")
      ])
    fixture.state.agentProcessProbeForTesting = { _, _, _ in job }
    // The test makes each poll itself.
    fixture.state.agentDetectionTasks[surfaceID]?.cancel()
    fixture.state.agentDetectionTasks[surfaceID] = Task {}
    func detect() async -> Bool {
      await fixture.state.detectAgentState(
        for: surface, tabId: tabID, resolveSession: { _, _, _, _, _ in (nil, 0) }, now: Date())
    }

    #expect(await detect())
    #expect(fixture.manager.agentRecords.agentID(surfaceID: surfaceID) == agentID)
    fixture.state.handleCommandFinished(exitCode: 0, durationNs: 1_000_000, surfaceId: surfaceID)
    #expect(await detect())
    #expect(fixture.manager.agentRecords.agentID(surfaceID: surfaceID) == agentID)
    #expect(try fixture.owner.agents(state: .gone).isEmpty)

    fixture.state.handleCommandFinished(exitCode: 0, durationNs: 1_000_000, surfaceId: surfaceID)
    job = nil
    #expect(await detect() == false)
    #expect(try fixture.owner.agents(state: .gone).map(\.goneReason) == [.agentExit])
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

  @Test(arguments: [true, false])
  func unavailableStorageDisablesAgentRecords(occupied: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = occupied ? try CoordinationStore(baseDirectory: root) : nil
    if !occupied {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try Data().write(to: root.appending(path: "state"))
    }
    let fallback = AgentDispatchStore.live(baseDirectory: root)
    #expect(fallback.coordination == nil)
    #expect(fallback.isStoreOccupied == occupied)
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(), agentDispatchStore: fallback, skipsSurfaceCreationForTesting: true)
    let surfaceID = try manager.launchPreparedAgentProfile(
      RecordFixture.prepared(RecordFixture.plan(UUID())), in: RecordFixture.worktree
    ).get().surfaceID

    #expect(!manager.agentRecords.isDurable)
    #expect(manager.agentRecords.agentID(surfaceID: surfaceID) == nil)
    #expect(try manager.agentRecords.goneRecords() == nil)
    if let owner { #expect(try owner.agents(state: .live).isEmpty) }
    let handler = AgentsCommandHandler(
      snapshotProvider: { throw CoordinationStore.Failure.database },
      goneProvider: { caller in
        try manager.agentRecords.goneRecords(caller: caller).map { .init(records: $0, profileNamesByID: [:]) }
      })
    let response = await handler.handle(
      envelope: CommandEnvelope(output: .json, command: .agents(AgentsInput(gone: true))))
    #expect(response.error?.code == CLIErrorCode.agentsFailed)
    #expect(response.command == "agents")
    let unavailable = "Coordination storage is unavailable in this instance."
    #expect(response.error?.message == unavailable)

    let resume = AgentResumeCommandHandler(
      records: manager.agentRecords, paneHostsAgent: { _ in nil }, profile: { _ in nil },
      worktree: { _ in .missing }, launch: { _, _, _ in .failure(.createFailed("unused")) }, paneHandle: { _ in nil })
    let result = await resume.handle(envelope: RecordFixture.resume("pi-agent"))
    #expect(result.error?.code == CLIErrorCode.agentsFailed)
    #expect(result.error?.message == unavailable)
  }

  // MARK: - Resume

  /// The old process can outlive its closed pane for a few seconds (Codex shuts down gracefully):
  /// the resume opens its pane only when that process exits, within the budget of `--timeout`.
  @Test func aResumeWaitsForTheOldProcessOfTheAgentToExit() async throws {
    let fixture = try RecordFixture()
    let (agentID, _) = try fixture.goneRecord()
    let checks = LockIsolated(0)
    let checksAtLaunch = LockIsolated<Int?>(nil)
    let handler = fixture.resumeHandler(
      profile: fixture.profile(),
      launched: { pane in
        checksAtLaunch.setValue(checks.value)
        fixture.reportExactSession("S1", in: pane)
      },
      agentProcessRuns: { id in
        #expect(id == agentID)
        checks.withValue { $0 += 1 }
        return checks.value <= 3
      })

    let response = await handler.handle(envelope: RecordFixture.resume(agentID))

    #expect(response.ok)
    #expect(checksAtLaunch.value == 4 && fixture.launchedPanes.count == 1)

    // The wait counts against the same budget as the confirmation: a process that exits just at
    // the end of a 1 s budget leaves no time for a new pane, so none opens.
    let (lateID, _) = try fixture.goneRecord()
    let sleeps = LockIsolated(0)
    let lateChecks = LockIsolated(0)
    let late = fixture.resumeHandler(
      profile: fixture.profile(), clock: CountingClock(sleeps: sleeps),
      agentProcessRuns: { _ in
        lateChecks.withValue { $0 += 1 }
        return lateChecks.value <= 5
      })
    let timedOut = await late.handle(envelope: RecordFixture.resume(lateID, timeout: 1))
    #expect(try timedOut.error?.details?.decode(as: AgentsResumeErrorDetails.self).reason == "live")
    #expect(sleeps.value == 4 && fixture.launchedPanes.count == 1)
  }

  @Test(.dependencies, arguments: [false, true])
  func resumeWaitsForLayoutBeforeOpeningThePane(repositoriesLoaded: Bool) async throws {
    let fixture = try RecordFixture()
    let (agentID, _) = try fixture.goneRecord()
    let sleeps = LockIsolated(0)
    fixture.layoutReady = {
      var state = AppFeature.State()
      state.repositories.isInitialLoadComplete = repositoriesLoaded || sleeps.value >= 2
      state.isRestoringLaunchLayout = repositoriesLoaded && sleeps.value < 2
      return state.isLaunchLayoutReady
    }
    let handler = fixture.resumeHandler(
      profile: fixture.profile(), clock: CountingClock(sleeps: sleeps),
      launched: { pane in
        #expect(sleeps.value == 2)
        fixture.reportExactSession("S1", in: pane)
      })
    #expect(await handler.handle(envelope: RecordFixture.resume(agentID)).ok)
    #expect(fixture.launchedPanes.count == 1)
  }

  @Test func aLayoutTimeoutLeavesTheAgentAvailableForRetry() async throws {
    let fixture = try RecordFixture()
    let (agentID, _) = try fixture.goneRecord()
    fixture.layoutReady = { false }
    let handler = fixture.resumeHandler(profile: fixture.profile())
    let response = await handler.handle(envelope: RecordFixture.resume(agentID, timeout: 1))
    #expect(response.error?.code == CLIErrorCode.timeout)
    #expect(response.error?.message.contains("retry") == true)
    #expect(fixture.launchedPanes.isEmpty)
    #expect(try fixture.owner.agent(id: agentID)?.state == .gone)
    #expect(!fixture.manager.agentRecords.isResuming(agentID))
  }

  /// The user can change the Profile, the worktree, or the closed pane while the resume waits.
  @Test func aResumeChecksItsTargetAgainAfterTheWait() async throws {
    enum Change: CaseIterable { case model, profileDeleted, runtime, branch, undoneClose }
    for change in Change.allCases {
      let fixture = try RecordFixture()
      let (agentID, oldPane) = try fixture.goneRecord()
      let isChanged = LockIsolated(false)
      let handler = fixture.resumeHandler(
        currentProfile: {
          guard isChanged.value else { return fixture.profile() }
          switch change {
          case .model: return fixture.profile(model: "claude-haiku-5-5")
          case .profileDeleted: return nil
          case .runtime: return AgentProfile(id: fixture.profileID, name: "Reviewer", runtime: .codex)
          case .branch, .undoneClose: return fixture.profile()
          }
        },
        worktree: { isChanged.value && change == .branch ? .changed : .ready(RecordFixture.worktree) },
        paneHostsAgent: { $0 == oldPane && isChanged.value && change == .undoneClose },
        launched: { fixture.reportExactSession("S1", in: $0) },
        agentProcessRuns: { _ in
          guard !isChanged.value else { return false }
          isChanged.setValue(true)
          return true
        })

      let response = await handler.handle(envelope: RecordFixture.resume(agentID))

      let reason = try response.error?.details?.decode(as: AgentsResumeErrorDetails.self).reason
      switch change {
      case .model:
        #expect(response.ok)
        #expect(
          fixture.launchedPlans.map(\.invocation.arguments) == [["--model", "claude-haiku-5-5", "--resume", "S1"]])
      case .profileDeleted: #expect(reason == "profile-deleted")
      case .runtime: #expect(reason == "runtime-changed")
      case .branch: #expect(reason == "worktree-changed")
      case .undoneClose: #expect(reason == "pane-live")
      }
      #expect(fixture.launchedPanes.count == (change == .model ? 1 : 0))
      #expect(!fixture.manager.agentRecords.isResuming(agentID))
    }
  }

  /// The pane hosts the agent, and the agent ends before the command reads that: the resume failed.
  @Test(arguments: [false, true])
  func anAgentThatEndsRightAfterItsSessionReportFailsTheResume(closesPane: Bool) async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let pane = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: pane))
    fixture.reportExactSession("S1", in: pane)
    let task = try fixture.dispatch("review", to: pane)
    #expect(fixture.state.closeSurface(id: pane, confirmation: .skip))
    await RecordFixture.settle(clock)
    let handler = fixture.resumeHandler(
      profile: fixture.profile(),
      launched: { newPane in
        fixture.reportExactSession("S1", in: newPane)
        #expect(fixture.manager.agentRecords.resumeProgress(agentID: agentID) == .hosted(surfaceID: newPane))
        if closesPane {
          #expect(fixture.state.closeSurface(id: newPane, confirmation: .skip))
        } else {
          fixture.endAgent(in: newPane)
        }
      })

    let response = await handler.handle(envelope: RecordFixture.resume(agentID))

    #expect(response.error?.code == CLIErrorCode.agentResumeFailed)
    let cause = try response.error?.details?.decode(as: AgentsResumeErrorDetails.self).cause
    #expect(response.error?.message.contains("Its record is gone") == false)
    #expect(cause == (closesPane ? "pane-closed" : "agent-exit"))
    #expect(try fixture.owner.agent(id: agentID)?.state == .gone)
    #expect(try fixture.owner.dispatch(id: task)?.record.state == .interrupted)
    #expect(try !fixture.dispatchEvents(task).contains { $0[0] == "dispatch.resumed" })
  }

  @Test func aResumeWhoseOldProcessDoesNotExitIsRefusedAsLiveAndOpensNoPane() async throws {
    let fixture = try RecordFixture()
    let (agentID, _) = try fixture.goneRecord()
    let handler = fixture.resumeHandler(
      profile: fixture.profile(), clock: YieldingClock(), agentProcessRuns: { _ in true })

    let response = await handler.handle(envelope: RecordFixture.resume(agentID, timeout: 1))

    #expect(response.error?.code == CLIErrorCode.agentResumeRefused)
    #expect(try response.error?.details?.decode(as: AgentsResumeErrorDetails.self).reason == "live")
    #expect(fixture.launchedPanes.isEmpty && !fixture.manager.agentRecords.isResuming(agentID))
    #expect(try fixture.owner.agent(id: agentID)?.state == .gone)
  }

  @Test(arguments: [false, true])
  func resumeKeepsTheLaunchEvenWhenOnlyTheHookKnowsTheSession(hookFirst: Bool) async throws {
    let fixture = try RecordFixture()
    let (id, _) = try fixture.goneRecord()
    let book = fixture.manager.agentRecords
    let handler = fixture.resumeHandler(profile: fixture.profile()) { pane in
      fixture.state.surfaceAgentStates[pane] = PaneAgentState(detectedAgent: .claude, launchProcess: .local(getpid()))
      let entry = try? fixture.entry(pane, agent: .claude, session: "S1", .high)
      if hookFirst { book.hookReported(sessionID: "S1", surfaceID: pane) }
      if let entry { fixture.state.onAgentEntryChanged?(entry) }
      if !hookFirst { book.hookReported(sessionID: "S1", surfaceID: pane) }
    }
    let response = await handler.handle(envelope: RecordFixture.resume(id))
    try #require(response.ok)
    let pane = try #require(fixture.launchedPanes.first)
    fixture.endAgent(in: pane)
    #expect(fixture.owner.inboxOwner(at: pane) == nil)
    #expect(book.agentProcessRuns(agentID: id))
    #expect(try book.goneRecords()?.isEmpty == true)
    let again = await handler.handle(envelope: RecordFixture.resume(id, timeout: 1))
    #expect(try again.error?.details?.decode(as: AgentsResumeErrorDetails.self).reason == "live")
    #expect(fixture.launchedPanes == [pane])
  }

  @Test func onlyTheCallingProcessCanQueryAndResumeFromTheOldPane() async throws {
    let fixture = try RecordFixture()
    let (id, pane) = try fixture.endedRecord()
    let book = fixture.manager.agentRecords
    let pid = getpid()
    let start = try #require(ProcessDetection.processStartDate(pid: pid))
    let peer = CallerProcessIdentity(processID: pid, startedAt: start)
    let context = CLICommandContext(callerProcessID: pid, callerProcessAncestry: [peer])
    let cli = ForegroundProcess(pid: pid, name: "prowl", argv0: nil, cmdline: nil)
    let job = ForegroundJob(processGroupID: pid, processes: [cli])
    let caller = try #require(context.callerGeneration)
    #expect(!job.containsOnly(LocalProcessGeneration(pid: pid, startedAt: .distantPast)))
    let other = ForegroundProcess(pid: pid + 1, name: "cat", argv0: nil, cmdline: nil)
    #expect(!ForegroundJob(processGroupID: pid, processes: [cli, other]).containsOnly(caller))
    #expect(CLICommandContext(callerProcessID: pid).callerGeneration == nil)
    #expect(CLICommandContext(callerProcessID: pid + 1, callerProcessAncestry: [peer]).callerGeneration == nil)
    book.hasForegroundJob = { surface, caller in
      surface == pane && caller.map(job.containsOnly) != true
    }
    let list = AgentsCommandHandler(
      snapshotProvider: { throw CoordinationStore.Failure.database },
      goneProvider: { caller in
        try book.goneRecords(caller: caller).map { .init(records: $0, profileNamesByID: [:]) }
      })
    let query = CommandEnvelope(output: .json, command: .agents(AgentsInput(gone: true)))
    let outside = await list.handle(envelope: query)
    #expect(try outside.data?.decode(as: AgentsGonePayload.self).count == 0)
    let inside = await list.handle(envelope: query, context: context)
    #expect(try inside.data?.decode(as: AgentsGonePayload.self).gone.first?.agentID == id)
    let handler = fixture.resumeHandler(profile: fixture.profile()) {
      fixture.reportExactSession("S1", in: $0)
    }
    let resume = RecordFixture.resume(id)
    let denied = await handler.handle(envelope: resume)
    #expect(denied.error?.code == CLIErrorCode.agentResumeRefused)
    #expect(fixture.launchedPanes.isEmpty)
    let allowed = await handler.handle(envelope: resume, context: context)
    #expect(allowed.ok && fixture.launchedPanes.count == 1)
  }

  @Test func anUnknownLaunchWithAForegroundJobCannotBeResumed() async throws {
    let fixture = try RecordFixture()
    let (id, pane) = try fixture.endedRecord()
    let book = fixture.manager.agentRecords
    book.hasForegroundJob = { surface, _ in surface == pane }
    let handler = fixture.resumeHandler(profile: fixture.profile()) {
      fixture.reportExactSession("S1", in: $0)
    }
    let response = await handler.handle(envelope: RecordFixture.resume(id))
    let details = try #require(try response.error?.details?.decode(as: AgentsResumeErrorDetails.self))
    #expect(details.reason == "live")
    #expect(details.pid == nil)
    #expect(try book.goneRecords()?.isEmpty == true)
    #expect(fixture.launchedPanes.isEmpty)
    book.hasForegroundJob = { _, _ in false }
    #expect(try book.goneRecords()?.first?.id == id)
    let retry = await handler.handle(envelope: RecordFixture.resume(id))
    #expect(retry.ok)
  }

  @Test func aStoppedProcessIsSeparateFromTheNextLaunchInItsPane() throws {
    let fixture = try RecordFixture()
    let book = fixture.manager.agentRecords
    let pane = try fixture.launch()
    let original = try #require(book.agentID(surfaceID: pane))
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["30"]
    try child.run()
    let pid = child.processIdentifier
    defer {
      if child.isRunning {
        kill(pid, SIGCONT)
        child.terminate()
        child.waitUntilExit()
      }
    }
    book.noteProcesses([.local(pid)], surfaceID: pane)
    book.agentEnded(pane)
    #expect(try book.suspendedRecords().isEmpty)
    try #require(kill(pid, SIGSTOP) == 0)
    var status: Int32 = 0
    try #require(waitpid(pid, &status, WUNTRACED) == pid)
    book.launched(RecordFixture.plan(fixture.profileID), surfaceID: pane, in: RecordFixture.worktree)
    let replacement = try #require(book.agentID(surfaceID: pane))
    #expect(original != replacement)
    let suspended = try book.suspendedRecords()
    #expect(suspended.map { $0.record.id } == [original])
    #expect(suspended.first?.pid == pid)
    #expect(try book.goneRecords()?.isEmpty == true)
    #expect(book.agentIDsBySurfaceID[pane] == replacement)
    try #require(kill(pid, SIGCONT) == 0)
    child.terminate()
    child.waitUntilExit()
    #expect(try book.suspendedRecords().isEmpty)
    #expect(try book.goneRecords()?.map(\.id) == [original])
  }

  /// The record keeps the last local process of its agent, by pid and start time, after its pane closes.
  @Test func aGoneRecordRemembersTheLastLocalProcessOfItsAgent() async throws {
    let fixture = try RecordFixture()
    let pane = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: pane))
    // This test process stands in for an agent that still runs after its pane closed.
    fixture.state.surfaceAgentStates[pane] = PaneAgentState(detectedAgent: .claude, launchProcess: .local(getpid()))
    fixture.reportExactSession("S1", in: pane)
    #expect(!fixture.manager.agentRecords.agentProcessRuns(agentID: agentID))
    #expect(fixture.state.closeSurface(id: pane, confirmation: .skip))
    #expect(fixture.manager.agentRecords.agentProcessRuns(agentID: agentID))

    let handler = fixture.resumeHandler(profile: fixture.profile(), clock: YieldingClock())
    let response = await handler.handle(envelope: RecordFixture.resume(agentID, timeout: 1))
    #expect(try response.error?.details?.decode(as: AgentsResumeErrorDetails.self).reason == "live")
    #expect(fixture.launchedPanes.isEmpty)

    #expect(try response.error?.details?.decode(as: AgentsResumeErrorDetails.self).pid == getpid())
    #expect(response.error?.message.contains("PID \(getpid())") == true)
    #expect(response.error?.message.contains("prowl agents resume \(agentID)") == true)

    // A pid whose start time differs from the one Prowl saw is another process: the pid was reused.
    let book = AgentRecordBook(store: fixture.owner, processStartDate: { _ in Date(timeIntervalSince1970: 1) })
    let surface = UUID()
    book.launched(RecordFixture.plan(fixture.profileID), surfaceID: surface, in: RecordFixture.worktree)
    let reusedID = try #require(book.agentID(surfaceID: surface))
    book.noteProcesses([.local(getpid())], surfaceID: surface)
    book.agentEnded(surface)
    #expect(!book.agentProcessRuns(agentID: reusedID))
  }

  @Test(arguments: [true, false])
  func resumedInboxWaitsForBothSessionAndRoster(hookFirst: Bool) async throws {
    let fixture = try RecordFixture()
    let (id, _) = try fixture.goneRecord()
    let queue = fixture.manager.heldMessages
    for key in ["queued", "delivered", "read", "silent"] {
      let item = InboxItem(id: key, kind: .message, sender: "peer", wake: key != "silent")
      try fixture.owner.enqueueInbox(item, for: id, body: key)
    }
    try fixture.owner.markInboxDelivered(id: "delivered", for: id)
    _ = try fixture.owner.readInbox(id: "read", for: id)
    let handler = fixture.resumeHandler(profile: fixture.profile()) { pane in
      if !hookFirst { fixture.reportExactSession("S1", in: pane) }
      fixture.manager.agentRecords.hookReported(sessionID: "S1", surfaceID: pane)
      #expect(queue.messages(for: pane.uuidString).isEmpty)
    }
    let response = await handler.handle(envelope: RecordFixture.resume(id))
    try #require(response.ok)
    let pane = try #require(fixture.launchedPanes.first)
    if hookFirst {
      #expect(queue.messages(for: pane.uuidString).isEmpty)
      let entry = try fixture.entry(pane, agent: .claude, session: "S1", .exact, state: .idle)
      fixture.state.onAgentEntryChanged?(entry)
    }
    fixture.reportExactSession("S1", in: pane)
    #expect(fixture.owner.inboxOwner(at: pane) == id)
    let pending = queue.messages(for: pane.uuidString)
    #expect(pending.count == 1)
    #expect(pending.first?.recovery?.inbox.map(\.id) == ["queued", "delivered"])
    let lines = LockIsolated<[String]>([])
    queue.attempt = { message in
      let text = message.text
      lines.withValue { $0.append(text) }
      return .delivered
    }
    await queue.flush(pane.uuidString)
    #expect(lines.value == [InboxPointer.line(["queued", "delivered", "silent"])])
    let sent = [["agent.redelivered", "app", id]]
    #expect(try fixture.events(kinds: "agent.redelivered") == sent)
    // A regular unread reminder after the first turn is not a second recovery.
    queue.targetChanged(pane.uuidString, state: .working)
    queue.targetChanged(pane.uuidString, state: .idle)
    await queue.flush(pane.uuidString)
    #expect(lines.value.last == InboxPointer.line(["queued"]))
    #expect(try fixture.events(kinds: "agent.redelivered") == sent)
    #expect(try fixture.events(kinds: "inbox.delivered").count == 3)
    #expect(try fixture.events(kinds: "inbox.read").count == 1)
  }

  @Test func droppedResumeDoesNotFollowAReplacementIntoTheSamePane() async throws {
    let fixture = try RecordFixture()
    let (id, _) = try fixture.goneRecord()
    try fixture.owner.enqueueInbox(.init(id: "q", kind: .message, sender: "peer", wake: true), for: id, body: "q")
    let handler = fixture.resumeHandler(profile: fixture.profile()) { pane in
      fixture.manager.agentRecords.hookReported(sessionID: "S1", surfaceID: pane)
    }
    let response = await handler.handle(envelope: RecordFixture.resume(id))
    try #require(response.ok)
    let pane = try #require(fixture.launchedPanes.first)
    fixture.endAgent(in: pane)
    fixture.reportExactSession("other", in: pane)
    #expect(fixture.owner.inboxOwner(at: pane) == nil)
    #expect(fixture.manager.heldMessages.messages(for: pane.uuidString).isEmpty)
    #expect(try fixture.owner.unreadInbox(for: id).map(\.id) == ["q"])
    #expect(try fixture.events(kinds: "agent.redelivery_dropped").map(\.[2]) == [id])
  }

  @Test func unconfirmedInboxRecoveryStaysUnreadAndRecordsOneDropPerBatch() async throws {
    let fixture = try RecordFixture()
    let (id, _) = try fixture.goneRecord()
    for key in ["one", "two"] {
      try fixture.owner.enqueueInbox(.init(id: key, kind: .message, sender: "peer", wake: true), for: id, body: key)
    }
    let handler = fixture.resumeHandler(profile: fixture.profile()) { pane in
      fixture.manager.agentRecords.hookReported(sessionID: "S1", surfaceID: pane)
    }
    try #require(await handler.handle(envelope: RecordFixture.resume(id)).ok)
    let pane = try #require(fixture.launchedPanes.first)
    let queue = fixture.manager.heldMessages
    let attempts = LockIsolated(0)
    queue.attempt = { _ in
      attempts.withValue { $0 += 1 }
      return .discard(cause: HeldMessageQueue.unconfirmedCause)
    }
    fixture.reportExactSession("S1", in: pane)
    await queue.flushAll()
    await queue.flushAll()
    #expect(attempts.value == 1)
    #expect(try fixture.owner.unreadInbox(for: id).map(\.id) == ["one", "two"])
    #expect(try fixture.events(kinds: "agent.redelivered").isEmpty)
    #expect(
      try fixture.events(kinds: "agent.redelivery_dropped") == [
        ["agent.redelivery_dropped", HeldMessageQueue.unconfirmedCause, id]
      ])
  }

  @Test(arguments: ["submit", "overflow", "unconfirmed", "exit"])
  func resumedTaskWaitsForSubmission(outcome: String) async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let id = try #require(fixture.manager.agentRecords.agentID(surfaceID: worker))
    fixture.reportExactSession("S1", in: worker)
    let task = try CoordinationStore.$actor.withValue("pane:" + giver.uuidString) {
      try fixture.dispatch("review", to: worker)
    }
    fixture.endAgent(in: worker)
    await RecordFixture.settle(clock)
    let handler = fixture.resumeHandler(profile: fixture.profile()) { pane in
      fixture.manager.agentRecords.hookReported(sessionID: "S1", surfaceID: pane)
    }
    try #require(await handler.handle(envelope: RecordFixture.resume(id)).ok)
    let pane = try #require(fixture.launchedPanes.first)
    let queue = fixture.manager.heldMessages
    queue.attempt = { _ in .hold }
    #expect(try await fixture.readTask(task, from: giver).status == .queued)
    if outcome == "overflow" {
      for index in 0..<HeldMessageQueue.capacityPerTarget {
        try queue.enqueue(.init(id: "m\(index)", sender: "peer", target: pane.uuidString, text: "first"))
      }
    }
    fixture.reportExactSession("S1", in: pane)
    #expect(try await fixture.readTask(task, from: giver).status == .queued)
    #expect(try fixture.events(kinds: "agent.redelivered").isEmpty)
    if outcome == "exit" {
      fixture.endAgent(in: pane)
      await RecordFixture.settle(clock)
      #expect(fixture.dispatches.snapshot(dispatchID: task)?.record.state == .interrupted)
      return
    }
    queue.attempt = { message in
      if message.recovery?.tasks.first?.id == task && outcome == "unconfirmed" {
        return .discard(cause: HeldMessageQueue.unconfirmedCause)
      }
      return .delivered
    }
    await queue.flushAll()
    let delivered = try fixture.events(kinds: "agent.redelivered")
    if outcome == "unconfirmed" {
      #expect(delivered.isEmpty)
      try #require(fixture.dispatches.snapshot(dispatchID: task)?.record.state == .abandoned)
      #expect(await RecordFixture.wait(task, store: fixture.dispatches).error?.code == CLIErrorCode.dispatchAbandoned)
      #expect(try fixture.dispatchEvents(task).last == ["dispatch.abandoned", HeldMessageQueue.unconfirmedCause])
      #expect(
        try fixture.events(kinds: "agent.redelivery_dropped") == [
          ["agent.redelivery_dropped", HeldMessageQueue.unconfirmedCause, id]
        ])
    } else {
      #expect(delivered == [["agent.redelivered", "app", id]])
      #expect(try await fixture.readTask(task, from: giver).status == .delivered)
    }
  }

  @Test func lateRosterDoesNotRepeatANewerReturnPointer() async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let id = try #require(fixture.manager.agentRecords.agentID(surfaceID: worker))
    fixture.reportExactSession("S1", in: worker)
    let task = try CoordinationStore.$actor.withValue("pane:" + giver.uuidString) {
      try fixture.dispatch("review", to: worker)
    }
    fixture.endAgent(in: worker)
    await RecordFixture.settle(clock)
    let handler = fixture.resumeHandler(profile: fixture.profile()) { pane in
      fixture.manager.agentRecords.hookReported(sessionID: "S1", surfaceID: pane)
    }
    let response = await handler.handle(envelope: RecordFixture.resume(id))
    try #require(response.ok)
    let pane = try #require(fixture.launchedPanes.first)
    // The agent knows the task from its history. The return owns the next pointer.
    _ = try fixture.dispatches.answerTask(id: task, caller: pane, assignment: 2, outcome: .succeeded, summary: "ok")
    let request = TaskInput(action: .return, id: task, assignment: 2, submission: 1, reason: "more")
    let result = try fixture.dispatches.reviewTask(request, caller: giver, checkReturn: { _ in })
    #expect(result.snapshot.binding?.task?.assignment == 3)
    fixture.reportExactSession("S1", in: pane)
    #expect(fixture.manager.heldMessages.messages(for: pane.uuidString).isEmpty)
  }

  @Test func aFailedResumeKeepsGiverAuthorityInTheOriginalPane() async throws {
    let fixture = try RecordFixture()
    let old = try fixture.launch()
    let book = fixture.manager.agentRecords
    let id = try #require(book.agentID(surfaceID: old))
    fixture.reportExactSession("S1", in: old)
    let worker = try fixture.launch()
    fixture.dispatches.liveAgentID = { [weak book] in book?.agentID(surfaceID: $0) }
    let actor = "pane:" + old.uuidString
    let task = try CoordinationStore.$actor.withValue(actor) { try fixture.dispatch("review", to: worker) }
    fixture.endAgent(in: old)
    try fixture.execute(
      """
      CREATE TRIGGER refuse BEFORE INSERT ON events WHEN NEW.kind = 'agent.resumed'
      BEGIN SELECT RAISE(ABORT, 'failed'); END
      """)
    let handler = fixture.resumeHandler(profile: fixture.profile()) { fixture.reportExactSession("S1", in: $0) }
    let response = await handler.handle(envelope: RecordFixture.resume(id))
    #expect(response.error?.code == CLIErrorCode.agentResumeFailed)
    #expect(try fixture.owner.agent(id: id)?.state == .gone)
    #expect(try fixture.owner.dispatch(id: task)?.binding?.task?.giver == actor)
    #expect(fixture.dispatches.snapshot(dispatchID: task)?.binding?.task?.giver == actor)
    let pane = try #require(fixture.launchedPanes.first)
    #expect(fixture.owner.inboxOwner(at: pane) == nil)
  }

  @Test func aResumedGiverAloneCanDecideItsSubmission() async throws {
    let fixture = try RecordFixture()
    let old = try fixture.launch()
    let agent = try #require(fixture.manager.agentRecords.agentID(surfaceID: old))
    fixture.reportExactSession("S1", in: old)
    let worker = try fixture.launch()
    let store = fixture.dispatches
    let actor = "pane:" + old.uuidString
    store.liveAgentID = { _ in nil }
    let other = try fixture.launch()
    let legacy = try CoordinationStore.$actor.withValue(actor) { try fixture.dispatch("legacy", to: other) }
    store.liveAgentID = { [weak book = fixture.manager.agentRecords] in book?.agentID(surfaceID: $0) }
    let task = try CoordinationStore.$actor.withValue(actor) { try fixture.dispatch("review", to: worker) }
    _ = try store.answerTask(id: task, caller: worker, assignment: 1, outcome: .succeeded, summary: "ok")
    fixture.endAgent(in: old)
    let handler = fixture.resumeHandler(profile: fixture.profile()) { fixture.reportExactSession("S1", in: $0) }
    let response = await handler.handle(envelope: RecordFixture.resume(agent))
    try #require(response.ok)
    let pane = try #require(fixture.launchedPanes.first)
    fixture.reportExactSession("manual", in: old)
    let accept = TaskInput(action: .accept, id: task, assignment: 1, submission: 1)
    #expect(try fixture.owner.dispatch(id: task)?.binding?.task?.giver == "pane:" + pane.uuidString)
    #expect(try fixture.owner.dispatch(id: legacy)?.binding?.task?.giver == actor)
    #expect(throws: AgentDispatchStoreError.sourceMismatch) { try store.taskBody(id: task, caller: old) }
    #expect(throws: AgentDispatchStoreError.sourceMismatch) { try store.reviewTask(accept, caller: old) }
    #expect(try store.taskBody(id: task, caller: pane) == "review")
    #expect(try store.reviewTask(accept, caller: pane).snapshot.binding?.task?.decision == .accepted)
  }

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
          profile: .init(id: fixture.profileID.uuidString, name: "Reviewer", settings: "current"), dispatchIDs: []))
    #expect(fixture.manager.agentRecords.agentIDsBySurfaceID == [pane: agentID])
    #expect(fixture.manager.agentRecords.agentID(surfaceID: pane) == agentID)
    #expect(fixture.owner.inboxOwner(at: pane) == agentID)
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
  @Test func aResumeWaitsForTheSessionOfTheRecord() async throws {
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

  @Test func aResumeWhoseAgentExitsLeavesTheRecordGoneAndThePaneOpen() async throws {
    let fixture = try RecordFixture()
    let (agentID, _) = try fixture.goneRecord()

    // The agent starts and exits without the session (a missing session file).
    let exiting = fixture.resumeHandler(profile: fixture.profile(), clock: YieldingClock()) { pane in
      fixture.reportExactSession("new", in: pane)
      fixture.state.surfaceAgentStates[pane] = PaneAgentState(detectedAgent: .claude)
      fixture.state.removeAgentEntryIfNeeded(surfaceID: pane)
    }
    let exited = await exiting.handle(envelope: RecordFixture.resume(agentID))
    let pane = try #require(fixture.launchedPanes.last)
    let details = try #require(try exited.error?.details?.decode(as: AgentsResumeErrorDetails.self))
    #expect(exited.error?.code == CLIErrorCode.agentResumeFailed)
    #expect(details.cause == "agent-exit" && details.pane?.id == pane.uuidString)
    #expect(fixture.state.surfaceView(for: pane) != nil && !fixture.manager.agentRecords.isResuming(agentID))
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
    let live = await fixture.resumeHandler(profile: profile).handle(envelope: RecordFixture.resume(liveID))
    #expect(live.error?.code == CLIErrorCode.agentResumeRefused)
    #expect(try live.error?.details?.decode(as: AgentsResumeErrorDetails.self).reason == "live")
    #expect(live.error?.message.contains("retry") == true)

    // The last pane stays and hosts an agent again; with only a shell it does not refuse.
    let (endedID, endedPane) = try fixture.endedRecord()
    fixture.state.surfaceAgentStates[endedPane] = PaneAgentState(detectedAgent: .codex)
    let occupied = await fixture.resumeHandler(profile: profile).handle(envelope: RecordFixture.resume(endedID))
    #expect(occupied.error?.code == CLIErrorCode.agentResumeRefused)
    #expect(try occupied.error?.details?.decode(as: AgentsResumeErrorDetails.self).reason == "pane-live")
    #expect(occupied.error?.message.contains("retry") == true)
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

  @Test func theFirstCharactersOfAnIDFindItsRecordWhenTheyAreUnique() async throws {
    let fixture = try RecordFixture()
    for id in ["AB12CD34-1", "AB12EF56-2", "AB12"] {
      let record = AgentRecord(
        id: id, created: Date(), changed: Date(), state: .live, profileID: fixture.profileID.uuidString,
        runtime: "claude", sessionID: "S1",
        worktree: .init(id: "/tmp/repo/records", path: "/tmp/repo/records", root: "/tmp/repo", branch: "records"),
        lastPane: UUID().uuidString)
      try fixture.owner.startAgent(record)
      try fixture.owner.retireAgent(id: id, reason: .restart)
    }
    let book = fixture.manager.agentRecords
    #expect(try book.recordIDs(matching: "ab12c") == ["AB12CD34-1"])
    #expect(try book.recordIDs(matching: "AB12") == ["AB12"])
    #expect(try book.recordIDs(matching: "AB1") == [])
    #expect(try book.recordIDs(matching: "AB%_") == [])

    let handler = fixture.resumeHandler(profile: fixture.profile(), clock: YieldingClock())
    let resumed = await handler.handle(envelope: RecordFixture.resume("ab12e", timeout: 1))
    #expect(resumed.error?.code == CLIErrorCode.agentResumeFailed)
    #expect(fixture.launchedPanes.count == 1)
    #expect(book.isResuming("AB12EF56-2"))
  }

  @Test func anAmbiguousPrefixOpensNoPane() async throws {
    let fixture = try RecordFixture()
    for id in ["AB12CD34-1", "AB12EF56-2"] {
      let record = AgentRecord(
        id: id, created: Date(), changed: Date(), state: .live, profileID: fixture.profileID.uuidString,
        runtime: "claude", sessionID: "S1",
        worktree: .init(id: "/tmp/repo/records", path: "/tmp/repo/records", root: "/tmp/repo", branch: "records"),
        lastPane: UUID().uuidString)
      try fixture.owner.startAgent(record)
      try fixture.owner.retireAgent(id: id, reason: .restart)
    }
    let response = await fixture.resumeHandler(profile: fixture.profile()).handle(
      envelope: RecordFixture.resume("AB12"))
    #expect(response.error?.code == CLIErrorCode.targetNotUnique)
    #expect(response.error?.message.contains("AB12CD34-1, AB12EF56-2") == true)
    #expect(fixture.launchedPanes.isEmpty)
  }

  /// The CLI text of `agents --gone` tells which agents can be resumed.
  @Test func theCLIKnowsTheRuntimesWithAResumeForm() {
    let resumable = AgentProfileRuntime.allCases.filter(AgentRuntimeAdapterRegistry.canResume).map(\.rawValue)
    #expect(AgentsResumeInput.resumableRuntimes.isSuperset(of: resumable))
    #expect(AgentsResumeInput.resumableRuntimes.subtracting(resumable).isSubset(of: ["prowl-stub"]))
  }

  @Test func aMemberOfAMissionIsRefused() async throws {
    let fixture = try RecordFixture()
    let (agentID, _) = try fixture.goneRecord()
    fixture.missionMember = { $0 == agentID ? Self.member("dev", agentID: agentID) : nil }
    let handler = fixture.resumeHandler(profile: fixture.profile())
    let refused = await handler.handle(envelope: RecordFixture.resume(agentID))
    #expect(refused.error?.code == CLIErrorCode.agentResumeUnsupported)
    #expect(
      refused.error?.message.contains("The lead of the Mission can run prowl mission assign dev-1 --resume") == true)
    fixture.missionMember = { _ in Self.member("lead", agentID: agentID) }
    let lead = await handler.handle(envelope: RecordFixture.resume(agentID))
    #expect(lead.error?.message.contains("prowl mission assign lead --mission m1 --resume") == true)
    #expect(try lead.error?.details?.decode(as: AgentsResumeErrorDetails.self).reason == "mission-member")
    // The Active Agents panel shows the same sentence.
    #expect(try await handler.resume(agentID)?.message == #require(lead.error?.message))
    #expect(fixture.launchedPanes.isEmpty)
  }

  private static func member(_ seat: String, agentID: String) -> MissionMember {
    MissionMember(
      missionID: "m1", id: "x", name: seat == "lead" ? seat : seat + "-1", seat: seat, agentID: agentID,
      launchID: nil, pane: nil, state: .gone)
  }

  /// The Mission gives the worktree and the launch. The rest is the same resume.
  @Test func theMissionResumesItsMember() async throws {
    let fixture = try RecordFixture()
    let (agentID, _) = try fixture.goneRecord()
    fixture.missionMember = { _ in Self.member("dev", agentID: agentID) }
    // The record alone would refuse: the member is on a different branch now.
    let handler = fixture.resumeHandler(profile: fixture.profile(), worktree: .changed)
    var launches = 0
    let member = AgentResumeCommandHandler.MemberLaunch(
      worktree: { .ready(RecordFixture.worktree) },
      launch: { _, worktree, resume in
        launches += 1
        let plan = RecordFixture.prepared(RecordFixture.plan(fixture.profileID))
        guard
          case .success(let surface) = fixture.manager.launchPreparedAgentProfile(
            plan, in: worktree, resuming: resume.agentID)
        else { return .failure(.createFailed("No pane")) }
        fixture.reportExactSession(resume.sessionID, in: surface.surfaceID)
        return .success(surface.surfaceID)
      })
    let response = await handler.resume(.init(agentID: agentID), member: member, context: .init())
    #expect(response.error == nil && launches == 1)
    #expect(try fixture.owner.agents(state: .live).map(\.id) == [agentID])
  }

  /// Without a session to continue. The record keeps its ID, and the next session of the agent is its own.
  @Test func aNewSessionKeepsTheRecordAndItsTasks() async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let pane = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: pane))
    fixture.reportExactSession("S1", in: pane)
    let task = try fixture.dispatch("Fix it", to: pane)
    #expect(fixture.state.closeSurface(id: pane, confirmation: .skip))
    await RecordFixture.settle(clock)
    #expect(fixture.dispatches.snapshot(dispatchID: task)?.record.state == .interrupted)
    let next = try fixture.manager.launchPreparedAgentProfile(
      RecordFixture.prepared(RecordFixture.plan(fixture.profileID)), in: RecordFixture.worktree, restarting: agentID
    ).get().surfaceID
    #expect(fixture.manager.agentRecords.agentID(surfaceID: next) == agentID)
    let result = fixture.manager.continueDispatches(agentID: agentID, target: fixture.target(next))
    #expect(result.isComplete && result.moved == [task])
    let binding = try #require(fixture.dispatches.snapshot(dispatchID: task)?.binding)
    #expect(binding.surfaceID == next && binding.task?.assignment == 2)
    #expect(try fixture.sessionID() == nil)
    fixture.reportExactSession("S2", in: next)
    #expect(try fixture.sessionID() == "S2" && fixture.owner.agents(state: .live).map(\.id) == [agentID])
    // The end of the new session is an ordinary end.
    #expect(fixture.state.closeSurface(id: next, confirmation: .skip))
    #expect(try fixture.owner.agents(state: .gone).map(\.id) == [agentID])
  }

  static func makeLead(in fixture: RecordFixture, pane: UUID, agentID: String) throws {
    let folder = fixture.root.appending(path: "work", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let place = try fixture.owner.registerMission(
      .init(
        id: "m1", name: "m1",
        worktree: Worktree(name: "w", detail: "", location: .local(folder), repositoryLocation: .local(folder)),
        parent: .person, seats: [.init(name: "lead", profileID: "P")]))
    try fixture.owner.bind(#require(place.lead), to: pane, agentID: agentID)
  }

  /// The pane of a resumed member has its place before the session is confirmed.
  @Test func aMemberGetsNoTaskBeforeItsSessionIsConfirmed() throws {
    let fixture = try RecordFixture()
    let pane = try fixture.launch()
    try Self.makeLead(in: fixture, pane: pane, agentID: "resumed")
    #expect(throws: AgentDispatchStoreError.bindingMissing) {
      try fixture.manager.currentTaskBinding(fixture.target(pane))
    }
    #expect(throws: AgentDispatchStoreError.bindingMissing) {
      try fixture.manager.issueAgentDispatch(boundTo: fixture.target(pane), taskBody: "Fix it")
    }
    let other = try RecordFixture()
    let confirmed = try other.launch()
    let id = try #require(other.manager.agentRecords.agentID(surfaceID: confirmed))
    try Self.makeLead(in: other, pane: confirmed, agentID: id)
    #expect(try other.manager.currentTaskBinding(other.target(confirmed)).agentID == id)
  }

  /// Only a member of a Mission keeps a task that its session cannot continue.
  @Test(arguments: [false, true])
  func aLostTaskWithoutASessionIsKeptOnlyForAMember(isMember: Bool) async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let pane = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: pane))
    if isMember { try Self.makeLead(in: fixture, pane: pane, agentID: agentID) }
    let task = try fixture.dispatch("Fix it", to: pane)
    #expect(fixture.state.closeSurface(id: pane, confirmation: .skip))
    await RecordFixture.settle(clock)
    #expect(fixture.dispatches.snapshot(dispatchID: task)?.record.state == (isMember ? .interrupted : .gone))
  }

  @Test func aRuntimeWithoutAResumeFormIsRefused() async throws {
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
    #expect(unsupported.error?.message.contains("task move") == true)
    #expect(unsupported.command == "agents.resume")
  }

  /// The agent ended before the detector first saw it: the record ends as `agent-exit` first.
  @Test func aLiveRecordWithoutAnAgentEndsAndTheResumeGoesOn() async throws {
    let fixture = try RecordFixture()
    let pane = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: pane))
    #expect(fixture.owner.inboxOwner(at: pane) == agentID)
    fixture.manager.agentRecords.hookReported(sessionID: "S1", surfaceID: pane)
    let handler = fixture.resumeHandler(profile: fixture.profile()) { newPane in
      fixture.reportExactSession("S1", in: newPane)
    }

    let response = await handler.handle(envelope: RecordFixture.resume(agentID))

    #expect(response.ok)
    let newPane = try #require(fixture.launchedPanes.first)
    #expect(fixture.owner.inboxOwner(at: pane) == nil)
    #expect(fixture.manager.agentRecords.agentIDsBySurfaceID == [newPane: agentID])
    #expect(
      try fixture.events() == [
        ["agent.started", "app", agentID], ["agent.session", "app", agentID],
        ["agent.gone", "app.agent-gone", agentID],
        ["agent.resumed", "app", agentID],
      ])
  }

}

// MARK: - Dispatches of a record (PR 2)

extension AgentRecordTests {
  @Test func aDispatchBindsTheAgentOfItsPane() throws {
    let fixture = try RecordFixture()
    let launched = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: launched))
    let plainTab = try #require(fixture.state.createTab())
    let plain = try #require(fixture.state.focusedSurfaceId(in: plainTab))

    let owned = try fixture.dispatch("review", to: launched)
    let unowned = try fixture.dispatch("check", to: plain)

    #expect(fixture.owner.inboxOwner(at: launched) == agentID)
    #expect(try fixture.owner.dispatch(id: owned)?.binding?.agentID == agentID)
    #expect(try fixture.owner.dispatch(id: unowned)?.binding?.agentID == nil)
    #expect(fixture.dispatches.snapshot(dispatchID: owned)?.binding?.agentID == agentID)
    // The binding JSON has `agent_id` next to the task; a binding from before A6a has none.
    let binding = try #require(fixture.dispatches.snapshot(dispatchID: owned)?.binding)
    var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(binding)) as? [String: Any])
    #expect(json["agent_id"] as? String == agentID && json["task"] != nil)
    json["agent_id"] = nil
    let legacy = try JSONDecoder().decode(AgentDispatchBinding.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(legacy.agentID == nil && legacy.task == binding.task)
  }

  /// A launch that ends without a session end settles only the dispatches of its own agent, after
  /// the completion window of a close (onevclaw 18689baa).
  @Test func theEndOfALaunchSettlesOnlyItsOwnDispatches() async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let exits = try fixture.launch()
    let answers = try fixture.launch()
    let exitsID = try #require(fixture.manager.agentRecords.agentID(surfaceID: exits))
    fixture.reportExactSession("S1", in: exits)
    fixture.reportExactSession("S2", in: answers)
    let lost = try fixture.dispatch("review", to: exits)
    let answered = try fixture.dispatch("check", to: answers)
    let wait = Task { await RecordFixture.wait(lost, store: fixture.dispatches) }
    await waitUntil { fixture.dispatches.subscriberCount(dispatchID: lost) == 1 }

    fixture.endAgent(in: exits)
    fixture.endAgent(in: answers)
    // A completion inside the window wins, as at a close.
    _ = try fixture.dispatches.answerTask(
      id: answered, caller: answers, assignment: 1, outcome: .succeeded, summary: "checked")
    await RecordFixture.settle(clock)

    #expect(fixture.dispatches.snapshot(dispatchID: lost)?.interruptionCause == .agentGone)
    #expect(fixture.dispatches.snapshot(dispatchID: answered)?.record.state == .completed)
    #expect(
      try fixture.dispatchEvents(lost) == [["dispatch.bound", "app"], ["dispatch.interrupted", "app.agent-gone"]])
    // The waiting `agents wait` returns at once, not at its timeout.
    let response = await wait.value
    #expect(response.error?.code == CLIErrorCode.dispatchInterrupted)
    let details = try #require(response.error?.details).decode(as: AgentWaitErrorDetails.self)
    guard case .dispatch(let value) = details else { throw CocoaError(.coderInvalidValue) }
    #expect(value.cause == .agentGone && value.agentID == exitsID && value.record.state == .interrupted)
    #expect(response.error?.message.contains("prowl agents resume \(exitsID)") == true)

    // A later agent in the same pane, started by hand, has no record; its task is its own.
    let later = try fixture.dispatch("again", to: exits)
    #expect(fixture.dispatches.snapshot(dispatchID: later)?.binding?.agentID == nil)
    fixture.endAgent(in: exits)
    fixture.dispatches.agentEnded(agentID: exitsID)
    await RecordFixture.settle(clock)
    #expect(fixture.dispatches.snapshot(dispatchID: later)?.record.state == .pending)
  }

  @Test func aLostDispatchIsInterruptedOnlyWhenItsAgentCanResume() async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let known = try fixture.launch()
    fixture.reportExactSession("S1", in: known)
    let unknown = try fixture.launch()
    let plainTab = try #require(fixture.state.createTab())
    let plain = try #require(fixture.state.focusedSurfaceId(in: plainTab))
    let ids = try [known, unknown, plain].map { try fixture.dispatch("review", to: $0) }

    for pane in [known, unknown, plain] {
      #expect(fixture.state.closeSurface(id: pane, confirmation: .skip))
    }
    await RecordFixture.settle(clock)

    let records = try ids.map { try #require(try fixture.owner.dispatch(id: $0)).record }
    #expect(records.map(\.state) == [.interrupted, .gone, .gone])
    #expect(try fixture.dispatchEvents(ids[0]).last == ["dispatch.interrupted", "app.pane-closed"])
    // Without a session (or a record), a close settles the dispatch as in A3.
    for id in ids.dropFirst() {
      #expect(try fixture.dispatchEvents(id).last == ["dispatch.gone", "app.surface_closed"])
    }
  }

  @Test func aSessionEndInterruptsOnlyTheDispatchOfAResumableAgent() async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let known = try fixture.launch()
    fixture.reportExactSession("S1", in: known)
    let unknown = try fixture.launch()
    let ids = try [known, unknown].map { try fixture.dispatch("review", to: $0) }

    for id in ids {
      fixture.dispatches.noteTerminalEvidence(dispatchID: id, evidence: .sessionEnd)
    }
    await RecordFixture.settle(clock)

    let records = try ids.map { try #require(try fixture.owner.dispatch(id: $0)).record }
    #expect(records.map(\.state) == [.interrupted, .gone])
    #expect(try fixture.dispatchEvents(ids[0]).last == ["dispatch.interrupted", "app.agent-gone"])
    // Without a session, a session end settles the dispatch as in A3.
    #expect(try fixture.dispatchEvents(ids[1]).last == ["dispatch.gone", "app.session_end"])
  }

  /// A session end, the end of the launch, and a new process in the pane within one completion window: the new
  /// evidence does not cancel the loss, an answer in the window wins, and the window does not start again.
  @Test func aNewProcessAfterTheEndOfALaunchDoesNotCancelTheLoss() async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let known = try fixture.launch()
    fixture.reportExactSession("S1", in: known)
    let unknown = try fixture.launch()
    let lost = try fixture.dispatch("review", to: known)
    let answered = try fixture.dispatches.issue(taskBody: "check").record.id
    try fixture.dispatches.bind(
      dispatchID: answered, binding: try #require(fixture.dispatches.snapshot(dispatchID: lost)?.binding))
    let unresumable = try fixture.dispatch("review", to: unknown)

    for id in [lost, answered, unresumable] {
      fixture.dispatches.noteTerminalEvidence(dispatchID: id, evidence: .sessionEnd)
    }
    for _ in 0..<10 { await Task.yield() }
    await clock.advance(by: .milliseconds(200))
    for id in [lost, unresumable] {
      let binding = try #require(fixture.dispatches.snapshot(dispatchID: id)?.binding)
      fixture.dispatches.agentEnded(agentID: try #require(binding.agentID))
      fixture.dispatches.invalidateEvidence(surfaceID: binding.surfaceID, evidenceEpoch: binding.evidenceEpoch)
    }
    #expect(
      fixture.dispatches.isSettlingLoss(agentID: try #require(fixture.manager.agentRecords.agentID(surfaceID: known))))
    _ = try fixture.dispatches.answerTask(
      id: answered, caller: known, assignment: 1, outcome: .succeeded, summary: "checked")
    await clock.advance(by: .milliseconds(100))
    for _ in 0..<10 { await Task.yield() }

    #expect(try fixture.owner.dispatch(id: answered)?.record.state == .completed)
    #expect(
      try fixture.dispatchEvents(lost) == [["dispatch.bound", "app"], ["dispatch.interrupted", "app.agent-gone"]])
    // Without a resume the cause stays the session end, as in A3.
    #expect(try fixture.dispatchEvents(unresumable).last == ["dispatch.gone", "app.session_end"])
  }

  /// Profile A gets X and exits; B, started by hand in the same pane, gets Y; Prowl restarts.
  /// Resuming A makes only X pending, in the new pane, at the next assignment.
  @Test func aResumeMovesOnlyTheInterruptedDispatchesOfItsAgent() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let pane = UUID()
    let resumed = UUID()
    func binding(_ surfaceID: UUID, agent: String?, purpose: AgentDispatchBinding.Purpose = .dispatch)
      -> AgentDispatchBinding
    {
      AgentDispatchBinding(
        surfaceID: surfaceID,
        target: TabTarget(
          worktree: TabTargetWorktree(id: "wt", name: "main", path: "/repo", rootPath: "/repo", kind: "git"),
          tab: TabTargetTab(id: "tab", title: "Tab", selected: true),
          pane: TabTargetPane(id: surfaceID.uuidString, title: "Pane", cwd: "/repo", focused: true)),
        evidenceEpoch: UUID(), purpose: purpose, agentID: agent)
    }
    let taskX: String
    let taskY: String
    let lostStep: String
    let step: String
    do {
      let clock = TestClock()
      let store = AgentDispatchStore(coordination: try CoordinationStore(baseDirectory: root), coalescingClock: clock)
      store.canResumeAgent = { $0 == "A" }
      taskX = try store.issue(taskBody: "x").record.id
      try CoordinationStore.$actor.withValue("cli:1") {
        try store.bind(dispatchID: taskX, binding: binding(pane, agent: "A"))
      }
      lostStep = try store.issue().record.id
      try store.bind(dispatchID: lostStep, binding: binding(pane, agent: "A", purpose: .workflowStep))
      store.agentEnded(agentID: "A")
      await RecordFixture.settle(clock)
      #expect(store.snapshot(dispatchID: taskX)?.interruptionCause == .agentGone)
      // A workflow step is never resumed, so its loss stays `gone` for the run.
      #expect(store.snapshot(dispatchID: lostStep)?.record.state == .gone)
      taskY = try store.issue(taskBody: "y").record.id
      try store.bind(dispatchID: taskY, binding: binding(pane, agent: nil))
      // A step of the same agent that the restart interrupts.
      step = try store.issue().record.id
      try store.bind(dispatchID: step, binding: binding(UUID(), agent: "A", purpose: .workflowStep))
    }
    let store = AgentDispatchStore(coordination: try CoordinationStore(baseDirectory: root))
    #expect(store.snapshot(dispatchID: taskX)?.interruptionCause == .agentGone)
    #expect(store.snapshot(dispatchID: taskY)?.interruptionCause == .restart)
    #expect(store.snapshot(dispatchID: step)?.interruptionCause == .restart)
    let waited = await RecordFixture.wait(taskY, store: store)
    let details = try #require(waited.error?.details).decode(as: AgentWaitErrorDetails.self)
    guard case .dispatch(let value) = details else { throw CocoaError(.coderInvalidValue) }
    #expect(value.cause == .restart && value.agentID == nil)

    let moved = CoordinationStore.$actor.withValue("cli:2") {
      store.resumeDispatches(to: binding(resumed, agent: "A"), actor: CoordinationStore.actor)
    }

    #expect(moved.isComplete && moved.moved == [taskX])
    #expect(moved.assignments == [.init(id: taskX, assignment: 2, submission: nil)])
    let current = try #require(store.snapshot(dispatchID: taskX))
    #expect(current.record.state == .pending && current.binding?.surfaceID == resumed)
    #expect(current.binding?.agentID == "A" && current.binding?.task?.assignment == 2)
    #expect(current.binding?.task?.giver == "cli:1")
    #expect(store.snapshot(dispatchID: taskY)?.record.state == .interrupted)
    #expect(store.snapshot(dispatchID: step)?.record.state == .interrupted)
    #expect(store.pendingDispatches(surfaceID: resumed).map(\.record.id) == [taskX])
    #expect(try store.taskBody(id: taskX, caller: resumed) == "x")
    // The old assignment and the old pane are refused; the new pane answers the new assignment.
    #expect(throws: AgentDispatchStoreError.sourceMismatch) {
      try store.answerTask(id: taskX, caller: resumed, assignment: 1, outcome: .succeeded, summary: "done")
    }
    #expect(throws: AgentDispatchStoreError.sourceMismatch) {
      try store.answerTask(id: taskX, caller: pane, assignment: 2, outcome: .succeeded, summary: "done")
    }
    let answer = try store.answerTask(id: taskX, caller: resumed, assignment: 2, outcome: .succeeded, summary: "done")
    #expect(answer.snapshot.record.state == .completed)
    #expect(store.resumeDispatches(to: binding(resumed, agent: "A"), actor: "cli:2") == AgentDispatchResumption())
    // The answer adds its submission (A4c) to the moved binding.
    var answered = try #require(current.binding)
    answered.task?.submissions = answer.snapshot.binding?.task?.submissions
    #expect(answer.snapshot.binding == answered && answered.task?.number == 1)
    #expect(try store.coordination?.dispatch(id: taskX)?.binding == answered)
  }

  /// A resume right after the close waits for the completion window of the lost dispatches. An answer in the
  /// window wins; the others move once.
  @Test func aResumeInTheCompletionWindowWaitsUntilTheDispatchesSettle() async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let pane = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: pane))
    fixture.reportExactSession("S1", in: pane)
    let open = try fixture.dispatch("review", to: pane)
    let answered = try fixture.dispatches.issue(taskBody: "check").record.id
    try fixture.dispatches.bind(
      dispatchID: answered, binding: try #require(fixture.dispatches.snapshot(dispatchID: open)?.binding))
    #expect(fixture.state.closeSurface(id: pane, confirmation: .skip))
    let handlerClock = TestClock()
    let handler = fixture.resumeHandler(
      profile: fixture.profile(), clock: handlerClock,
      launched: { fixture.reportExactSession("S1", in: $0) })
    let task = Task { await handler.handle(envelope: RecordFixture.resume(agentID)) }
    await waitUntil { fixture.manager.agentRecords.isResuming(agentID) }

    for _ in 0..<3 {
      await handlerClock.advance(by: .milliseconds(200))
      for _ in 0..<10 { await Task.yield() }
    }
    #expect(fixture.launchedPanes.isEmpty)
    _ = try fixture.dispatches.answerTask(
      id: answered, caller: pane, assignment: 1, outcome: .succeeded, summary: "checked")
    await RecordFixture.settle(clock)
    let response = try #require(await advance(handlerClock, by: .milliseconds(200), until: task))

    #expect(response.ok)
    let newPane = try #require(fixture.launchedPanes.first)
    let moved = try #require(fixture.dispatches.snapshot(dispatchID: open))
    #expect(moved.record.state == .pending && moved.binding?.surfaceID == newPane)
    #expect(moved.binding?.task?.assignment == 2)
    #expect(try fixture.dispatchEvents(open).filter { $0[0] == "dispatch.resumed" }.count == 1)
    #expect(try fixture.owner.dispatch(id: answered)?.record.state == .completed)
    await RecordFixture.settle(clock)
    #expect(fixture.dispatches.snapshot(dispatchID: open)?.record.state == .pending)
  }

  /// A store failure on one dispatch is tried again without a second move of the others. When it stays, the
  /// command names the dispatch, because the live agent cannot be resumed again.
  @Test(arguments: [false, true])
  func aResumeRetriesADispatchThatTheStoreRefusedAndThenReportsIt(recovers: Bool) async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let pane = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: pane))
    fixture.reportExactSession("S1", in: pane)
    let first = try fixture.dispatch("review", to: pane)
    let second = try fixture.dispatches.issue(taskBody: "check").record.id
    try fixture.dispatches.bind(
      dispatchID: second, binding: try #require(fixture.dispatches.snapshot(dispatchID: first)?.binding))
    #expect(fixture.state.closeSurface(id: pane, confirmation: .skip))
    await RecordFixture.settle(clock)
    try fixture.execute(
      """
      CREATE TRIGGER refuse BEFORE INSERT ON events
      WHEN NEW.kind = 'dispatch.resumed' AND NEW.record_id = '\(second)'
      BEGIN SELECT RAISE(ABORT, 'failed'); END
      """)
    let handlerClock = TestClock()
    let handler = fixture.resumeHandler(
      profile: fixture.profile(), clock: handlerClock,
      launched: { fixture.reportExactSession("S1", in: $0) })
    let task = Task { await handler.handle(envelope: RecordFixture.resume(agentID)) }
    await waitUntil { fixture.dispatches.snapshot(dispatchID: first)?.record.state == .pending }
    #expect(try fixture.owner.dispatch(id: second)?.record.state == .interrupted)
    let holder = try #require(fixture.launchedPanes.first)
    #expect(try await fixture.readTask(first, from: holder).status == .queued)
    if recovers { try fixture.execute("DROP TRIGGER refuse") }

    let response = try #require(await advance(handlerClock, by: .milliseconds(200), until: task))

    #expect(response.ok == recovers)
    let resumedPane = try #require(fixture.launchedPanes.first)
    let moved = recovers ? [first, second] : [first]
    let waiting = fixture.manager.heldMessages.messages(for: resumedPane.uuidString)
    #expect(waiting.count == 1)
    let pointers = try #require(waiting.first?.recovery?.tasks)
    #expect(pointers.map(\.id) == moved)
    #expect(pointers.allSatisfy { $0.isTask && $0.assignment == 2 })
    if recovers {
      let payload = try #require(response.data)
      #expect(try payload.decode(as: AgentsResumePayload.self).dispatchIDs == moved)
    } else {
      #expect(response.error?.code == CLIErrorCode.agentResumeFailed)
      let details = try #require(try response.error?.details?.decode(as: AgentsResumeErrorDetails.self))
      #expect(details.cause == "dispatches-not-moved" && details.dispatchIDs == [second])
      #expect(details.pane?.id == fixture.launchedPanes.first?.uuidString)
    }
    #expect(try fixture.owner.agent(id: agentID)?.state == .live)
    #expect(try fixture.owner.dispatch(id: second)?.record.state == (recovers ? .pending : .interrupted))
    #expect(fixture.dispatches.snapshot(dispatchID: first)?.binding?.task?.assignment == 2)
    #expect(try fixture.dispatchEvents(first).filter { $0[0] == "dispatch.resumed" }.count == 1)
  }

  /// The resume moves the dispatches when the new pane hosts the agent, not when the call starts:
  /// a dispatch that changed meanwhile stays as it is.
  @Test func aResumeLeavesADispatchThatChangedMeanwhile() async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let pane = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: pane))
    fixture.reportExactSession("S1", in: pane)
    let kept = try fixture.dispatch("review", to: pane)
    let abandoned = try fixture.dispatches.issue(taskBody: "check").record.id
    try fixture.dispatches.bind(
      dispatchID: abandoned,
      binding: try #require(fixture.dispatches.snapshot(dispatchID: kept)?.binding))
    #expect(fixture.state.closeSurface(id: pane, confirmation: .skip))
    await RecordFixture.settle(clock)
    #expect(
      try [kept, abandoned].map { try fixture.owner.dispatch(id: $0)?.record.state } == [.interrupted, .interrupted])

    let handlerClock = TestClock()
    let handler = fixture.resumeHandler(profile: fixture.profile(), clock: handlerClock)
    let task = Task {
      await CoordinationStore.$actor.withValue("cli:7") {
        await handler.handle(envelope: RecordFixture.resume(agentID))
      }
    }
    await waitUntil { fixture.launchedPanes.count == 1 }
    let newPane = try #require(fixture.launchedPanes.first)
    #expect(try fixture.owner.dispatch(id: kept)?.record.state == .interrupted)
    _ = try fixture.dispatches.abandon(dispatchID: abandoned, reason: "superseded")
    fixture.manager.agentRecords.hookReported(sessionID: "S1", surfaceID: newPane)
    let response = try #require(await advance(handlerClock, by: .milliseconds(200), until: task))

    #expect(response.ok)
    let current = try #require(fixture.dispatches.snapshot(dispatchID: kept))
    #expect(current.record.state == .pending && current.binding?.surfaceID == newPane)
    #expect(current.binding?.target.pane.id == newPane.uuidString && current.binding?.task?.assignment == 2)
    #expect(fixture.dispatches.snapshot(dispatchID: abandoned)?.record.state == .abandoned)
    #expect(try fixture.dispatchEvents(kept).last == ["dispatch.resumed", "cli:7"])
    // The resumed agent completes the task from its new pane.
    let answer = try fixture.dispatches.answerTask(
      id: kept, caller: newPane, assignment: 2, outcome: .succeeded, summary: "reviewed")
    #expect(answer.snapshot.record.state == .completed)
  }

  /// A4c with A6a: answer, `task return`, the launch of the worker ends, `agents resume`, answer again. The
  /// resume copies the task (its submissions, return reason and giver agent stay) and changes only the
  /// assignment and its time, so the giver can still decide on the new answer.
  @Test func aReturnedTaskKeepsItsHistoryAcrossAResumeAndItsGiverStillDecides() async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    fixture.dispatches.liveAgentID = { fixture.manager.agentRecords.agentID(surfaceID: $0) }
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let giverAgentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: giver))
    let workerAgentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: worker))
    fixture.reportExactSession("S1", in: worker)
    let id = try CoordinationStore.$actor.withValue("pane:" + giver.uuidString) {
      try fixture.dispatch("review", to: worker)
    }
    let queue = HeldMessageQueue(store: nil)
    queue.attempt = { _ in .delivered }
    func task(_ input: TaskInput, as caller: UUID) async -> CommandResponse {
      let handler = TaskCommandHandler(
        store: fixture.dispatches,
        resolveCaller: { _ in CallerPane(worktreeID: RecordFixture.worktree.id, surfaceID: caller) },
        queue: queue, available: { _ in true })
      return await handler.handle(
        envelope: .init(output: .json, command: .task(input)), context: .init(callerProcessID: 1))
    }

    let first = await task(.init(action: .done, id: id, assignment: 1, summary: "first draft"), as: worker)
    #expect(try first.data?.decode(as: DispatchCompleteCommandPayload.self).submission == 1)
    let returned = await task(
      .init(action: .return, id: id, assignment: 1, submission: 1, reason: "Add tests"), as: giver)
    #expect(try returned.data?.decode(as: TaskReadPayload.self).assignment == 2)
    await queue.flushAll()
    let beforeResume = try #require(fixture.dispatches.snapshot(dispatchID: id)?.binding?.task)
    #expect(beforeResume.giverAgentID == giverAgentID && beforeResume.submissions?.count == 1)

    fixture.endAgent(in: worker)
    await RecordFixture.settle(clock)
    #expect(fixture.dispatches.snapshot(dispatchID: id)?.interruptionCause == .agentGone)
    let handler = fixture.resumeHandler(profile: fixture.profile()) { pane in
      fixture.reportExactSession("S1", in: pane)
    }
    let resumeResponse = await handler.handle(envelope: RecordFixture.resume(workerAgentID))
    #expect(resumeResponse.ok)
    let newPane = try #require(fixture.launchedPanes.first)

    let resumed = try #require(fixture.dispatches.snapshot(dispatchID: id))
    #expect(resumed.record.state == .pending && resumed.binding?.surfaceID == newPane)
    let moved = try #require(resumed.binding?.task)
    var expected = beforeResume
    expected.assignment = 3
    expected.assignedAt = moved.assignedAt
    #expect(moved == expected)
    let movedAt = try #require(moved.assignedAt)
    #expect(try movedAt > #require(beforeResume.assignedAt))
    #expect(try fixture.owner.dispatch(id: id)?.binding == resumed.binding)
    // The resumed worker reads the reason of the return at the new assignment.
    let readResponse = await task(.init(action: .read, id: id), as: newPane)
    let read = try #require(readResponse.data).decode(as: TaskReadPayload.self)
    #expect(read.assignment == 3 && read.reason == "Add tests" && read.submission == nil)

    // The old pane and the old assignment are refused; the new pane answers assignment 3.
    let fromOldPane = await task(.init(action: .done, id: id, assignment: 3, summary: "stale"), as: worker)
    #expect(fromOldPane.error?.code == CLIErrorCode.dispatchSourceMismatch)
    let oldAssignment = await task(.init(action: .done, id: id, assignment: 2, summary: "stale"), as: newPane)
    #expect(oldAssignment.error?.code == CLIErrorCode.taskStaleAssignment)
    let second = await task(.init(action: .done, id: id, assignment: 3, summary: "tests added"), as: newPane)
    #expect(try second.data?.decode(as: DispatchCompleteCommandPayload.self).submission == 2)
    let answered = try #require(fixture.dispatches.snapshot(dispatchID: id)?.binding?.task)
    #expect(answered.assignment == 3 && answered.number == 2)
    #expect(answered.submissions?.map(\.assignment) == [1, 3])
    #expect(answered.submissions?.first?.returnBody == beforeResume.submissions?.first?.returnBody)
    let afterAnswer = await task(.init(action: .done, id: id, assignment: 3, summary: "again"), as: worker)
    #expect(afterAnswer.error?.code == CLIErrorCode.dispatchSourceMismatch)

    // The giver adjudicates the answer of the resumed agent with the current versions.
    let acceptResponse = await task(.init(action: .accept, id: id, assignment: 3, submission: 2), as: giver)
    let accepted = try #require(acceptResponse.data).decode(as: TaskReadPayload.self)
    #expect(accepted.decision == .accepted && accepted.summary == "tests added" && accepted.submission == 2)
    #expect(
      try fixture.dispatchEvents(id).map(\.[0]) == [
        "dispatch.bound", "dispatch.completed", "dispatch.returned", "dispatch.interrupted", "dispatch.resumed",
        "dispatch.completed", "dispatch.accepted",
      ])
  }

  /// A4c with A6a: `task move` binds the agent of the new holder. Only that agent takes the task back when it
  /// resumes, and the task keeps its parent and its move. The giver still cannot hold it.
  @Test func aMovedTaskResumesWithItsNewHolderAndNotWithTheOldOne() async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let backup = try fixture.launch()
    let workerAgentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: worker))
    let backupAgentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: backup))
    fixture.reportExactSession("S1", in: worker)
    fixture.reportExactSession("S2", in: backup)
    let parent = try fixture.dispatch("lead", to: giver)
    _ = try fixture.dispatch("other work", to: backup)
    let id = try CoordinationStore.$actor.withValue("pane:" + giver.uuidString) {
      try fixture.dispatch("review", to: worker)
    }
    let queue = HeldMessageQueue(store: nil)
    queue.attempt = { _ in .delivered }
    func task(_ input: TaskInput, as caller: UUID) async -> CommandResponse {
      let handler = TaskCommandHandler(
        store: fixture.dispatches,
        resolveCaller: { _ in CallerPane(worktreeID: RecordFixture.worktree.id, surfaceID: caller) },
        queue: queue,
        moveTarget: { pane in
          try fixture.manager.currentTaskBinding(fixture.target(try #require(UUID(uuidString: pane))))
        },
        available: { _ in true })
      return await handler.handle(
        envelope: .init(output: .json, command: .task(input)), context: .init(callerProcessID: 1))
    }
    #expect(await task(.init(action: .done, id: id, assignment: 1, summary: "draft"), as: worker).ok)
    let move = TaskInput(action: .move, id: id, assignment: 1, submission: 1, destination: backup.uuidString)
    #expect(await task(move, as: giver).ok)
    let moved = try #require(fixture.dispatches.snapshot(dispatchID: id)?.binding)
    #expect(moved.surfaceID == backup && moved.agentID == backupAgentID)
    #expect(moved.task?.assignment == 2 && moved.task?.serves == parent && moved.task?.lastMove != nil)

    // The old holder resumes without the task.
    let session = LockIsolated("S1")
    let handler = fixture.resumeHandler(profile: fixture.profile()) { pane in
      fixture.reportExactSession(session.value, in: pane)
    }
    fixture.endAgent(in: worker)
    await RecordFixture.settle(clock)
    #expect(await handler.handle(envelope: RecordFixture.resume(workerAgentID)).ok)
    #expect(fixture.dispatches.snapshot(dispatchID: id)?.binding == moved)

    // The new holder closes and takes it back.
    #expect(fixture.state.closeSurface(id: backup, confirmation: .skip))
    await RecordFixture.settle(clock)
    #expect(try fixture.owner.dispatch(id: id)?.record.state == .interrupted)
    session.setValue("S2")
    #expect(await handler.handle(envelope: RecordFixture.resume(backupAgentID)).ok)
    let newPane = try #require(fixture.launchedPanes.last)
    let resumed = try #require(fixture.dispatches.snapshot(dispatchID: id))
    #expect(resumed.record.state == .pending && resumed.binding?.surfaceID == newPane)
    var expected = moved.task
    expected?.assignment = 3
    expected?.assignedAt = resumed.binding?.task?.assignedAt
    #expect(resumed.binding?.task == expected)

    // A late retry of the move is stale: it does not undo the resume. The giver cannot take the task.
    #expect(await task(move, as: giver).error?.code == CLIErrorCode.taskStaleAssignment)
    let toGiver = TaskInput(action: .move, id: id, assignment: 3, destination: giver.uuidString)
    #expect(await task(toGiver, as: giver).error?.code == CLIErrorCode.invalidArgument)
    #expect(fixture.dispatches.snapshot(dispatchID: id) == resumed)
    let answer = await task(.init(action: .done, id: id, assignment: 3, summary: "reviewed"), as: newPane)
    #expect(try answer.data?.decode(as: DispatchCompleteCommandPayload.self).submission == 2)
  }

  /// Intentional: the pointer of a return that never left the held queue is dropped when the launch ends, so
  /// the task is `gone` (A4b), not `interrupted`, and a resume does not take it over (see 011, PR 2 follow-ups).
  @Test func aReturnWhosePointerIsStillHeldIsGoneWhenTheLaunchEndsAndIsNotResumed() async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let workerAgentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: worker))
    fixture.reportExactSession("S1", in: worker)
    let id = try CoordinationStore.$actor.withValue("pane:" + giver.uuidString) {
      try fixture.dispatch("review", to: worker)
    }
    // The queue of the app. Nothing delivers in the fixture (`attempt` holds), as for a pane whose
    // input is busy or protected, so the pointer of the return stays queued.
    let queue = fixture.manager.heldMessages
    func task(_ input: TaskInput, as caller: UUID) async -> CommandResponse {
      let handler = TaskCommandHandler(
        store: fixture.dispatches,
        resolveCaller: { _ in CallerPane(worktreeID: RecordFixture.worktree.id, surfaceID: caller) },
        queue: queue, available: { _ in true })
      return await handler.handle(
        envelope: .init(output: .json, command: .task(input)), context: .init(callerProcessID: 1))
    }

    let first = await task(.init(action: .done, id: id, assignment: 1, summary: "first draft"), as: worker)
    #expect(first.ok)
    let returned = await task(
      .init(action: .return, id: id, assignment: 1, submission: 1, reason: "Add tests"), as: giver)
    #expect(try returned.data?.decode(as: TaskReadPayload.self).assignment == 2)
    await queue.flushAll()
    #expect(queue.messages(for: worker.uuidString).map(\.assignment) == [2])

    fixture.endAgent(in: worker)
    await RecordFixture.settle(clock)

    #expect(queue.messages(for: worker.uuidString).isEmpty)
    #expect(try fixture.owner.dispatch(id: id)?.record.state == .gone)
    #expect(try fixture.dispatchEvents(id).last == ["dispatch.gone", "app.agent-gone"])
    let handler = fixture.resumeHandler(profile: fixture.profile()) { pane in
      fixture.reportExactSession("S1", in: pane)
    }
    let resumeResponse = await handler.handle(envelope: RecordFixture.resume(workerAgentID))
    #expect(resumeResponse.ok)
    // The agent comes back, its task does not: the giver reads `gone` and can dispatch again.
    #expect(fixture.dispatches.snapshot(dispatchID: id)?.record.state == .gone)
    #expect(try !fixture.dispatchEvents(id).contains { $0[0] == "dispatch.resumed" })
    let readResponse = await task(.init(action: .read, id: id), as: giver)
    let read = try #require(readResponse.data).decode(as: TaskReadPayload.self)
    #expect(read.state == .gone && read.assignment == 2)
  }
}

@MainActor
final class RecordFixture {
  static let worktree = Worktree(
    id: "/tmp/repo/records", name: "records", detail: "", workingDirectory: URL(fileURLWithPath: "/tmp/repo/records"),
    repositoryRootURL: URL(fileURLWithPath: "/tmp/repo"))

  let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  let profileID = UUID()
  let owner: CoordinationStore
  let manager: WorktreeTerminalManager
  let state: WorktreeTerminalState

  /// `previousLaunch` writes the store (data folder, Profile ID) as an earlier app process left it.
  init(
    clock: any Clock<Duration> = ContinuousClock(), previousLaunch: (URL, UUID) throws -> Void = { _, _ in }
  ) throws {
    try previousLaunch(root, profileID)
    owner = try CoordinationStore(baseDirectory: root)
    // The time for an undo never ends here, also on a slow machine.
    manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(), agentDispatchStore: AgentDispatchStore(coordination: owner, coalescingClock: clock),
      undoCloseClock: TestClock(), skipsSurfaceCreationForTesting: true)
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
    _ surfaceID: UUID, agent: DetectedAgent, session: String, _ confidence: AgentSession.Confidence,
    state display: AgentDisplayState = .working
  ) throws -> ActiveAgentEntry {
    ActiveAgentEntry(
      id: surfaceID, worktreeID: Self.worktree.id, worktreeName: "records", workingDirectory: nil,
      tabID: try #require(state.tabID(containing: surfaceID)), paneTitle: "Agent", surfaceID: surfaceID,
      paneIndex: 1, iconLookupToken: agent.rawValue, agent: agent,
      session: AgentSession(id: session, transcriptPath: nil, source: .processLog, confidence: confidence),
      rawState: .working, displayState: display, lastChangedAt: Date())
  }

  func sessionID() throws -> String? {
    try owner.agents(state: .live).first?.sessionID
  }

  // MARK: Resume

  var layoutReady: @MainActor () -> Bool = { true }
  var missionMember: @MainActor (String) throws -> MissionMember? = { _ in nil }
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
    launched: @escaping @MainActor (UUID) -> Void = { _ in },
    agentProcessRuns: (@MainActor (String) -> Bool)? = nil
  ) -> AgentResumeCommandHandler {
    resumeHandler(
      currentProfile: { profile }, worktree: { check }, clock: clock, launched: launched,
      agentProcessRuns: agentProcessRuns)
  }

  /// As above, with a Profile, a worktree, and a last pane that can change during the resume.
  func resumeHandler(
    currentProfile: @escaping @MainActor () -> AgentProfile?,
    worktree check: @escaping @MainActor () -> AgentResumeCommandHandler.WorktreeCheck,
    paneHostsAgent: (@MainActor (UUID) -> Bool?)? = nil,
    clock: any Clock<Duration> = YieldingClock(),
    launched: @escaping @MainActor (UUID) -> Void,
    agentProcessRuns: (@MainActor (String) -> Bool)?
  ) -> AgentResumeCommandHandler {
    AgentResumeCommandHandler(
      records: manager.agentRecords,
      paneHostsAgent: paneHostsAgent ?? { [manager] in manager.paneHostsAgent($0) },
      profile: { id in currentProfile().flatMap { $0.id.uuidString == id ? $0 : nil } },
      worktree: { _ in check() },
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
      resumeDispatches: { [self] agentID, pane, actor in
        manager.resumeAgentDispatches(agentID: agentID, target: target(pane), actor: actor)
      },
      settleDispatches: { [manager] in manager.agentDispatchStore.agentEnded(agentID: $0) },
      dispatchesSettle: { [manager] in manager.agentDispatchStore.isSettlingLoss(agentID: $0) },
      agentProcessRuns: agentProcessRuns ?? { [manager] in manager.agentRecords.agentProcessRuns(agentID: $0) },
      missionMember: { [unowned self] in try missionMember($0) }, layoutReady: layoutReady, clock: clock)
  }

  // MARK: Undo

  /// A pane whose agent has a real process, as the detector sees it.
  func launch(process pid: pid_t, session: String? = "S1") throws -> (agentID: String, pane: UUID) {
    manager.resolvePane = { [unowned self] in target($0) }
    let pane = try launch()
    let agentID = try #require(manager.agentRecords.agentID(surfaceID: pane))
    report(process: pid, in: pane, session: session)
    return (agentID, pane)
  }

  /// The pane has no real agent, so the detector must not look.
  func report(process pid: pid_t, in pane: UUID, session: String? = "S1") {
    state.agentDetectionTasks[pane]?.cancel()
    state.surfaceAgentStates[pane] = PaneAgentState(detectedAgent: .claude, launchProcess: .local(pid))
    guard let entry = try? entry(pane, agent: .claude, session: session ?? "", session == nil ? .medium : .exact)
    else { return }
    state.onAgentEntryChanged?(entry)
  }

  // MARK: Dispatches

  var dispatches: AgentDispatchStore { manager.agentDispatchStore }

  func target(_ pane: UUID) -> TabResolvedTarget {
    TabResolvedTarget(
      worktreeID: Self.worktree.id, worktreeName: "records", worktreePath: "/tmp/repo/records",
      worktreeRootPath: "/tmp/repo", worktreeKind: "git",
      tabID: state.tabID(containing: pane)?.rawValue.uuidString ?? "",
      tabTitle: "Agent", tabSelected: true, paneID: pane.uuidString, paneTitle: "Agent", paneCWD: "/tmp/repo/records",
      paneFocused: true)
  }

  func readTask(_ id: String, from pane: UUID) async throws -> TaskReadPayload {
    let handler = TaskCommandHandler(
      store: dispatches,
      resolveCaller: { _ in CallerPane(worktreeID: RecordFixture.worktree.id, surfaceID: pane) },
      queue: manager.heldMessages, available: { _ in true })
    let response = await handler.handle(
      envelope: .init(output: .json, command: .task(.init(action: .read, id: id))), context: .init(callerProcessID: 1))
    return try #require(response.data).decode(as: TaskReadPayload.self)
  }

  /// A task bound the way a prompted launch binds it.
  func dispatch(_ prompt: String, to pane: UUID) throws -> String {
    let id = try dispatches.issue(taskBody: prompt).record.id
    try manager.bindAgentDispatch(dispatchID: id, target: target(pane))
    return id
  }

  /// The launched agent of `pane` exits without a session end; the pane stays.
  func endAgent(in pane: UUID) {
    state.surfaceAgentStates[pane] = PaneAgentState(detectedAgent: .claude)
    state.removeAgentEntryIfNeeded(surfaceID: pane)
  }

  /// The waits of the dispatch tests: lets the 300 ms window of the store commit.
  static func settle(_ clock: TestClock<Duration>) async {
    for _ in 0..<10 { await Task.yield() }
    await clock.advance(by: .milliseconds(300))
    for _ in 0..<10 { await Task.yield() }
  }

  static func wait(_ id: String, store: AgentDispatchStore) async -> CommandResponse {
    let handler = AgentWaitCommandHandler(
      observeDispatch: { key in
        do { return .success(try store.observe(dispatchID: key)) } catch { return .failure(.notFound) }
      },
      revalidateDispatch: { store.revalidate($0) })
    return await handler.handle(
      envelope: .init(output: .json, command: .agentsWait(.init(mode: .dispatch, dispatchID: id, timeoutSeconds: 600))))
  }

  func dispatchEvents(_ id: String) throws -> [[String]] {
    try events(kinds: "dispatch.%").filter { $0[2] == id }.map { [$0[0], $0[1]] }
  }

  /// Changes the schema beside the live store, to make one write fail.
  func execute(_ statement: String) throws {
    var handle: OpaquePointer?
    let path = root.appending(path: "state/coordination.sqlite").path
    defer { sqlite3_close(handle) }
    guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
      sqlite3_exec(handle, statement, nil, nil, nil) == SQLITE_OK
    else { throw CocoaError(.fileWriteUnknown) }
  }

  /// Read beside the live store: its folder lock keeps `CoordinationDatabase` out.
  func events(kinds: String = "agent.%") throws -> [[String]] {
    var handle: OpaquePointer?
    let path = root.appending(path: "state/coordination.sqlite").path
    guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
      throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_close(handle) }
    var statement: OpaquePointer?
    let query = "SELECT kind, actor, record_id FROM events WHERE kind LIKE ? ORDER BY sequence"
    guard sqlite3_prepare_v2(handle, query, -1, &statement, nil) == SQLITE_OK else {
      throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    guard sqlite3_bind_text(statement, 1, kinds, -1, transient) == SQLITE_OK else {
      throw CocoaError(.fileReadUnknown)
    }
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
