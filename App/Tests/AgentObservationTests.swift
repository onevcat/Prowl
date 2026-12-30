import Clocks
import Foundation
import GhosttyKit
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct AgentObservationTests {
  @Test func dispatchRevalidationRefreshesDetectorAndClearsOldSessionEvidence() throws {
    let fixture = makeFixture()
    let generation = LocalProcessGeneration(
      pid: getpid(), startedAt: try #require(ProcessDetection.processStartDate(pid: getpid())))
    var pane = PaneAgentState(detectedAgent: .codex, agentProcess: .local(getpid()), state: .working)
    pane.session = AgentSession(id: "worker-1", transcriptPath: nil, source: .openFile, confidence: .exact)
    fixture.state.surfaceAgentStates[fixture.surfaceID] = pane
    let target = TabResolvedTarget(
      worktreeID: "/tmp/agent-observation", worktreeName: "agent-observation",
      worktreePath: "/tmp/agent-observation", worktreeRootPath: "/tmp/agent-observation", worktreeKind: "git",
      tabID: fixture.tabID.rawValue.uuidString, tabTitle: "Codex", tabSelected: true,
      paneID: fixture.surfaceID.uuidString, paneTitle: "Codex", paneCWD: "/tmp/agent-observation", paneFocused: true)
    let dispatch = try fixture.manager.issueAgentDispatch(boundTo: target)
    let signal = AgentSignal(
      kind: .needsInput, source: .cooperativeCLI, confidence: .exact,
      timestamp: Date(), sessionID: "worker-1", detail: nil, claimedOrigin: nil)
    let caller = CallerPane(
      worktreeID: target.worktreeID, surfaceID: fixture.surfaceID, processAncestry: [generation])
    #expect(fixture.manager.recordAgentSignal(signal, caller: caller) == .recorded(binding: .current))
    #expect(fixture.manager.revalidateAgentDispatch(.needsInput(dispatch)) == .needsInput(dispatch))

    // No publication: the wait consumer itself must refresh the changed detector state.
    pane.session = AgentSession(id: "worker-2", transcriptPath: nil, source: .openFile, confidence: .exact)
    fixture.state.surfaceAgentStates[fixture.surfaceID] = pane
    #expect(fixture.manager.revalidateAgentDispatch(.needsInput(dispatch)) == .snapshot(dispatch))
    #expect(
      fixture.manager.agentEvidenceEpochForTesting(surfaceID: fixture.surfaceID) != dispatch.binding?.evidenceEpoch)
  }

  @Test(arguments: [AgentSignal.Kind.turnEnded, .sessionEnd])
  func agentExitKeepsTerminalEvidenceForItsDispatch(kind: AgentSignal.Kind) async throws {
    let clock = TestClock()
    let dispatchStore = AgentDispatchStore(coalescingClock: clock)
    let fixture = makeFixture(dispatchStore: dispatchStore)
    let generation = try runningCodexPane(fixture, sessionID: "worker-1")
    let target = dispatchTarget(fixture)
    let dispatch = try fixture.manager.issueAgentDispatch(boundTo: target)
    let signal = AgentSignal(
      kind: kind, source: .cooperativeCLI, confidence: .exact,
      timestamp: Date(), sessionID: "worker-1", detail: nil, claimedOrigin: nil)
    let caller = CallerPane(
      worktreeID: target.worktreeID, surfaceID: fixture.surfaceID, processAncestry: [generation])
    #expect(fixture.manager.recordAgentSignal(signal, caller: caller) == .recorded(binding: .current))

    // The agent exits inside the coalescing window: the pane is a bare shell again.
    fixture.state.surfaceAgentStates[fixture.surfaceID] = nil
    await registerCoalescingTask()
    await clock.advance(by: .milliseconds(300))
    await registerCoalescingTask()

    let snapshot = try #require(dispatchStore.snapshot(dispatchID: dispatch.record.id))
    if kind == .sessionEnd {
      guard case .gone(_, _, _, .sessionEnd) = snapshot.record else {
        Issue.record("An agent that ended its session and exited must settle as gone, got \(snapshot.record)")
        return
      }
    } else {
      #expect(snapshot.record.state == .pending)
      #expect(fixture.manager.revalidateAgentDispatch(.incomplete(snapshot)) == .incomplete(snapshot))
    }
  }

  @Test(arguments: [AgentSignal.Kind.needsInput, .sessionEnd])
  func remoteReplacementInvalidatesUnmanagedDispatchEvidence(kind: AgentSignal.Kind) async throws {
    let clock = TestClock()
    let dispatchStore = AgentDispatchStore(coalescingClock: clock)
    let fixture = makeFixture(dispatchStore: dispatchStore)
    let generation = try runningCodexPane(fixture, sessionID: "worker-1")
    let target = dispatchTarget(fixture)
    let dispatch = try fixture.manager.issueAgentDispatch(boundTo: target)
    let signal = AgentSignal(
      kind: kind, source: .cooperativeCLI, confidence: .exact,
      timestamp: Date(), sessionID: "worker-1", detail: nil, claimedOrigin: nil)
    let caller = CallerPane(
      worktreeID: target.worktreeID, surfaceID: fixture.surfaceID, processAncestry: [generation])
    #expect(fixture.manager.recordAgentSignal(signal, caller: caller) == .recorded(binding: .current))

    // The pane now runs an agent on another host: a replacement, not the local agent exiting.
    let remote = ProcessRef.remote(
      RemoteProcessRef(
        connection: ConnectionKey(user: "onevcat", hostname: "mini.local"), bootID: "boot", pid: getpid(),
        startToken: "t1"))
    fixture.state.surfaceAgentStates[fixture.surfaceID] = PaneAgentState(
      detectedAgent: .codex, agentProcess: remote, launchProcess: remote, state: .working)
    #expect(fixture.manager.revalidateAgentDispatch(.needsInput(dispatch)) == .snapshot(dispatch))
    await registerCoalescingTask()
    await clock.advance(by: .milliseconds(300))
    await registerCoalescingTask()
    #expect(dispatchStore.snapshot(dispatchID: dispatch.record.id)?.record.state == .pending)
  }

  @Test func rejectedBindingKeepsTheSurfacePendingDispatchEvidence() throws {
    let fixture = makeFixture()
    let generation = try runningCodexPane(fixture, sessionID: "worker-1")
    let target = dispatchTarget(fixture)
    let dispatch = try fixture.manager.issueAgentDispatch(boundTo: target)
    let signal = AgentSignal(
      kind: .needsInput, source: .cooperativeCLI, confidence: .exact,
      timestamp: Date(), sessionID: "worker-1", detail: nil, claimedOrigin: nil)
    let caller = CallerPane(
      worktreeID: target.worktreeID, surfaceID: fixture.surfaceID, processAncestry: [generation])
    #expect(fixture.manager.recordAgentSignal(signal, caller: caller) == .recorded(binding: .current))

    let second = try fixture.manager.issueAgentDispatch()
    #expect(throws: AgentDispatchStoreError.surfacePending) {
      try fixture.manager.bindAgentDispatch(dispatchID: second.record.id, target: target)
    }
    #expect(fixture.manager.revalidateAgentDispatch(.needsInput(dispatch)) == .needsInput(dispatch))
  }

  @Test func liveShellStartsWithAtomicEmptySnapshotAndReplaysLatestSignal() async throws {
    let fixture = makeFixture()
    let firstStream = fixture.manager.observeAgentState(surfaceID: fixture.surfaceID)
    var firstIterator = firstStream.makeAsyncIterator()

    let first = try await firstIterator.next()
    guard case .snapshot(let initial) = first else {
      Issue.record("Expected snapshot first")
      return
    }
    #expect(initial.agent == nil)
    #expect(initial.latestSignal == nil)
    #expect(initial.revision == 0)

    let signal = makeSignal()
    #expect(fixture.manager.recordAgentSignal(signal, surfaceID: fixture.surfaceID))
    #expect(try await firstIterator.next() == .signal(signal))

    let secondStream = fixture.manager.observeAgentState(surfaceID: fixture.surfaceID)
    var secondIterator = secondStream.makeAsyncIterator()
    guard case .snapshot(let replay) = try await secondIterator.next() else {
      Issue.record("Expected replay snapshot first")
      return
    }
    #expect(replay.agent == nil)
    #expect(replay.latestSignal == signal)
    #expect(replay.revision == 1)
  }

  @Test func signalIsMulticastToIndependentSubscribers() async throws {
    let fixture = makeFixture()
    var first = fixture.manager.observeAgentState(surfaceID: fixture.surfaceID).makeAsyncIterator()
    var second = fixture.manager.observeAgentState(surfaceID: fixture.surfaceID).makeAsyncIterator()
    _ = try await first.next()
    _ = try await second.next()

    let signal = makeSignal(detail: "Review complete")
    #expect(fixture.manager.recordAgentSignal(signal, surfaceID: fixture.surfaceID))

    #expect(try await first.next() == .signal(signal))
    #expect(try await second.next() == .signal(signal))
  }

  @Test func publishedAgentRemovalPrecedesSurfaceClosureAndFinishesStream() async throws {
    let fixture = makeFixture()
    var iterator = fixture.manager.observeAgentState(surfaceID: fixture.surfaceID).makeAsyncIterator()
    _ = try await iterator.next()

    fixture.state.emitAgentEntry(
      surfaceID: fixture.surfaceID,
      tabId: fixture.tabID,
      state: PaneAgentState(detectedAgent: .claude, state: .working)
    )
    guard case .changed(let entry) = try await iterator.next() else {
      Issue.record("Expected changed event")
      return
    }
    #expect(entry.surfaceID == fixture.surfaceID)

    #expect(fixture.state.closeSurface(id: fixture.surfaceID, confirmation: .skip))
    #expect(try await iterator.next() == .removed)
    #expect(try await iterator.next() == .surfaceClosed)
    #expect(try await iterator.next() == nil)
  }

  @Test func shellWithoutPublishedAgentClosesWithoutFalseRemoval() async throws {
    let fixture = makeFixture()
    fixture.state.wakeAgentDetection(forSurfaceID: fixture.surfaceID)
    var iterator = fixture.manager.observeAgentState(surfaceID: fixture.surfaceID).makeAsyncIterator()
    _ = try await iterator.next()

    #expect(fixture.state.closeSurface(id: fixture.surfaceID, confirmation: .skip))
    #expect(try await iterator.next() == .surfaceClosed)
    #expect(try await iterator.next() == nil)
  }

  @Test func agentRemovalDoesNotCloseObserverAndLaterSignalStillArrives() async throws {
    let fixture = makeFixture()
    var iterator = fixture.manager.observeAgentState(surfaceID: fixture.surfaceID).makeAsyncIterator()
    _ = try await iterator.next()
    fixture.state.emitAgentEntry(
      surfaceID: fixture.surfaceID,
      tabId: fixture.tabID,
      state: PaneAgentState(detectedAgent: .claude, state: .working)
    )
    _ = try await iterator.next()

    fixture.state.emitAgentEntry(
      surfaceID: fixture.surfaceID,
      tabId: fixture.tabID,
      state: PaneAgentState()
    )
    #expect(try await iterator.next() == .removed)

    let signal = makeSignal()
    #expect(fixture.manager.recordAgentSignal(signal, surfaceID: fixture.surfaceID))
    #expect(try await iterator.next() == .signal(signal))
  }

  @Test func closeAllAndPruneFinishEverySurfaceObserver() async throws {
    let closeAllFixture = makeFixture()
    var closeAllIterator = closeAllFixture.manager
      .observeAgentState(surfaceID: closeAllFixture.surfaceID)
      .makeAsyncIterator()
    _ = try await closeAllIterator.next()
    closeAllFixture.state.emitAgentEntry(
      surfaceID: closeAllFixture.surfaceID,
      tabId: closeAllFixture.tabID,
      state: PaneAgentState(detectedAgent: .claude, state: .working)
    )
    guard case .changed = try await closeAllIterator.next() else {
      Issue.record("Expected published agent before close-all")
      return
    }

    closeAllFixture.state.closeAllSurfaces()
    #expect(try await closeAllIterator.next() == .removed)
    #expect(try await closeAllIterator.next() == .surfaceClosed)
    #expect(try await closeAllIterator.next() == nil)

    let pruneFixture = makeFixture()
    var pruneIterator = pruneFixture.manager
      .observeAgentState(surfaceID: pruneFixture.surfaceID)
      .makeAsyncIterator()
    _ = try await pruneIterator.next()
    pruneFixture.state.emitAgentEntry(
      surfaceID: pruneFixture.surfaceID,
      tabId: pruneFixture.tabID,
      state: PaneAgentState(detectedAgent: .codex, state: .working)
    )
    guard case .changed = try await pruneIterator.next() else {
      Issue.record("Expected published agent before prune")
      return
    }

    pruneFixture.manager.prune(keeping: [])
    #expect(try await pruneIterator.next() == .removed)
    #expect(try await pruneIterator.next() == .surfaceClosed)
    #expect(try await pruneIterator.next() == nil)
  }

  @Test func cancellationRemovesOnlyTheCancelledSubscriber() async throws {
    let fixture = makeFixture()
    let firstStream = fixture.manager.observeAgentState(surfaceID: fixture.surfaceID)
    let secondStream = fixture.manager.observeAgentState(surfaceID: fixture.surfaceID)
    #expect(fixture.manager.agentObservationSubscriberCount(surfaceID: fixture.surfaceID) == 2)

    let task = Task {
      for try await _ in firstStream {}
    }
    await Task.yield()
    task.cancel()
    _ = await task.result
    await waitUntil { fixture.manager.agentObservationSubscriberCount(surfaceID: fixture.surfaceID) != 2 }

    #expect(fixture.manager.agentObservationSubscriberCount(surfaceID: fixture.surfaceID) == 1)
    var secondIterator = secondStream.makeAsyncIterator()
    _ = try await secondIterator.next()
    let signal = makeSignal()
    #expect(fixture.manager.recordAgentSignal(signal, surfaceID: fixture.surfaceID))
    #expect(try await secondIterator.next() == .signal(signal))
  }

  @Test func closedSurfaceProducesSnapshotThenSurfaceClosed() async throws {
    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime())
    var iterator = manager.observeAgentState(surfaceID: UUID()).makeAsyncIterator()

    guard case .snapshot(let snapshot) = try await iterator.next() else {
      Issue.record("Expected snapshot first")
      return
    }
    #expect(snapshot.agent == nil)
    #expect(snapshot.latestSignal == nil)
    #expect(try await iterator.next() == .surfaceClosed)
    #expect(try await iterator.next() == nil)
  }

  @Test func signalFromPaneWithoutDetectedAgentIsRecordedButUnbound() {
    let fixture = makeFixture()
    let signal = makeSignal(detail: "from a plain shell")
    let caller = CallerPane(
      worktreeID: "/tmp/agent-observation",
      surfaceID: fixture.surfaceID,
      processAncestry: []
    )

    #expect(fixture.manager.recordAgentSignal(signal, caller: caller) == .recorded(binding: .unbound))
    #expect(fixture.manager.currentEligibleAgentSignal(surfaceID: fixture.surfaceID) == nil)
    let diagnostics = fixture.manager.agentSignalsPayload(surfaceID: fixture.surfaceID)
    #expect(diagnostics.channels.isEmpty)
    #expect(diagnostics.last?.detail == "from a plain shell")
    #expect(diagnostics.lastBinding == .unbound)
  }

  @Test func signalForClosedSurfaceReportsPaneGone() {
    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime())
    let caller = CallerPane(worktreeID: "/tmp/agent-observation", surfaceID: UUID(), processAncestry: [])
    #expect(manager.recordAgentSignal(makeSignal(), caller: caller) == .paneGone)
  }

  @Test func normalizedWorkingActivityInvalidatesPriorTerminalEvidence() throws {
    let fixture = makeFixture()
    let processID = getpid()
    let startedAt = try #require(ProcessDetection.processStartDate(pid: processID))
    let session = AgentSession(
      id: "session-1",
      transcriptPath: nil,
      source: .commandLine,
      confidence: .exact
    )
    let idleState = PaneAgentState(
      detectedAgent: .pi,
      agentProcess: .local(processID),
      session: session,
      state: .idle
    )
    fixture.state.surfaceAgentStates[fixture.surfaceID] = idleState
    fixture.state.emitAgentEntry(
      surfaceID: fixture.surfaceID,
      tabId: fixture.tabID,
      state: idleState
    )
    let signal = makeSignal()
    let caller = CallerPane(
      worktreeID: "/tmp/agent-observation",
      surfaceID: fixture.surfaceID,
      processAncestry: [
        LocalProcessGeneration(pid: processID, startedAt: startedAt)
      ]
    )

    #expect(fixture.manager.recordAgentSignal(signal, caller: caller) == .recorded(binding: .current))
    #expect(fixture.manager.currentEligibleAgentSignal(surfaceID: fixture.surfaceID) == signal)

    let workingState = PaneAgentState(
      detectedAgent: .pi,
      agentProcess: .local(processID),
      session: session,
      state: .working
    )
    fixture.state.surfaceAgentStates[fixture.surfaceID] = workingState
    fixture.state.emitAgentEntry(
      surfaceID: fixture.surfaceID,
      tabId: fixture.tabID,
      state: workingState
    )

    #expect(fixture.manager.currentEligibleAgentSignal(surfaceID: fixture.surfaceID) == nil)
    let diagnostics = fixture.manager.agentSignalsPayload(surfaceID: fixture.surfaceID)
    #expect(diagnostics.last?.event == .turnEnded)
    #expect(diagnostics.lastBinding == .current)
  }

  @Test func mediumSessionGuessDoesNotRejectCurrentGenerationSignal() throws {
    let fixture = makeFixture()
    let processID = getpid()
    let startedAt = try #require(ProcessDetection.processStartDate(pid: processID))
    let state = PaneAgentState(
      detectedAgent: .pi,
      agentProcess: .local(processID),
      session: AgentSession(
        id: "guessed-session",
        transcriptPath: nil,
        source: .recentFile,
        confidence: .medium
      ),
      state: .idle
    )
    fixture.state.surfaceAgentStates[fixture.surfaceID] = state
    fixture.state.emitAgentEntry(
      surfaceID: fixture.surfaceID,
      tabId: fixture.tabID,
      state: state
    )
    let signal = AgentSignal(
      kind: .turnEnded,
      source: .hook(runtime: .pi, event: "agent_end"),
      confidence: .exact,
      timestamp: Date(timeIntervalSince1970: 1_000),
      sessionID: "actual-session",
      detail: nil,
      claimedOrigin: nil
    )
    let caller = CallerPane(
      worktreeID: "/tmp/agent-observation",
      surfaceID: fixture.surfaceID,
      processAncestry: [
        LocalProcessGeneration(pid: processID, startedAt: startedAt)
      ]
    )

    #expect(fixture.manager.recordAgentSignal(signal, caller: caller) == .recorded(binding: .current))
    #expect(fixture.manager.currentEligibleAgentSignal(surfaceID: fixture.surfaceID) == signal)
    #expect(fixture.manager.agentSignalsPayload(surfaceID: fixture.surfaceID).lastBinding == .current)
  }

  @Test func mediumToHighSessionCorrectionKeepsSessionlessSignalCurrent() throws {
    let fixture = makeFixture()
    let processID = getpid()
    let startedAt = try #require(ProcessDetection.processStartDate(pid: processID))
    let mediumState = PaneAgentState(
      detectedAgent: .pi,
      agentProcess: .local(processID),
      session: AgentSession(
        id: "guessed-session",
        transcriptPath: nil,
        source: .recentFile,
        confidence: .medium
      ),
      state: .idle
    )
    fixture.state.surfaceAgentStates[fixture.surfaceID] = mediumState
    fixture.state.emitAgentEntry(
      surfaceID: fixture.surfaceID,
      tabId: fixture.tabID,
      state: mediumState
    )
    let signal = AgentSignal(
      kind: .turnEnded,
      source: .cooperativeCLI,
      confidence: .exact,
      timestamp: Date(timeIntervalSince1970: 1_000),
      sessionID: nil,
      detail: nil,
      claimedOrigin: nil
    )
    let caller = CallerPane(
      worktreeID: "/tmp/agent-observation",
      surfaceID: fixture.surfaceID,
      processAncestry: [
        LocalProcessGeneration(pid: processID, startedAt: startedAt)
      ]
    )
    #expect(fixture.manager.recordAgentSignal(signal, caller: caller) == .recorded(binding: .current))
    #expect(fixture.manager.currentEligibleAgentSignal(surfaceID: fixture.surfaceID) == signal)

    fixture.state.surfaceAgentStates[fixture.surfaceID] = PaneAgentState(
      detectedAgent: .pi,
      agentProcess: .local(processID),
      session: AgentSession(
        id: "actual-session",
        transcriptPath: nil,
        source: .transcriptMatch,
        confidence: .high
      ),
      state: .idle
    )

    #expect(fixture.manager.currentEligibleAgentSignal(surfaceID: fixture.surfaceID) == signal)
    #expect(fixture.manager.agentSignalsPayload(surfaceID: fixture.surfaceID).lastBinding == .current)
  }

  @Test func boundedOverflowIsExplicitAndRecoverableByResubscription() async throws {
    let fixture = makeFixture(bufferCapacity: 1)
    let stream = fixture.manager.observeAgentState(surfaceID: fixture.surfaceID)
    let signal = makeSignal()

    // Leave the initial snapshot buffered so the next critical event overflows.
    #expect(fixture.manager.recordAgentSignal(signal, surfaceID: fixture.surfaceID))

    var iterator = stream.makeAsyncIterator()
    guard case .snapshot = try await iterator.next() else {
      Issue.record("Expected the protected initial snapshot")
      return
    }
    do {
      _ = try await iterator.next()
      Issue.record("Expected explicit buffer overflow")
    } catch let error as AgentObservationError {
      #expect(error == .bufferOverflow)
    }

    var replacement = fixture.manager.observeAgentState(surfaceID: fixture.surfaceID).makeAsyncIterator()
    guard case .snapshot(let snapshot) = try await replacement.next() else {
      Issue.record("Expected resubscription snapshot")
      return
    }
    #expect(snapshot.latestSignal == signal)
  }

  @Test func engineChildRebindingKeepsTheLaunchGenerationCurrent() throws {
    let fixture = makeFixture()
    let engine = try makeEngineChild()
    defer { engine.terminate() }
    let launchPID = getpid()
    let launchStartedAt = try #require(ProcessDetection.processStartDate(pid: launchPID))
    let engineStartedAt = try #require(ProcessDetection.processStartDate(pid: engine.processIdentifier))
    let launchOnly = PaneAgentState(
      detectedAgent: .droid,
      agentProcess: .local(launchPID),
      launchProcess: .local(launchPID),
      state: .idle
    )
    fixture.state.surfaceAgentStates[fixture.surfaceID] = launchOnly
    fixture.state.emitAgentEntry(surfaceID: fixture.surfaceID, tabId: fixture.tabID, state: launchOnly)
    let signal = makeSignal()
    let caller = CallerPane(
      worktreeID: "/tmp/agent-observation",
      surfaceID: fixture.surfaceID,
      processAncestry: [
        LocalProcessGeneration(pid: engine.processIdentifier, startedAt: engineStartedAt),
        LocalProcessGeneration(pid: launchPID, startedAt: launchStartedAt),
      ]
    )
    #expect(fixture.manager.recordAgentSignal(signal, caller: caller) == .recorded(binding: .current))
    #expect(fixture.manager.currentEligibleAgentSignal(surfaceID: fixture.surfaceID) == signal)

    // The runtime forks an engine child that the classifier now identifies
    // instead of the launcher (Droid's `droid exec`). Same launch, same
    // generation: the evidence must survive.
    let engineBound = PaneAgentState(
      detectedAgent: .droid,
      agentProcess: .local(engine.processIdentifier),
      launchProcess: .local(launchPID),
      state: .idle
    )
    fixture.state.surfaceAgentStates[fixture.surfaceID] = engineBound
    fixture.state.emitAgentEntry(surfaceID: fixture.surfaceID, tabId: fixture.tabID, state: engineBound)

    #expect(fixture.manager.currentEligibleAgentSignal(surfaceID: fixture.surfaceID) == signal)
    #expect(fixture.manager.agentSignalsPayload(surfaceID: fixture.surfaceID).lastBinding == .current)
  }

  @Test func engineChildRebindingKeepsTheManagedHookVerifiable() throws {
    let fixture = makeFixture()
    let engine = try makeEngineChild()
    defer { engine.terminate() }
    let launchPID = getpid()
    let launchStartedAt = try #require(ProcessDetection.processStartDate(pid: launchPID))
    let engineStartedAt = try #require(ProcessDetection.processStartDate(pid: engine.processIdentifier))
    let registration = AgentHookLaunchRegistration(
      token: "token-123",
      runtime: .droid,
      launchCWD: URL(filePath: "/tmp/agent-observation", directoryHint: .isDirectory),
      nativeEvents: ["SessionStart": .sessionStart, "Stop": .turnEnded],
      coveredEvents: [.sessionStart, .turnEnded],
      forwardingRecord: nil
    )
    let plan = AgentProfileLaunchPlan(
      profileID: UUID(),
      profileName: "Droid",
      runtime: .droid,
      invocation: AgentInvocation(executable: "droid", arguments: []),
      hookRegistration: registration,
      commandEnvironment: [],
      placement: .tab,
      splitDirection: .right,
      surfaceEnvironment: [:],
      dedicatedHome: nil
    )
    #expect(fixture.state.onAgentProfileSurfacePrepared?(fixture.surfaceID, plan) == true)

    for (identified, state) in [(launchPID, AgentRawState.idle), (engine.processIdentifier, .working)] {
      let paneState = PaneAgentState(
        detectedAgent: .droid,
        agentProcess: .local(identified),
        launchProcess: .local(launchPID),
        state: state
      )
      fixture.state.surfaceAgentStates[fixture.surfaceID] = paneState
      fixture.state.emitAgentEntry(surfaceID: fixture.surfaceID, tabId: fixture.tabID, state: paneState)
    }

    let input = AgentNativeHookInput(
      runtime: .droid,
      token: "token-123",
      signal: AgentNativeHookSignal(
        event: .turnEnded,
        nativeEvent: "Stop",
        cwd: "/tmp/agent-observation",
        sessionID: "session-1"
      )
    )
    let caller = CallerPane(
      worktreeID: "/tmp/agent-observation",
      surfaceID: fixture.surfaceID,
      processAncestry: [
        LocalProcessGeneration(pid: engine.processIdentifier, startedAt: engineStartedAt),
        LocalProcessGeneration(pid: launchPID, startedAt: launchStartedAt),
      ]
    )
    #expect(fixture.manager.recordAgentNativeHook(input, caller: caller) == .current)
    let channel = try #require(fixture.manager.agentSignalsPayload(surfaceID: fixture.surfaceID).channels.first)
    #expect(channel.source == "hook_droid")
    #expect(channel.state == .verifiedLive)
  }

  /// Oh My Pi rotates through `session_switch` (no `session_start`); a repeated `session_start`
  /// for the current id (Pi `reload`) is idempotent (docs-ai 064.010).
  @Test func ompSessionSwitchRotatesTheManagedSessionAndDelayedStopsAreRejected() throws {
    let fixture = makeFixture()
    let table = AgentNativeHookDecoder.nativeEvents(for: .omp)
    let caller = try registerRelayedRuntime(.omp, table: table, fixture: fixture)
    func hook(_ nativeEvent: String, session: String) -> AgentNativeHookInput {
      AgentNativeHookInput(
        runtime: .omp,
        token: "token-relayed",
        signal: AgentNativeHookSignal(
          event: table[nativeEvent]!,
          nativeEvent: nativeEvent,
          cwd: "/tmp/agent-observation",
          sessionID: session
        )
      )
    }

    #expect(fixture.manager.recordAgentNativeHook(hook("session_start", session: "S1"), caller: caller) == .current)
    #expect(fixture.manager.recordAgentNativeHook(hook("session_stop", session: "S1"), caller: caller) == .current)
    var channel = try #require(fixture.manager.agentSignalsPayload(surfaceID: fixture.surfaceID).channels.first)
    #expect(channel.source == "hook_omp")
    #expect(channel.state == .verifiedLive)
    #expect(channel.sessionID == "S1")
    #expect(channel.events.contains(.turnEnded))

    // `/new`: a single `session_switch` carries the new id.
    #expect(fixture.manager.recordAgentNativeHook(hook("session_switch", session: "S2"), caller: caller) == .current)
    channel = try #require(fixture.manager.agentSignalsPayload(surfaceID: fixture.surfaceID).channels.first)
    #expect(channel.sessionID == "S2")
    #expect(channel.state == .verifiedLive)
    #expect(fixture.manager.recordAgentNativeHook(hook("session_stop", session: "S1"), caller: caller) == nil)
    #expect(fixture.manager.recordAgentNativeHook(hook("session_stop", session: "S2"), caller: caller) == .current)

    // Re-announcing the current id is idempotent, never a rotation.
    #expect(fixture.manager.recordAgentNativeHook(hook("session_start", session: "S2"), caller: caller) == .current)
    channel = try #require(fixture.manager.agentSignalsPayload(surfaceID: fixture.surfaceID).channels.first)
    #expect(channel.sessionID == "S2")
    #expect(channel.state == .verifiedLive)
  }

  /// The display never shows this short turn, so only the hook ends the text of the person (docs-ai 103.042).
  @Test func theHookOfAShortTurnEndsTheTextOfThePerson() throws {
    let fixture = makeFixture()
    let table = AgentNativeHookDecoder.nativeEvents(for: .claude)
    let caller = try registerRelayedRuntime(.claude, table: table, fixture: fixture)
    fixture.state.surfaceAgentStates[fixture.surfaceID]?.state = .idle
    func stop(_ turn: String, startedAt: Date) -> AgentSignalBinding? {
      let signal = AgentNativeHookSignal(
        event: .turnEnded, nativeEvent: "Stop", cwd: "/tmp/agent-observation", sessionID: "S1", turnID: turn)
      let hook = LocalProcessGeneration(pid: 1, startedAt: startedAt)
      return fixture.manager.recordAgentNativeHook(
        AgentNativeHookInput(runtime: .claude, token: "token-relayed", signal: signal),
        caller: CallerPane(
          worktreeID: caller.worktreeID, surfaceID: caller.surfaceID, processAncestry: caller.processAncestry + [hook]))
    }
    func textTime() -> Date? { fixture.state.turnAuthors[fixture.surfaceID]?.textTime }

    #expect(stop("1", startedAt: .now) == .current)
    fixture.state.notePersonSubmit(hadText: true, surfaceID: fixture.surfaceID)
    // A second report of the turn before the text ends nothing.
    #expect(stop("1", startedAt: .now + 1) == .current)
    #expect(textTime() != nil)
    #expect(stop("2", startedAt: .now + 1) == .current)
    #expect(textTime() == nil)
  }

  /// OpenCode declares no SessionStart (its session is created lazily and `/new` / resume emit
  /// nothing), so like Codex the first ordinary event verifies and a new id rotates.
  @Test func opencodeIsNonAnnouncingSoTheFirstIdleVerifiesAndANewSessionRotates() throws {
    let fixture = makeFixture()
    let table = AgentNativeHookDecoder.nativeEvents(for: .opencode)
    let caller = try registerRelayedRuntime(.opencode, table: table, fixture: fixture)
    func hook(_ nativeEvent: String, session: String) -> AgentNativeHookInput {
      AgentNativeHookInput(
        runtime: .opencode,
        token: "token-relayed",
        signal: AgentNativeHookSignal(
          event: table[nativeEvent]!,
          nativeEvent: nativeEvent,
          cwd: "/tmp/agent-observation",
          sessionID: session
        )
      )
    }

    #expect(fixture.manager.recordAgentNativeHook(hook("session.idle", session: "ses_1"), caller: caller) == .current)
    var channel = try #require(fixture.manager.agentSignalsPayload(surfaceID: fixture.surfaceID).channels.first)
    #expect(channel.source == "hook_opencode")
    #expect(channel.state == .verifiedLive)
    #expect(channel.sessionID == "ses_1")
    #expect(!channel.events.contains(.sessionStart))
    #expect(
      fixture.manager.recordAgentNativeHook(hook("permission.asked", session: "ses_1"), caller: caller) == .current)

    #expect(fixture.manager.recordAgentNativeHook(hook("session.idle", session: "ses_2"), caller: caller) == .current)
    channel = try #require(fixture.manager.agentSignalsPayload(surfaceID: fixture.surfaceID).channels.first)
    #expect(channel.sessionID == "ses_2")
    #expect(channel.state == .verifiedLive)
    #expect(fixture.manager.recordAgentNativeHook(hook("session.idle", session: "ses_1"), caller: caller) == nil)
  }

  /// A local launch's managed hook never vouches for an agent on another origin: when the
  /// pane's process becomes remote, the hook is revoked and its evidence leaves the epoch.
  @Test func remoteOriginRevokesTheLocalManagedHook() throws {
    let fixture = makeFixture()
    let table = AgentNativeHookDecoder.nativeEvents(for: .omp)
    let caller = try registerRelayedRuntime(.omp, table: table, fixture: fixture)
    let start = AgentNativeHookInput(
      runtime: .omp,
      token: "token-relayed",
      signal: AgentNativeHookSignal(
        event: table["session_start"]!, nativeEvent: "session_start", cwd: "/tmp/agent-observation",
        sessionID: "S1")
    )
    #expect(fixture.manager.recordAgentNativeHook(start, caller: caller) == .current)
    let epoch = try #require(fixture.manager.agentEvidenceEpochForTesting(surfaceID: fixture.surfaceID))

    let remote = ProcessRef.remote(
      RemoteProcessRef(
        connection: ConnectionKey(user: "onevcat", hostname: "mini.local"), bootID: "boot", pid: getpid(),
        startToken: "t1"))
    let remoteState = PaneAgentState(
      detectedAgent: .omp, agentProcess: remote, launchProcess: remote, state: .working)
    fixture.state.surfaceAgentStates[fixture.surfaceID] = remoteState
    fixture.state.emitAgentEntry(surfaceID: fixture.surfaceID, tabId: fixture.tabID, state: remoteState)

    #expect(fixture.manager.agentEvidenceEpochForTesting(surfaceID: fixture.surfaceID) != epoch)
    #expect(fixture.manager.agentSignalsPayload(surfaceID: fixture.surfaceID).channels.isEmpty)
    #expect(fixture.manager.recordAgentNativeHook(start, caller: caller) == nil)
  }

  @Test func hookBeforeProcessDetectionIsBuffered() throws {
    let fixture = makeFixture()
    let table = AgentNativeHookDecoder.nativeEvents(for: .omp)
    let caller = try registerRelayedRuntime(.omp, table: table, fixture: fixture, detected: false)
    let input = AgentNativeHookInput(
      runtime: .omp, token: "token-relayed",
      signal: AgentNativeHookSignal(
        event: table["session_start"]!, nativeEvent: "session_start", cwd: "/tmp/agent-observation",
        sessionID: "S1"))
    #expect(fixture.manager.recordAgentNativeHook(input, caller: caller) == .unbound)
  }

  /// An agent that ends before a probe sees it has no entry whose removal would revoke the hook. An agent that the
  /// pane shows is the successor, and keeps its own hook.
  @Test(arguments: [false, true]) func theEndOfAnUnseenLaunchRevokesItsHook(isSeen: Bool) throws {
    let fixture = makeFixture()
    let table = AgentNativeHookDecoder.nativeEvents(for: .omp)
    let caller = try registerRelayedRuntime(.omp, table: table, fixture: fixture, detected: isSeen)
    fixture.state.onLaunchedAgentEnded?(fixture.surfaceID)
    let input = AgentNativeHookInput(
      runtime: .omp, token: "token-relayed",
      signal: AgentNativeHookSignal(
        event: table["session_start"]!, nativeEvent: "session_start", cwd: "/tmp/agent-observation",
        sessionID: "S1"))
    #expect(fixture.manager.recordAgentNativeHook(input, caller: caller) == (isSeen ? .current : nil))
  }

  /// Register a single-process relayed runtime (Pi family, OpenCode TUI) on the fixture's pane
  /// and return the exact caller the bridge would present.
  private func registerRelayedRuntime(
    _ runtime: AgentProfileRuntime,
    table: [String: AgentSignalEvent],
    fixture: Fixture, detected: Bool = true
  ) throws -> CallerPane {
    let launchPID = getpid()
    let launchStartedAt = try #require(ProcessDetection.processStartDate(pid: launchPID))
    let hookRuntime = try #require(AgentNativeHookRuntime(rawValue: runtime.rawValue))
    let registration = AgentHookLaunchRegistration(
      token: "token-relayed",
      runtime: hookRuntime,
      launchCWD: URL(filePath: "/tmp/agent-observation", directoryHint: .isDirectory),
      nativeEvents: table,
      coveredEvents: Array(Set(table.values)).sorted { $0.rawValue < $1.rawValue },
      forwardingRecord: nil
    )
    let plan = AgentProfileLaunchPlan(
      profileID: UUID(),
      profileName: runtime.rawValue,
      runtime: runtime,
      invocation: AgentInvocation(executable: runtime.rawValue, arguments: []),
      hookRegistration: registration,
      commandEnvironment: [],
      placement: .tab,
      splitDirection: .right,
      surfaceEnvironment: [:],
      dedicatedHome: nil
    )
    #expect(fixture.state.onAgentProfileSurfacePrepared?(fixture.surfaceID, plan) == true)
    if detected {
      let paneState = PaneAgentState(
        detectedAgent: runtime.agent,
        agentProcess: .local(launchPID),
        launchProcess: .local(launchPID),
        state: .working
      )
      fixture.state.surfaceAgentStates[fixture.surfaceID] = paneState
      fixture.state.emitAgentEntry(surfaceID: fixture.surfaceID, tabId: fixture.tabID, state: paneState)
    }
    return CallerPane(
      worktreeID: "/tmp/agent-observation",
      surfaceID: fixture.surfaceID,
      processAncestry: [LocalProcessGeneration(pid: launchPID, startedAt: launchStartedAt)]
    )
  }

  private struct Fixture {
    let manager: WorktreeTerminalManager
    let state: WorktreeTerminalState
    let tabID: TerminalTabID
    let surfaceID: UUID
  }

  private func makeFixture(
    bufferCapacity: Int = 64,
    dispatchStore: AgentDispatchStore = AgentDispatchStore()
  ) -> Fixture {
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      agentObservationBufferCapacity: bufferCapacity,
      agentDispatchStore: dispatchStore,
      skipsSurfaceCreationForTesting: true
    )
    let worktree = Worktree(
      id: "/tmp/agent-observation",
      name: "agent-observation",
      detail: "",
      workingDirectory: URL(fileURLWithPath: "/tmp/agent-observation"),
      repositoryRootURL: URL(fileURLWithPath: "/tmp/agent-observation")
    )
    let state = manager.state(for: worktree)
    let tabID = state.createTab()!
    let surfaceID = state.focusedSurfaceId(in: tabID)!
    return Fixture(manager: manager, state: state, tabID: tabID, surfaceID: surfaceID)
  }

  /// Detects a working Codex in the fixture pane, owned by the test host process.
  private func runningCodexPane(_ fixture: Fixture, sessionID: String) throws -> LocalProcessGeneration {
    let generation = LocalProcessGeneration(
      pid: getpid(), startedAt: try #require(ProcessDetection.processStartDate(pid: getpid())))
    var pane = PaneAgentState(detectedAgent: .codex, agentProcess: .local(getpid()), state: .working)
    pane.session = AgentSession(id: sessionID, transcriptPath: nil, source: .openFile, confidence: .exact)
    fixture.state.surfaceAgentStates[fixture.surfaceID] = pane
    return generation
  }

  private func dispatchTarget(_ fixture: Fixture) -> TabResolvedTarget {
    TabResolvedTarget(
      worktreeID: "/tmp/agent-observation", worktreeName: "agent-observation",
      worktreePath: "/tmp/agent-observation", worktreeRootPath: "/tmp/agent-observation", worktreeKind: "git",
      tabID: fixture.tabID.rawValue.uuidString, tabTitle: "Codex", tabSelected: true,
      paneID: fixture.surfaceID.uuidString, paneTitle: "Codex", paneCWD: "/tmp/agent-observation", paneFocused: true)
  }

  private func registerCoalescingTask() async {
    for _ in 0..<10 { await Task.yield() }
  }

  private func makeSignal(detail: String? = nil) -> AgentSignal {
    AgentSignal(
      kind: .turnEnded,
      source: .cooperativeCLI,
      confidence: .exact,
      timestamp: Date(timeIntervalSince1970: 1_000),
      sessionID: "session-1",
      detail: detail,
      claimedOrigin: nil
    )
  }

  /// A live child of the test host standing in for an engine process the
  /// launched agent forked; generation checks need real start dates.
  private func makeEngineChild() throws -> Process {
    let process = Process()
    process.executableURL = URL(filePath: "/bin/sleep")
    process.arguments = ["30"]
    try process.run()
    return process
  }
}

extension AgentObservationTests {
  @Test(arguments: [true, false])
  func messageActivationAndDispatchCanFinishIndependently(dispatchFirst: Bool) throws {
    let fixture = makeFixture()
    _ = try runningCodexPane(fixture, sessionID: "worker")
    let target = dispatchTarget(fixture)
    let manager = fixture.manager
    let pane = fixture.surfaceID
    let bridge = LiveWorkflowActivationBridge(terminalManager: manager, resolveTarget: { _ in target })
    let task = try manager.issueAgentDispatch(boundTo: target).record.id
    let step = try bridge.openMessageActivation(surfaceID: pane).get()
    #expect(task != step)
    #expect(manager.pendingAgentDispatchSnapshot(surfaceID: pane)?.record.id == task)
    #expect(throws: AgentDispatchStoreError.surfacePending) {
      try manager.issueAgentDispatch(boundTo: target)
    }
    guard case .failure(.roleBusy) = bridge.openMessageActivation(surfaceID: pane) else {
      Issue.record("A second step acquired the same pane")
      return
    }
    if !dispatchFirst {
      bridge.completeActivation(dispatchID: step, summary: "step")
      #expect(manager.agentDispatchSnapshot(dispatchID: task)?.record.state == .pending)
    }
    let result = try manager.completeAgentDispatch(surfaceID: pane, outcome: .succeeded, summary: "task")
    #expect(result.snapshot.record.id == task)
    if dispatchFirst {
      #expect(manager.agentDispatchSnapshot(dispatchID: step)?.record.state == .pending)
      bridge.completeActivation(dispatchID: step, summary: "step")
    }
    #expect(manager.agentDispatchSnapshot(dispatchID: step)?.record.state == .completed)
    let retry = try manager.completeAgentDispatch(surfaceID: pane, outcome: .succeeded, summary: "task")
    #expect(retry.replayed && retry.snapshot.record.id == task)
  }
}
