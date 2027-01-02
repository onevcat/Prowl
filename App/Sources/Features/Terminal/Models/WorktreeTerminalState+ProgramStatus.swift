import Foundation

private let agentDetectionLogger = ProwlLogger("AgentDetection")

/// OSC 7501 program status inside the terminal owner (docs-ai 079 slice 2).
///
/// The record store belongs to the surface; the coordinator receives snapshots of
/// it. A report for a bound agent is pushed straight through the coordinator and
/// published in the same main-thread turn; a report for an unbound pane only wakes
/// the probe. `COMMAND_FINISHED` (OSC 133 D, from the shell) is exit evidence for
/// every agent: it wakes a cache-bypassing probe whose single miss releases the entry.
struct ProgramStatusOrigin: Equatable {
  let origin: ProcessOrigin
  /// When this origin replaced another one; nil for the surface's first origin.
  let since: Date?
}

extension WorktreeTerminalState {
  /// What the fresh probe after a `COMMAND_FINISHED` found.
  enum CommandFinishedOutcome: Equatable {
    /// The same launch is still in the foreground (a nested shell's prompt returned,
    /// or an engine child was replaced under a live launcher): nothing changes.
    case sameOwner
    /// No agent: the entry is released and the live records that existed at the D go.
    case released
    /// A successor launch started before the probe ran: the finished owner's launch
    /// context is retired like a release, and only the predecessor's records go.
    case successor
  }

  static func commandFinishedOutcome(
    identified: IdentifiedAgentProcess?,
    previous: PaneAgentState,
    isLiveAncestor: (_ ancestor: ProcessRef, _ descendant: ProcessRef) -> Bool
  ) -> CommandFinishedOutcome {
    guard let identified else { return .released }
    guard previous.detectedAgent != nil, previous.launchProcess != nil else { return .successor }
    let launch = PaneAgentState.retainedLaunchProcess(
      identifiedLaunch: identified.launchProcess,
      identifiedProcess: identified.process.ref,
      previous: previous,
      isLiveAncestor: isLiveAncestor
    )
    return launch == previous.launchProcess ? .sameOwner : .successor
  }

  /// The schedule after one tick: a verified producer's eligible root slows the loop
  /// to the delegated cadence; everything else is unchanged.
  static func nextSchedule(
    _ schedule: AgentDetectionSchedule, hasAgent: Bool, delegated: Bool, now: Date
  ) -> AgentDetectionSchedule {
    guard hasAgent else { return schedule.observedNoAgent(now: now) }
    return delegated ? schedule.observedDelegatedAgent(now: now) : schedule.observedAgent(now: now)
  }

  func handleProgramStatus(_ report: GhosttyProgramStatusReport, surfaceID: UUID, now: Date = Date()) {
    // A remote launch's completion marker is not a program status (docs-ai 084 C3b).
    if handleRemoteLaunchMarker(report, surfaceID: surfaceID, now: now) { return }
    var store = programStatusStoresBySurface[surfaceID] ?? ProgramStatusRecordStore()
    store.apply(report, arrivedAt: now)
    programStatusStoresBySurface[surfaceID] = store
    // Retained for undo: the process keeps running and the protocol has no
    // heartbeat, so the store stays fed while publication is suppressed.
    guard surfaces[surfaceID] != nil else { return }
    guard let coordinator = agentDetectionCoordinators[surfaceID], coordinator.boundAgent != nil else {
      // Pi reports within 10 ms of the query echo, before the first probe ran.
      wakeAgentDetection(forSurfaceID: surfaceID)
      return
    }
    switch coordinator.receive(programStatus: store) {
    case .decision(let decision):
      publishDecision(surfaceID: surfaceID, decision: decision, now: now)
    case .withdrawn:
      // The last published state stands until an observe that starts now completes
      // with a fresh screen read and a fresh provider sample.
      wakeAgentDetection(forSurfaceID: surfaceID)
    case .none:
      break
    }
  }

  /// The shell's prompt returned (OSC 133 D). With a detected agent the probe is woken
  /// with its cache bypassed and the store waits for the probe's verdict; otherwise the
  /// protocol's new-prompt rule applies to the store at once.
  func noteCommandFinishedForAgentDetection(surfaceID: UUID) {
    let revision = programStatusStoresBySurface[surfaceID]?.revision ?? 0
    guard surfaces[surfaceID] != nil, surfaceAgentStates[surfaceID]?.detectedAgent != nil else {
      programStatusStoresBySurface[surfaceID]?.commandFinished(upTo: revision)
      endUnseenLaunch(surfaceID: surfaceID)
      return
    }
    pendingCommandFinishedBySurface[surfaceID] = PendingCommandFinished(storeRevision: revision)
    if agentExitHandoffBySurface[surfaceID] == nil { agentExitHandoffBySurface[surfaceID] = AgentExitHandoff() }
    agentDetectionFreshProbeRequests.insert(surfaceID)
    wakeAgentDetection(forSurfaceID: surfaceID)
  }

  /// The launch is the first command of its pane. An agent that fails at once can end before a probe sees it, and then
  /// no release reports the end.
  private func endUnseenLaunch(surfaceID: UUID) {
    guard launchProfilesBySurface.removeValue(forKey: surfaceID) != nil else { return }
    onLaunchedAgentEnded?(surfaceID)
  }

  /// Applies the fresh probe's verdict to the store and, for a successor, retires the
  /// finished owner's launch context exactly as a release would.
  func applyCommandFinished(_ pending: PendingCommandFinished, identified: IdentifiedAgentProcess?, surfaceID: UUID) {
    let previous = surfaceAgentStates[surfaceID] ?? PaneAgentState()
    let outcome = Self.commandFinishedOutcome(
      identified: identified, previous: previous, isLiveAncestor: Self.processIsLiveAncestor)
    switch outcome {
    case .sameOwner:
      // A later `command_finished` still waits for its own probe, and keeps the held title.
      if pendingCommandFinishedBySurface[surfaceID] == nil {
        agentExitHandoffBySurface.removeValue(forKey: surfaceID)
      }
      return
    case .successor:
      // The successor brands the tab when this tick commits it.
      agentExitHandoffBySurface.removeValue(forKey: surfaceID)
      removeAgentEntryIfNeeded(surfaceID: surfaceID)
    case .released:
      applyAgentExitCommandIcon(surfaceID: surfaceID)
    }
    programStatusStoresBySurface[surfaceID]?.commandFinished(upTo: pending.storeRevision)
  }

  /// Surfaces freed after the undo window, or closed for good.
  func dropProgramStatusStores(forSurfaceIDs surfaceIDs: [UUID]) {
    for surfaceID in surfaceIDs {
      programStatusStoresBySurface.removeValue(forKey: surfaceID)
      programStatusUnmappedAppsLoggedBySurface.removeValue(forKey: surfaceID)
      programStatusOriginBySurface.removeValue(forKey: surfaceID)
      remoteFenceHistoryBySurface.removeValue(forKey: surfaceID)
      remoteConsentAskedSSHBySurface.removeValue(forKey: surfaceID)
    }
  }

  /// Records the identified agent's origin and returns the surface's origin fence: the
  /// moment the current origin replaced another one, or nil while the surface has seen
  /// one origin only. A probe gap keeps the last origin. `now` is when the probe that saw
  /// the change returned, so reports that arrived before that confirmation (also those
  /// that landed while the probe ran) are left out; the screen decides until the next report.
  func noteAgentOrigin(_ identified: IdentifiedAgentProcess?, surfaceID: UUID, now: Date) -> Date? {
    let previous = programStatusOriginBySurface[surfaceID]
    guard let origin = identified?.process.ref.origin else { return previous?.since }
    guard let previous else {
      programStatusOriginBySurface[surfaceID] = ProgramStatusOrigin(origin: origin, since: nil)
      return nil
    }
    guard previous.origin != origin else { return previous.since }
    programStatusOriginBySurface[surfaceID] = ProgramStatusOrigin(origin: origin, since: now)
    return now
  }

  /// New producers show up in dogfooding logs: a root record whose `app` is not the
  /// bound agent's is reported once per surface and app. A known producer's record
  /// left on a pane with no agent (its process exited, or the probe has not bound it
  /// yet) is not news.
  func logUnmappedProgramStatusAppIfNeeded(surfaceID: UUID, agent: DetectedAgent?) {
    guard let store = programStatusStoresBySurface[surfaceID], let root = store.root,
      let app = store.app(of: root), app != agent?.programStatusApp,
      agent != nil || !DetectedAgent.allCases.contains(where: { $0.programStatusApp == app }),
      programStatusUnmappedAppsLoggedBySurface[surfaceID]?.contains(app) != true
    else { return }
    programStatusUnmappedAppsLoggedBySurface[surfaceID, default: []].insert(app)
    logProgramStatus(
      "[ProgramStatus] surface=\(surfaceID.uuidString.prefix(8)) program status present,"
        + " app=\(app) unmapped (agent=\(agent?.rawValue ?? "none"))")
  }

  func logProgramStatus(_ message: String) {
    if let programStatusLogForTesting {
      programStatusLogForTesting(message)
    } else {
      agentDetectionLogger.debug(message)
    }
  }

  func makeAgentDetectionCoordinator(surfaceID: UUID) -> AgentDetectionCoordinator {
    if let programStatusSupportForTesting {
      return AgentDetectionCoordinator(surfaceID: surfaceID, support: programStatusSupportForTesting)
    }
    return AgentDetectionCoordinator(surfaceID: surfaceID)
  }

  // MARK: Publication

  /// The pushed half of `detectAgentState`'s tail: state, decision, seen flag, and
  /// `lastChangedAt` are merged into the current pane state; session, pid, launch
  /// observation, and profile metadata are untouched.
  func publishDecision(surfaceID: UUID, decision: AgentStateDecision, now: Date = Date()) {
    guard let previous = surfaceAgentStates[surfaceID], previous.detectedAgent != nil,
      let tabId = tabId(containing: surfaceID)
    else { return }
    var next = previous
    next.state = decision.state
    next.decision = decision
    next.seen = resolvedSeen(surfaceID, previous: previous, decision: decision)
    next.lastChangedAt = previous.state != decision.state ? now : previous.lastChangedAt
    commitAgentState(next, previous: previous, surfaceID: surfaceID, tabId: tabId)
  }

  func commitAgentState(_ next: PaneAgentState, previous: PaneAgentState, surfaceID: UUID, tabId: TerminalTabID) {
    guard next != previous else { return }
    surfaceAgentStates[surfaceID] = next
    if previous.isBusy, !next.isBusy {
      turnAuthors[surfaceID]?.turnEnded()
      answerHandOvers[surfaceID]?.turnEnded(isTextOver: turnAuthors[surfaceID]?.textTime == nil)
    }
    if !previous.isBusy, next.isBusy {
      askingTurns.removeValue(forKey: surfaceID)
      answerHandOvers[surfaceID]?.turnStarted(isTextOver: turnAuthors[surfaceID]?.textTime == nil)
      if turnAuthors[surfaceID]?.isUnknownInNextTurn == true { turnAuthors.removeValue(forKey: surfaceID) }
      turnAuthors[surfaceID]?.turnStarted()
    }
    if previous.state != .blocked, next.state == .blocked { beginMissionPrompt(surfaceID: surfaceID) }
    if previous.state == .blocked, next.state != .blocked { endMissionPrompt(surfaceID: surfaceID) }
    applyDetectedAgentIconIfNeeded(next, previous: previous, surfaceID: surfaceID, tabId: tabId)
    updateTabAgentBusyState(for: tabId)
    emitAgentEntry(surfaceID: surfaceID, tabId: tabId, state: next)
  }

  /// Done is a completed turn the user has not looked at. Every legacy path earns it
  /// on a busy → idle transition; an OSC decision earns it only for `done` and
  /// `error`, because `idle` is sent at mount, on interrupt, and on a session reset.
  /// The end of a quiet turn is no reminder, but it does not hide an earlier one.
  nonisolated static func resolvedSeen(
    previous: PaneAgentState, decision: AgentStateDecision, isViewed: Bool, isQuiet: Bool = false
  ) -> Bool {
    if isViewed { return true }
    if isQuiet { return previous.seen }
    guard previous.state == .working || previous.state == .blocked, decision.state == .idle else {
      return previous.seen
    }
    if case .programStatus(let reason) = decision.reason, !reason.earnsDoneBadge {
      return previous.seen
    }
    return false
  }

  func resolvedSeen(_ surfaceID: UUID, previous: PaneAgentState, decision: AgentStateDecision) -> Bool {
    Self.resolvedSeen(
      previous: previous, decision: decision, isViewed: isViewedSurface(surfaceID), isQuiet: isQuietTurn(surfaceID))
  }

  // MARK: Wake

  /// Ends the loop's current sleep, or marks the wake so the next sleep is skipped
  /// when the loop is mid-tick.
  func interruptAgentDetectionSleep(forSurfaceID surfaceID: UUID) {
    if let sleeper = agentDetectionSleepersBySurface.removeValue(forKey: surfaceID) {
      sleeper.task.cancel()
    } else if agentDetectionTasks[surfaceID] != nil {
      agentDetectionWakeRequests.insert(surfaceID)
    }
  }

  /// The loop's interruptible sleep. Cancellation of the loop cancels the sleeper too.
  /// Only the loop that registered a sleeper may unregister it: a restored surface
  /// can own a new loop before the old loop's last continuation runs.
  func sleepAgentDetection(forSurfaceID surfaceID: UUID, token: UInt64, interval: Duration) async {
    if agentDetectionWakeRequests.remove(surfaceID) != nil { return }
    let sleeper = Task { try await Task.sleep(for: interval) }
    agentDetectionSleepersBySurface[surfaceID] = AgentDetectionSleeper(token: token, task: sleeper)
    await withTaskCancellationHandler {
      _ = try? await sleeper.value
    } onCancel: {
      sleeper.cancel()
    }
    if agentDetectionSleepersBySurface[surfaceID]?.token == token {
      agentDetectionSleepersBySurface.removeValue(forKey: surfaceID)
    }
  }

  func clearAgentDetectionWakeState(forSurfaceID surfaceID: UUID) {
    agentDetectionSleepersBySurface.removeValue(forKey: surfaceID)?.task.cancel()
    agentDetectionWakeRequests.remove(surfaceID)
    agentDetectionFreshProbeRequests.remove(surfaceID)
    agentDetectionFullTickRequests.remove(surfaceID)
    agentDetectionSettleUntilBySurface.removeValue(forKey: surfaceID)
    pendingCommandFinishedBySurface.removeValue(forKey: surfaceID)
    agentExitHandoffBySurface.removeValue(forKey: surfaceID)
  }

  func probeForegroundJob(processGroupID: pid_t?, childPID: pid_t?, fresh: Bool) async -> ForegroundJob? {
    if let agentProcessProbeForTesting {
      return await agentProcessProbeForTesting(processGroupID, childPID, fresh)
    }
    return await AgentProcessProbe.shared.foregroundJob(
      processGroupID: processGroupID, childPID: childPID, bypassingCache: fresh)
  }
}
