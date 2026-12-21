import AppKit
import Foundation
import GhosttyKit

extension WorktreeTerminalState {
  func wakeAgentDetection(forSurfaceID surfaceID: UUID) {
    guard let view = surfaces[surfaceID],
      let tabId = tabId(containing: surfaceID)
    else {
      return
    }
    wakeAgentDetection(for: view, tabId: tabId)
  }

  /// A real wake (docs-ai 079): besides warming the schedule and starting the loop,
  /// it ends the loop's current sleep so a key press, a `COMMAND_FINISHED`, a report
  /// for an unbound pane, or an OSC withdrawal gets an immediate probe.
  func wakeAgentDetection(for view: GhosttySurfaceView, tabId: TerminalTabID, now: Date = Date()) {
    agentDetectionSchedules[view.id] = (agentDetectionSchedules[view.id] ?? .cold).warmed(now: now)
    if surfaceAgentStates[view.id] == nil {
      surfaceAgentStates[view.id] = PaneAgentState(lastChangedAt: now)
    }
    agentDetectionFullTickRequests.insert(view.id)
    agentDetectionSettleUntilBySurface[view.id] = now.addingTimeInterval(AgentDetectionSchedule.settleWindow)
    remotePaneTrackers[view.id]?.requestSoon()
    startAgentDetectionTaskIfNeeded(for: view, tabId: tabId)
    interruptAgentDetectionSleep(forSurfaceID: view.id)
  }

  func startAgentDetectionTaskIfNeeded(for view: GhosttySurfaceView, tabId: TerminalTabID) {
    guard agentDetectionTasks[view.id] == nil else { return }
    // A loop owns its surface's schedule and sleeper only while its token is current:
    // a close cancels the loop, and an undo can restore the same surface with a new
    // loop before the old one's last continuation has run.
    agentDetectionLoopCounter &+= 1
    let token = agentDetectionLoopCounter
    agentDetectionLoopTokens[view.id] = token
    agentDetectionTasks[view.id] = Task { @MainActor [weak self, weak view] in
      while !Task.isCancelled {
        guard let self, let view, self.surfaces[view.id] != nil,
          self.agentDetectionLoopTokens[view.id] == token
        else { return }
        let hasAgent = await self.detectAgentState(for: view, tabId: tabId)
        guard !Task.isCancelled, self.agentDetectionLoopTokens[view.id] == token else { return }
        let now = Date()
        // Titles land on the manager's own clock now, because a non-agent program
        // can strand one after this schedule goes cold. An entry cannot be
        // stranded that way: it exists only while a pane has a detected agent,
        // and that is exactly the condition keeping this loop warm. So the poll
        // stays the trailing flush here, and no second timer is needed.
        self.flushPendingAgentEntry(surfaceID: view.id, now: now)
        self.agentDetectionSchedules[view.id] = self.nextScheduleAfterTick(
          surfaceID: view.id, hasAgent: hasAgent, now: now)

        guard
          let interval = self.remoteAdjustedInterval(
            surfaceID: view.id, self.agentDetectionSchedules[view.id]?.nextInterval(now: now))
        else {
          self.finishColdAgentDetection(forSurfaceID: view.id)
          return
        }
        await self.sleepAgentDetection(forSurfaceID: view.id, token: token, interval: interval)
      }
    }
  }

  /// The schedule after one tick. A verified producer's eligible root delegates the
  /// next tick only while the probe keeps confirming the agent and no wake is settling:
  /// a miss leaves delegation so the remaining misses run on the active cadence, and a
  /// key press keeps it for the settle window so the frame it changes is read.
  func nextScheduleAfterTick(surfaceID: UUID, hasAgent: Bool, now: Date = Date()) -> AgentDetectionSchedule {
    let delegated =
      agentDetectionCoordinators[surfaceID]?.isDelegated == true
      && agentDetectionPresenceBySurface[surfaceID]?.consecutiveMisses == 0
      && !agentDetectionFullTickRequests.contains(surfaceID)
      && !isAgentDetectionSettling(surfaceID: surfaceID, now: now)
    return Self.nextSchedule(
      agentDetectionSchedules[surfaceID] ?? .cold, hasAgent: hasAgent, delegated: delegated, now: now)
  }

  /// A pane with a foreground `ssh` keeps ticking whatever the local schedule says: the
  /// host is probed only from ticks, and a remote agent can start without a key press here.
  /// A bound remote agent is ticked at least every second so two absent snapshots release it
  /// within the L0 budget.
  func remoteAdjustedInterval(surfaceID: UUID, _ interval: Duration?) -> Duration? {
    guard let tracker = remotePaneTrackers[surfaceID] else { return interval }
    let cap: Duration = .seconds(
      tracker.boundAgent != nil ? RemotePaneTracker.activeCadence : RemotePaneTracker.idleCadence)
    return min(interval ?? cap, cap)
  }

  /// Whether a wake still holds the surface on the active cadence; an expired window is
  /// dropped on the way out.
  func isAgentDetectionSettling(surfaceID: UUID, now: Date) -> Bool {
    guard let until = agentDetectionSettleUntilBySurface[surfaceID] else { return false }
    if until > now { return true }
    agentDetectionSettleUntilBySurface.removeValue(forKey: surfaceID)
    return false
  }

  func finishColdAgentDetection(forSurfaceID surfaceID: UUID) {
    agentDetectionTasks.removeValue(forKey: surfaceID)
    agentDetectionLoopTokens.removeValue(forKey: surfaceID)
    clearAgentDetectionWakeState(forSurfaceID: surfaceID)
    agentDetectionSchedules.removeValue(forKey: surfaceID)
    agentDetectionPresenceBySurface.removeValue(forKey: surfaceID)
    lastAgentDetectionDiagnosticsBySurface.removeValue(forKey: surfaceID)
    lastAgentScreenScanBySurface.removeValue(forKey: surfaceID)
    tmuxLocalScreenHashBySurface.removeValue(forKey: surfaceID)
    if surfaceAgentStates[surfaceID]?.detectedAgent == nil {
      surfaceAgentStates.removeValue(forKey: surfaceID)
    }
  }

  typealias RetainedSessionResolver =
    @MainActor (
      IdentifiedAgentProcess?, PaneAgentState, URL?, String, (surfaceID: UUID, configRoot: URL?)
    ) async -> (session: AgentSession?, missStreak: Int)

  func detectAgentState(
    for view: GhosttySurfaceView,
    tabId: TerminalTabID,
    resolveSession: RetainedSessionResolver? = nil,
    now: Date = Date()
  ) async -> Bool {
    let surfaceID = view.id
    let childPID = view.bridge.childPID()
    let processGroupID = view.bridge.foregroundProcessGroupID()
    let lifecycle = agentDetectionLifecycleBySurface[surfaceID] ?? 0
    // A `COMMAND_FINISHED` asked for a sample the probe cache cannot answer. Its mark
    // is taken with the request, before the probe suspends, so a second D that lands
    // during this sample keeps its own mark for its own fresh sample.
    let fresh = agentDetectionFreshProbeRequests.remove(surfaceID) != nil
    let finished = fresh ? pendingCommandFinishedBySurface.removeValue(forKey: surfaceID) : nil
    let job = await probeForegroundJob(processGroupID: processGroupID, childPID: childPID, fresh: fresh)
    // A close during the probe (even one undone since) retires this poll's verdict.
    guard surfaces[surfaceID] != nil, agentDetectionLifecycleBySurface[surfaceID] ?? 0 == lifecycle else {
      return false
    }

    let localIdentified = job.flatMap { identifyAgentInJob($0) }
    // A successor is confirmed when the probe returns, not when the poll began (as below).
    let remote = observeRemoteAgent(
      job: job, localIdentified: localIdentified, surfaceID: surfaceID, now: max(now, Date()))
    let identified = localIdentified ?? remote?.identified
    // The origin change is confirmed when the probe returns, not when the poll began:
    // a report that landed while the probe ran still belongs to the departed origin.
    let originFence = applyAgentOrigin(identified, surfaceID: surfaceID, now: max(now, Date()))
    let agent = updateAgentPresence(identified: identified, remote: remote, finished: finished, surfaceID: surfaceID)
    logUnmappedProgramStatusAppIfNeeded(surfaceID: surfaceID, agent: agent)

    let probe = AgentDetectionDiagnostic.Probe(
      tabId: tabId, childPID: childPID, processGroupID: processGroupID, job: job, identified: identified)
    guard let agent else {
      // Only log the moment we lose a previously detected agent; pre-agent
      // shells churn process lists every command and would otherwise spam.
      if surfaceAgentStates[surfaceID]?.detectedAgent != nil {
        logAgentDetectionDiagnostic(surfaceID: surfaceID, diagnostic: AgentDetectionDiagnostic(probe: probe))
      }
      removeAgentEntryIfNeeded(surfaceID: surfaceID)
      return false
    }

    var previous = surfaceAgentStates[surfaceID] ?? PaneAgentState(lastChangedAt: now)
    let capturedAt = ProcessInfo.processInfo.systemUptime
    let coordinator = agentDetectionCoordinators[surfaceID] ?? makeAgentDetectionCoordinator(surfaceID: surfaceID)
    agentDetectionCoordinators[surfaceID] = coordinator
    coordinator.programStatusOriginFence = originFence
    coordinator.remoteProgramStatusFence = remote?.programStatusFence
    let process = Self.processGeneration(identified)
    // The tick is delegated only while the schedule says so (a key press puts one full
    // tick back on the active schedule and keeps it there for the settle window) and the
    // probe confirmed the generation the authority was bound to: a miss or an engine
    // change gets a full acquisition.
    let delegated =
      coordinator.isDelegated && agentDetectionSchedules[surfaceID] == .delegated
      && !agentDetectionFullTickRequests.contains(surfaceID)
      && !isAgentDetectionSettling(surfaceID: surfaceID, now: now)
      && process != nil && process == coordinator.boundProcess
    if !delegated { agentDetectionFullTickRequests.remove(surfaceID) }
    let (activeText, detection) = pollScreen(for: view, surfaceID: surfaceID, agent: agent, delegated: delegated)
    let raw = detection.state
    guard surfaces[surfaceID] != nil else { return false }

    let iconLookupToken = identified?.iconLookupToken ?? previous.iconLookupToken ?? agent.iconLookupToken
    let workingDirectory = activeAgentWorkingDirectory(surfaceID: surfaceID)
    let (session, sessionMissStreak) = await (resolveSession ?? Self.resolveRetainedSession)(
      identified, previous, workingDirectory, activeText,
      (surfaceID, launchProfilesBySurface[surfaceID]?.configRoot(forDetected: agent))
    )
    // Re-check after the suspension: the pane may have been closed and its
    // agent state cleaned up while the resolver was doing file inspection;
    // writing below would resurrect a ghost Active Agents entry.
    guard surfaces[surfaceID] != nil, agentDetectionLifecycleBySurface[surfaceID] ?? 0 == lifecycle else {
      return false
    }
    // Acknowledgement can change while session inspection is suspended. Preserve it,
    // but discard this observation if any other state changed in the meantime.
    guard let current = surfaceAgentStates[surfaceID] else { return false }
    previous.seen = current.seen
    previous.lastChangedAt = current.lastChangedAt
    guard previous == current else { return true }

    guard
      let decision = await coordinator.observe(
        agent: agent, process: process, screen: detection,
        screenContentID: detection.state == .blocked ? activeText.hashValue : nil,
        capturedAt: capturedAt,
        configRoot: launchProfilesBySurface[surfaceID]?.configRoot(forDetected: agent),
        programStatus: programStatusStoresBySurface[surfaceID],
        delegated: delegated
      ), surfaces[surfaceID] != nil, agentDetectionLifecycleBySurface[surfaceID] ?? 0 == lifecycle,
      let latest = surfaceAgentStates[surfaceID]
    else { return false }
    previous.seen = latest.seen
    previous.lastChangedAt = latest.lastChangedAt
    guard previous == latest else { return true }
    // An OSC withdrawal publishes nothing by itself: only an observe whose capture
    // started after it may replace the last published state.
    if let withdrawnAt = coordinator.lastProgramStatusWithdrawalAt, capturedAt < withdrawnAt {
      return true
    }
    let stabilized = decision.state
    let launchObservation = resolvedLaunchObservation(identified: identified, previous: previous)
    let lastChangedAt = (previous.detectedAgent != agent || previous.state != stabilized) ? now : previous.lastChangedAt
    var next = PaneAgentState(
      detectedAgent: agent,
      // Presence holds keep the last known pid so a probe gap does not flap
      // the session to nil and back (the resolver re-binds on the next hit).
      agentProcess: identified?.process.ref ?? previous.agentProcess,
      launchProcess: resolvedLaunchProcess(identified: identified, previous: previous),
      launchObservation: launchObservation,
      session: session,
      iconLookupToken: iconLookupToken,
      fallbackState: raw,
      state: stabilized,
      seen: Self.resolvedSeen(previous: previous, decision: decision, isViewed: isViewedSurface(surfaceID)),
      lastChangedAt: lastChangedAt
    )
    next.sessionMissStreak = sessionMissStreak
    next.decision = decision
    next.remote = remoteContext(remote, origin: next.agentProcess?.origin, stabilized, surfaceID, now: now)
    // Limit logging to meaningful transitions - agent identity or
    // stabilized state changes. Raw oscillation and `seen` flips are
    // routine and would otherwise dominate the log stream.
    if previous.detectedAgent != agent || previous.state != stabilized {
      logAgentDetectionDiagnostic(
        surfaceID: surfaceID,
        diagnostic: AgentDetectionDiagnostic(
          probe: probe, retainedAgent: agent, raw: raw, reason: detection.reason, stabilized: stabilized)
      )
    }
    retireReplacedLocalLaunch(previous: previous, next: next, surfaceID: surfaceID)
    commitAgentState(next, previous: previous, surfaceID: surfaceID, tabId: tabId)
    return true
  }

  /// A shell without `COMMAND_FINISHED` gives no signal when the launched agent exits, and a
  /// probe can find the next agent before six misses release the entry. A new local launch
  /// root (an engine replaced under a live launcher keeps the old one) is then a successor:
  /// the launch identity ends here, as `applyCommandFinished` ends it for a successor.
  func retireReplacedLocalLaunch(previous: PaneAgentState, next: PaneAgentState, surfaceID: UUID) {
    guard let old = previous.launchProcess, let new = next.launchProcess, old != new,
      old.origin == .local, new.origin == .local,
      launchProfilesBySurface.removeValue(forKey: surfaceID) != nil
    else { return }
    onLaunchedAgentEnded?(surfaceID)
  }

  /// The screen half of one poll. A verified OSC 7501 root record decides the state,
  /// so the delegated tick does not read the screen at all: the last scan stands in
  /// as the raw state and as the resolver's text (docs-ai 079).
  /// The published remote context, nil for a local agent. Evidence decides the state only
  /// when the stabilized state is known and, inside tmux, a capture is fresh: the state
  /// machine keeps the last stable state for display when it is given an unknown.
  private func remoteContext(
    _ remote: RemotePaneTracker.Observation?, origin: ProcessOrigin?, _ stabilized: AgentRawState,
    _ surfaceID: UUID, now: Date
  ) -> RemoteAgentContext? {
    guard origin != .local else { return nil }
    let known = stabilized != .unknown && remotePaneTrackers[surfaceID]?.tmuxScreen() != .unavailable
    var context = remote?.context(now: now, stateKnown: known)
    let alias = remoteHostAlias(surfaceID: surfaceID)
    context?.hostAlias = alias
    context?.hostProfileID = alias == nil ? nil : remoteLaunchOriginBySurface[surfaceID]?.hostProfileID
    return context
  }

  private func pollScreen(
    for view: GhosttySurfaceView, surfaceID: UUID, agent: DetectedAgent, delegated: Bool
  ) -> (activeText: String, detection: AgentScreenDetection) {
    let lastScan = lastAgentScreenScanBySurface[surfaceID]
    if delegated {
      return (
        lastScan?.text ?? "",
        lastScan?.detection ?? AgentScreenDetection(state: .unknown, reason: .noRuleMatched)
      )
    }
    let localText = view.bridge.readActiveText() ?? ""
    if let tmuxScreen = remotePaneTrackers[surfaceID]?.tmuxScreen() {
      // Inside tmux the local screen is the tmux client's (status line, other panes, copy
      // mode); the agent's own screen is the capture. A local change still means the
      // capture is likely stale, so it asks for a probe now.
      let localHash = localText.hashValue
      if tmuxLocalScreenHashBySurface.updateValue(localHash, forKey: surfaceID) != localHash {
        remotePaneTrackers[surfaceID]?.requestRefreshForScreenChange()
      }
      guard case .capture(let text) = tmuxScreen else {
        // No fresh capture: nothing the cache holds may answer a condition either.
        let unknown = AgentScreenDetection(state: .unknown, reason: .noRuleMatched)
        lastAgentScreenScanBySurface[surfaceID] = AgentScreenScan(agent: agent, text: "", detection: unknown)
        return ("", unknown)
      }
      return (text, cachedScreenDetection(forSurfaceID: surfaceID, agent: agent, text: text))
    }
    tmuxLocalScreenHashBySurface.removeValue(forKey: surfaceID)
    let activeText = localText
    // Reuse the previous scan while the screen and detected agent are unchanged.
    // A live-but-idle agent is polled every 300 ms and `detectState` re-splits,
    // lowercases, and scans the whole screen each time; skipping that for
    // identical text is the bulk of steady-state detection cost.
    let scan = cachedScreenDetection(forSurfaceID: surfaceID, agent: agent, text: activeText)
    return (
      activeText,
      Self.corroboratedScreenDetection(scan, agent: agent, title: view.bridge.state.title)
    )
  }

  private static func processGeneration(_ identified: IdentifiedAgentProcess?) -> AgentProcessGeneration? {
    switch identified?.process.ref {
    case .local(let pid):
      ProcessDetection.processStartDate(pid: pid).map { .local(pid: pid, startedAt: $0) }
    case .remote(let remote):
      .remote(remote)
    case .unprobedRemote(let ssh):
      .unprobedRemote(ssh)
    case nil:
      nil
    }
  }

  /// Launch context (the Profile and its config root) belongs to the launch process and
  /// survives an engine replacement. A Profile launch runs on this Mac, so an agent whose
  /// launch is on another origin is a different launch and must not wear it.
  private func retireLocalLaunchContextForRemoteLaunch(identified: IdentifiedAgentProcess?, surfaceID: UUID) {
    guard let identified, identified.launchProcess.origin != .local,
      launchProfilesBySurface.removeValue(forKey: surfaceID) != nil
    else { return }
    onLaunchedAgentEnded?(surfaceID)
  }

  /// The pane's presence after one probe. A remote agent is identified on every tick while
  /// its tracker holds it; the tracker releases it by the snapshot rule (docs-ai 082, C3)
  /// instead of the local miss count, and a gone `ssh` releases it at once. A finished
  /// command (OSC 133 D) on a remote pane asks the host for a snapshot right away.
  private func updateAgentPresence(
    identified: IdentifiedAgentProcess?, remote: RemotePaneTracker.Observation?,
    finished: PendingCommandFinished?, surfaceID: UUID
  ) -> DetectedAgent? {
    var presence = agentDetectionPresenceBySurface[surfaceID] ?? AgentDetectionPresence()
    defer { agentDetectionPresenceBySurface[surfaceID] = presence }
    if remote != nil, finished != nil { remotePaneTrackers[surfaceID]?.requestSoon() }
    let previousIsRemote = surfaceAgentStates[surfaceID]?.agentProcess.map { $0.origin != .local } ?? false
    let releasesAtOnce = identified == nil && previousIsRemote
    let agent = presence.update(detectedAgent: identified?.agent, releaseOnMiss: finished != nil || releasesAtOnce)
    if let finished { applyCommandFinished(finished, identified: identified, surfaceID: surfaceID) }
    return agent
  }

  /// The remote side of one probe (docs-ai 082, L0): when no local agent is in the
  /// foreground but an `ssh` is, the pane's tracker for that `ssh` generation reports what
  /// the host shows. Anything else retires the tracker.
  private func observeRemoteAgent(
    job: ForegroundJob?, localIdentified: IdentifiedAgentProcess?, surfaceID: UUID, now: Date
  ) -> RemotePaneTracker.Observation? {
    let foregroundSSH = job.flatMap { localIdentified == nil ? Self.foregroundSSH($0) : nil }
    // A pane that Prowl opened in a remote folder needs no consent: adding the folder was
    // the consent (docs-ai 084 D2). The kill switch still applies.
    // A probe gap (no job read) changes no binding.
    let origin =
      job == nil
      ? remoteLaunchOriginBySurface[surfaceID].flatMap { $0.ssh == nil || $0.sessionEnded ? nil : $0 }
      : activeRemoteLaunchOrigin(surfaceID: surfaceID, foregroundSSH: foregroundSSH)
    switch remoteAgentDetectionMode(consent: origin == nil ? remoteAgentDetectionConsent : .enabled) {
    case .enabled:
      break
    case .disabled:
      retireRemotePaneTracker(surfaceID: surfaceID)
      setRemoteIndicator(nil, surfaceID: surfaceID)
      return nil
    case .awaitingConsent:
      retireRemotePaneTracker(surfaceID: surfaceID)
      setRemoteIndicator(nil, surfaceID: surfaceID)
      if let ssh = foregroundSSH {
        askRemoteAgentConsent(surfaceID: surfaceID, ssh: ssh)
      }
      return nil
    }
    let tracker: RemotePaneTracker
    if job != nil {
      guard let ssh = foregroundSSH else {
        // The `ssh` left the foreground: its next tracker starts a new interval.
        if let ssh = remotePaneTrackers[surfaceID]?.ssh {
          remoteFenceHistoryBySurface[surfaceID]?[ssh]?.leftForeground = true
        }
        retireRemotePaneTracker(surfaceID: surfaceID)
        reconcileRemoteIndicator(foregroundSSH: nil, observation: nil, surfaceID: surfaceID, now: now)
        return nil
      }
      tracker = remotePaneTracker(surfaceID: surfaceID, ssh: ssh, recipe: origin?.recipe)
    } else {
      // A probe gap (no job read) is not evidence of a foreground change: an existing
      // tracker keeps observing, and a missing one waits for the next real sample.
      guard let existing = remotePaneTrackers[surfaceID] else { return nil }
      tracker = existing
    }
    let active =
      surfaceAgentStates[surfaceID]?.detectedAgent != nil || isAgentDetectionSettling(surfaceID: surfaceID, now: now)
    let observation = bindUnprobedProducer(
      observation: tracker.observe(active: active, now: now), tracker: tracker, surfaceID: surfaceID)
    storeFenceHistory(tracker.fenceHistory, surfaceID: surfaceID)
    if job != nil {
      reconcileRemoteIndicator(
        foregroundSSH: tracker.ssh, observation: observation, surfaceID: surfaceID, now: now)
    }
    return observation
  }

  /// Sets the pane's label from a sample that read the foreground job (a probe gap changes
  /// nothing). It depends on no tracker, so a pane restored by Undo is reconciled too.
  /// - The foreground `ssh` with a resolved connection, or with a correlation issue: connected,
  ///   with that issue, so a pane without a listed agent still says why (L0-8).
  /// - Another (or pending) `ssh`, or a shell: the label of an earlier `ssh` goes. An
  ///   exited one leaves the ended marker for its duration; a suspended one leaves nothing.
  private func reconcileRemoteIndicator(
    foregroundSSH: LocalProcessGeneration?, observation: RemotePaneTracker.Observation?, surfaceID: UUID,
    now: Date
  ) {
    let current = surfaces[surfaceID]?.bridge.state.remoteIndicator
    if let foregroundSSH, let observation {
      let issue = RemotePaneIndicator.issue(
        observation.correlation, hostHidesShellEnvironment: observation.hostHidesShellEnvironment)
      if observation.connection != nil || issue != nil {
        let host =
          remoteHostAlias(surfaceID: surfaceID) ?? observation.connection?.label ?? String(localized: "Remote host")
        setRemoteIndicator(.connected(host: host, ssh: foregroundSSH, issue: issue), surfaceID: surfaceID)
        return
      }
    }
    switch current {
    case .connected(let host, let ssh, _) where ssh != foregroundSSH:
      let exited = ProcessDetection.processStartDate(pid: ssh.pid) != ssh.startedAt
      setRemoteIndicator(exited ? .ended(host: host, endedAt: now) : nil, surfaceID: surfaceID)
    case .ended where current?.showsEndedMarker(now: now) == false:
      setRemoteIndicator(nil, surfaceID: surfaceID)
    default:
      break
    }
  }

  func setRemoteIndicator(_ indicator: RemotePaneIndicator?, surfaceID: UUID) {
    guard let view = surfaces[surfaceID], view.bridge.state.remoteIndicator != indicator else { return }
    let now = Date()
    let spoken = RemoteAgentPresentation.paneAccessibility(view.bridge.state.remoteIndicator, now: now)
    view.bridge.state.remoteIndicator = indicator
    if let tabId = tabId(containing: surfaceID) { updateRemoteHosts(for: tabId) }
    // The pane's accessibility label and help carry the remote state; like a title change,
    // a change there is announced, or a focused VoiceOver user never hears it.
    if RemoteAgentPresentation.paneAccessibility(indicator, now: now) != spoken {
      if let poster = accessibilityPosterForTesting {
        poster(view, .titleChanged)
      } else {
        NSAccessibility.post(element: view, notification: .titleChanged)
      }
    }
  }

  /// The tab shows the hosts its panes reach; tree changes (moved or closed panes) refresh it
  /// through `updateRunningState`.
  func updateRemoteHosts(for tabId: TerminalTabID) {
    guard let tree = trees[tabId] else { return }
    var hosts: [String] = []
    for surface in tree.leaves() {
      if let host = surface.bridge.state.remoteIndicator?.connectedHost, !hosts.contains(host) {
        hosts.append(host)
      }
    }
    tabManager.updateRemoteHosts(tabId, hosts: hosts)
  }

  /// Keeps `history` for its `ssh` and drops the histories of `ssh` clients that exited.
  private func storeFenceHistory(_ history: RemoteFenceHistory, surfaceID: UUID) {
    var histories = remoteFenceHistoryBySurface[surfaceID] ?? [:]
    histories[history.ssh] = history
    if histories.count > 1 {
      histories = histories.filter { ssh, _ in
        ssh == history.ssh || ssh.isRunning
      }
    }
    remoteFenceHistoryBySurface[surfaceID] = histories
  }

  /// The degraded OSC-only binding (docs-ai 082, L0 item 9): with no probed agent, a
  /// verified producer's root record identifies the agent, and a later verified producer
  /// replaces it. Records before the tracker's `unprobedRecordFence` never acquire or
  /// confirm it.
  private func bindUnprobedProducer(
    observation: RemotePaneTracker.Observation, tracker: RemotePaneTracker, surfaceID: UUID
  ) -> RemotePaneTracker.Observation {
    var observation = observation
    let current = observation.identified
    let currentIsUnprobed = current.map { if case .unprobedRemote = $0.process.ref { true } else { false } } ?? false
    guard currentIsUnprobed || (current == nil && tracker.allowsUnprobedBinding) else { return observation }
    let fence = tracker.unprobedRecordFence
    if let producer = verifiedRootProducer(surfaceID: surfaceID, notBefore: fence), producer != current?.agent {
      observation.identified = tracker.bindUnprobed(producer)
    }
    guard let bound = observation.identified else { return observation }
    observation.programStatusFence = fence
    // OSC has no heartbeat: the bound producer's own last eligible report is the only
    // confirmation.
    observation.confirmedAt =
      verifiedRootProducer(surfaceID: surfaceID, notBefore: fence) == bound.agent
      ? programStatusStoresBySurface[surfaceID]?.root?.arrivedAt : nil
    return observation
  }

  /// The verified OSC 7501 producer whose root record arrived on this surface no earlier
  /// than `notBefore`, if any. "Verified" means its protocol behaviour was checked, not that
  /// the payload is authentic.
  private func verifiedRootProducer(surfaceID: UUID, notBefore: Date) -> DetectedAgent? {
    guard let store = programStatusStoresBySurface[surfaceID], let root = store.root, root.arrivedAt >= notBefore,
      let app = store.app(of: root),
      let agent = DetectedAgent.allCases.first(where: { $0.programStatusApp == app })
    else { return nil }
    let support = programStatusSupportForTesting ?? ProgramStatusSupport.level(for:)
    return support(agent) == .verified ? agent : nil
  }

  /// The pane's tracker for `ssh`, created (with the retained fence history) when the pane
  /// has none for that generation.
  /// A pane that Prowl opened in a remote folder gives its stored `recipe`; any other `ssh`
  /// is parsed from its command line.
  private func remotePaneTracker(
    surfaceID: UUID, ssh: (generation: LocalProcessGeneration, arguments: [String]), recipe: SSHConnectionRecipe?
  ) -> RemotePaneTracker {
    if let existing = remotePaneTrackers[surfaceID] {
      if existing.ssh == ssh.generation { return existing }
      // Another `ssh` is in front: the previous one left the foreground.
      remoteFenceHistoryBySurface[surfaceID]?[existing.ssh]?.leftForeground = true
    }
    retireRemotePaneTracker(surfaceID: surfaceID)
    let tracker = RemotePaneTracker(
      surfaceID: surfaceID, ssh: ssh.generation,
      invocation: recipe.map(SSHInvocation.supported)
        ?? SSHInvocation.parse(
          ssh.arguments, workingDirectory: ProcessDetection.currentDirectory(pid: ssh.generation.pid)),
      fenceHistory: remoteFenceHistoryBySurface[surfaceID]?[ssh.generation],
      source: remoteSnapshotSourceForTesting ?? .live,
      uptime: remoteUptimeForTesting ?? { ProcessInfo.processInfo.systemUptime }
    ) { [weak self] in
      self?.wakeAgentDetectionForRemoteSnapshot(surfaceID: surfaceID)
    }
    remotePaneTrackers[surfaceID] = tracker
    tracker.start()
    return tracker
  }

  /// The terminal's own foreground `ssh` and its arguments (without `argv[0]`), with the
  /// generation that its tracker belongs to. SSH started by Git, a file-transfer tool, or
  /// another SSH (ProxyJump or ProxyCommand) is a transport, not the pane's session.
  nonisolated static func foregroundSSH(
    _ job: ForegroundJob
  ) -> (generation: LocalProcessGeneration, arguments: [String])? {
    func isSSH(_ process: ForegroundProcess) -> Bool { process.argv0 == "ssh" || process.name == "ssh" }
    func hasTransportAncestor(_ process: ForegroundProcess) -> Bool {
      var parent = process.parentPID
      for _ in job.processes.indices {
        guard let pid = parent, let ancestor = job.processes.first(where: { $0.ref.namespacePID == pid }) else {
          return false
        }
        if isSSH(ancestor) || ["git", "scp", "sftp", "rsync"].contains(ancestor.argv0 ?? ancestor.name) {
          return true
        }
        parent = ancestor.parentPID
      }
      return false
    }
    for process in job.processes where isSSH(process) && !hasTransportAncestor(process) {
      guard let pid = process.ref.localPID, let arguments = process.arguments,
        let startedAt = ProcessDetection.processStartDate(pid: pid)
      else { continue }
      return (LocalProcessGeneration(pid: pid, startedAt: startedAt), Array(arguments.dropFirst()))
    }
    return nil
  }

  /// Asks once per `ssh` whether Prowl may open its own connection (docs-ai 082, L0 item 12).
  /// It only parses the command line: no `ssh -G`, no connection. An `ssh` outside the
  /// grammar would get no side channel, so it does not ask.
  private func askRemoteAgentConsent(
    surfaceID: UUID, ssh: (generation: LocalProcessGeneration, arguments: [String])
  ) {
    guard remoteConsentAskedSSHBySurface[surfaceID] != ssh.generation else { return }
    remoteConsentAskedSSHBySurface[surfaceID] = ssh.generation
    guard case .supported(let recipe) = SSHInvocation.parse(ssh.arguments) else { return }
    onRemoteAgentConsentNeeded?(surfaceID, recipe.destination)
  }

  /// Applies the stored answer. A change of mode runs one tick on every pane: a pane whose
  /// loop went cold while detection was off or waiting has nothing else to wake it, and its
  /// open `ssh` must be read (or let go) without a reconnect or a key press. A pane that
  /// gets a tracker keeps ticking (`remoteAdjustedInterval`); the others go cold again.
  func setRemoteAgentDetectionConsent(_ consent: RemoteAgentDetectionConsent) {
    guard remoteAgentDetectionConsent != consent else { return }
    let previousMode = remoteAgentDetectionMode
    remoteAgentDetectionConsent = consent
    guard remoteAgentDetectionMode != previousMode else { return }
    if remoteAgentDetectionMode == .enabled { remoteConsentAskedSSHBySurface.removeAll() }
    let now = Date()
    for (surfaceID, view) in surfaces {
      guard let tabId = tabId(containing: surfaceID) else { continue }
      // A cold pane has no state, and a tick cannot publish an agent without one.
      if surfaceAgentStates[surfaceID] == nil {
        surfaceAgentStates[surfaceID] = PaneAgentState(lastChangedAt: now)
      }
      startAgentDetectionTaskIfNeeded(for: view, tabId: tabId)
      interruptAgentDetectionSleep(forSurfaceID: surfaceID)
    }
  }

  func retireRemotePaneTracker(surfaceID: UUID) {
    remotePaneTrackers.removeValue(forKey: surfaceID)?.retire()
  }

  /// A snapshot arrived: run the next tick now, without the settle window a key press
  /// opens, so a steady probe cadence does not keep the pane on the active schedule.
  private func wakeAgentDetectionForRemoteSnapshot(surfaceID: UUID) {
    guard let view = surfaces[surfaceID], let tabId = tabId(containing: surfaceID) else { return }
    startAgentDetectionTaskIfNeeded(for: view, tabId: tabId)
    interruptAgentDetectionSleep(forSurfaceID: surfaceID)
  }

  /// Origin bookkeeping for one probe: retires launch context a remote launch cannot
  /// wear and returns the surface's OSC origin fence.
  private func applyAgentOrigin(_ identified: IdentifiedAgentProcess?, surfaceID: UUID, now: Date) -> Date? {
    retireLocalLaunchContextForRemoteLaunch(identified: identified, surfaceID: surfaceID)
    return noteAgentOrigin(identified, surfaceID: surfaceID, now: now)
  }

  /// Resolves the screen detection for `text`, reusing `cache` when it already
  /// holds a scan for the same `agent` and identical `text`. Returns the full
  /// detection and the scan to store back for the next call.
  ///
  /// `detectScreen` is a `nonisolated` pure function of the screen, so reusing
  /// its result for identical input is exactly equivalent to recomputing it.
  /// It runs inline (no `Task.detached`): the detached hop bought only allocator
  /// churn — over a long session each tick left a task stack + closure capture
  /// that never reached ARC, adding up to hundreds of MB of unreferenced
  /// allocations.
  nonisolated static func resolveScreenDetection(
    agent: DetectedAgent,
    text: String,
    cache: AgentScreenScan?
  ) -> (detection: AgentScreenDetection, scan: AgentScreenScan) {
    if let cache, cache.agent == agent, cache.text == text {
      return (cache.detection, cache)
    }
    let detection = agent.detectScreen(in: text)
    return (detection, AgentScreenScan(agent: agent, text: text, detection: detection))
  }

  /// Instance wrapper over `resolveScreenDetection` that reads and writes the
  /// per-surface memo, keeping `detectAgentState` concise at the call site.
  private func cachedScreenDetection(
    forSurfaceID surfaceID: UUID,
    agent: DetectedAgent,
    text: String
  ) -> AgentScreenDetection {
    let (detection, scan) = Self.resolveScreenDetection(
      agent: agent,
      text: text,
      cache: lastAgentScreenScanBySurface[surfaceID]
    )
    lastAgentScreenScanBySurface[surfaceID] = scan
    return detection
  }

  /// The screen verdict after the pane's own out-of-band evidence is applied.
  ///
  /// traecli animates a braille spinner into the terminal title while a turn runs
  /// and drops it when the turn settles, so the title is the one running mark the
  /// screen cannot lose: a long live-block header clipped to the pane width, a pane
  /// scrolled into history, and a mid-repaint frame all leave a settled-looking
  /// composer behind while the turn is still running (docs-ai 083). A lone Idle
  /// screen verdict must not settle such a turn — the pane would flip to Idle, and
  /// on an unviewed pane earn a spurious Done badge.
  ///
  /// Scoped to Idle: a screen verdict of Working, Blocked, or Unknown already
  /// carries its own meaning, and a dialog the screen reports stays reported.
  nonisolated static func corroboratedScreenDetection(
    _ detection: AgentScreenDetection,
    agent: DetectedAgent,
    title: String?
  ) -> AgentScreenDetection {
    guard agent == .trae, detection.state == .idle, traeTitleShowsRunningTurn(title) else {
      return detection
    }
    return AgentScreenDetection(state: .working, reason: .titleSpinner)
  }

  private func resolvedLaunchProcess(
    identified: IdentifiedAgentProcess?,
    previous: PaneAgentState
  ) -> ProcessRef? {
    PaneAgentState.retainedLaunchProcess(
      identifiedLaunch: identified?.launchProcess,
      identifiedProcess: identified?.process.ref,
      previous: previous,
      isLiveAncestor: Self.processIsLiveAncestor
    )
  }

  /// The local process tree is the only ancestry a pane can walk; a remote pair is
  /// never reported as a live ancestor.
  nonisolated static func processIsLiveAncestor(_ ancestor: ProcessRef, of descendant: ProcessRef) -> Bool {
    guard let ancestor = ancestor.localPID, let descendant = descendant.localPID else { return false }
    return processIsLiveAncestor(ancestor, of: descendant)
  }

  /// Walk the live process tree upward from `descendant` (bounded), reporting whether it still
  /// passes through `ancestor`. Used only when the identified launch root changed, so the cost
  /// is a short `proc_pidinfo` chain on a rare transition, never on the steady-state poll.
  nonisolated static func processIsLiveAncestor(_ ancestor: pid_t, of descendant: pid_t) -> Bool {
    var pid = descendant
    var hops = 0
    while pid > 1, hops < 32 {
      if pid == ancestor { return true }
      guard let info = ProcessDetection.processBSDInfo(pid: pid) else { return false }
      let parent = pid_t(info.pbi_ppid)
      if parent == pid { return false }
      pid = parent
      hops += 1
    }
    return pid == ancestor
  }

  private func resolvedLaunchObservation(
    identified: IdentifiedAgentProcess?,
    previous: PaneAgentState
  ) -> AgentLaunchObservation? {
    let observed = identified.flatMap { identified in
      identified.process.arguments.map {
        AgentRuntimeAdapterRegistry.observe(agent: identified.agent, arguments: $0)
      }
    }
    return PaneAgentState.retainedLaunchObservation(
      observed: observed,
      previous: previous,
      identified: identified?.process.ref
    )
  }

  private static func resolveRetainedSession(
    identified: IdentifiedAgentProcess?,
    previous: PaneAgentState,
    workingDirectory: URL?,
    activeText: String,
    context: (surfaceID: UUID, configRoot: URL?)
  ) async -> (session: AgentSession?, missStreak: Int) {
    var resolution = AgentSessionResolution(session: nil, isFresh: false)
    // Session stores are local files; a remote process has none that this Mac can read.
    if let local = identified?.local {
      resolution = await AgentSessionResolver.shared.resolve(
        identified: local,
        workingDirectory: workingDirectory,
        activeText: activeText,
        configRoot: context.configRoot,
        surfaceID: context.surfaceID
      )
    }
    return PaneAgentState.retainedSession(
      resolution: resolution,
      previous: previous,
      identified: identified?.process.ref
    )
  }

  func markAgentSeen(surfaceID: UUID) {
    // Focus bookkeeping can run while the window is inactive or before a tab is selected.
    guard isViewedSurface(surfaceID), var state = surfaceAgentStates[surfaceID], !state.seen else { return }
    state.seen = true
    state.lastChangedAt = Date()
    surfaceAgentStates[surfaceID] = state
    guard let tabId = tabId(containing: surfaceID) else { return }
    emitAgentEntry(surfaceID: surfaceID, tabId: tabId, state: state)
  }

  func removeAgentEntryIfNeeded(surfaceID: UUID) {
    guard surfaceAgentStates[surfaceID]?.detectedAgent != nil else { return }
    agentDetectionCoordinators.removeValue(forKey: surfaceID)?.invalidate()
    surfaceAgentStates[surfaceID] = PaneAgentState(lastChangedAt: Date())
    lastAgentScreenScanBySurface.removeValue(forKey: surfaceID)
    tmuxLocalScreenHashBySurface.removeValue(forKey: surfaceID)
    let hadPublishedEntry = lastEmittedAgentEntriesBySurface.removeValue(forKey: surfaceID) != nil
    // The launch identity lives exactly as long as the launched agent
    // (docs-ai 053/006): once the pane is a bare shell again, a manually
    // started agent is the user's own — default home, default account — and
    // must not wear the profile's name or config root.
    let endedLaunch = launchProfilesBySurface.removeValue(forKey: surfaceID) != nil
    lastAgentEntryEmitAtBySurface.removeValue(forKey: surfaceID)
    pendingAgentEntryBySurface.removeValue(forKey: surfaceID)
    if hadPublishedEntry {
      onAgentEntryRemoved?(surfaceID)
    }
    if endedLaunch {
      onLaunchedAgentEnded?(surfaceID)
    }
    if let tabId = tabId(containing: surfaceID) {
      updateTabAgentBusyState(for: tabId)
    }
  }

  /// Recompute `tabAgentBusyById[tabId]` from the stabilized state of every
  /// surface in the tab, emitting a task-status change only when the aggregate
  /// flips. Driven by `detectAgentState` (state change), agent release, and
  /// surface teardown so the sidebar/`prowl list` running indicator tracks agent
  /// activity. `emitTaskStatusIfChanged` dedupes emissions.
  func updateTabAgentBusyState(for tabId: TerminalTabID) {
    let surfaceIDs = trees[tabId]?.leaves().map(\.id) ?? []
    let isBusy = surfaceIDs.contains { surfaceAgentStates[$0]?.isBusy == true }
    let isBlocked = surfaceIDs.contains { surfaceAgentStates[$0]?.isBlocked == true }
    // Blocked is tracked even when `isBusy` is unchanged: working → blocked
    // leaves the aggregate busy, and that transition is exactly when the
    // sidebar must swap the spinner for the attention affordance. The view
    // observes `tabAgentBlockedById` directly, so no task-status event is
    // needed to redraw it.
    if (tabAgentBlockedById[tabId] ?? false) != isBlocked {
      tabAgentBlockedById[tabId] = isBlocked
    }
    guard (tabAgentBusyById[tabId] ?? false) != isBusy else { return }
    tabAgentBusyById[tabId] = isBusy
    emitTaskStatusIfChanged()
  }

  /// Re-emit Active Agents entries for every pane in `tabId` so the panel picks
  /// up a fresh title snapshot. Title changes (OSC-2, focus sync, manual
  /// rename) don't move agent detection state, so without this nudge the
  /// subtitle only refreshes on the next agent state transition. Used when the
  /// tab's display title changes, since it is every pane's title fallback.
  func refreshAgentEntriesForTitleChange(in tabId: TerminalTabID) {
    let surfaceIDs = trees[tabId]?.leaves().map(\.id) ?? []
    for surfaceID in surfaceIDs {
      refreshAgentEntryForTitleChange(surfaceID: surfaceID, in: tabId)
    }
  }

  /// Lands tab titles held back by coalescing and refreshes the Active Agents
  /// entries that follow them — the same refresh a title written directly through
  /// `updateTitle` triggers, so the two paths cannot drift.
  ///
  /// The manager's clock-driven trailing flush uses the same refresh path. This
  /// synchronous seam lets callers and tests force a flush at an explicit date.
  @discardableResult
  func flushCoalescedTabTitles(now: Date = Date()) -> [TerminalTabID] {
    let flushed = tabManager.flushPendingTitles(now: now)
    for tabID in flushed {
      refreshAgentEntriesForTitleChange(in: tabID)
    }
    return flushed
  }

  /// Single-pane variant for a surface whose own title changed without moving
  /// the tab title (e.g. an unfocused split's OSC-2 update).
  func refreshAgentEntryForTitleChange(surfaceID: UUID, in tabId: TerminalTabID) {
    guard let state = surfaceAgentStates[surfaceID],
      state.detectedAgent != nil,
      state.state != .unknown
    else { return }
    emitAgentEntry(surfaceID: surfaceID, tabId: tabId, state: state)
  }

  /// Minimum spacing between emissions whose only difference is the pane title.
  /// Agent TUIs animate a spinner glyph into the terminal title at roughly 10 Hz;
  /// forwarding each frame mutates `ActiveAgentsFeature.State.entries` and dirties
  /// the SwiftUI graph for a change no one can perceive. One second keeps titles
  /// feeling live while cutting those invalidations by an order of magnitude.
  static let agentEntryTitleCoalescingInterval: TimeInterval = 1

  func emitAgentEntry(
    surfaceID: UUID,
    tabId: TerminalTabID,
    state: PaneAgentState,
    now: Date = Date()
  ) {
    guard let entry = activeAgentEntry(surfaceID: surfaceID, tabId: tabId, state: state) else {
      let hadPublishedEntry = lastEmittedAgentEntriesBySurface.removeValue(forKey: surfaceID) != nil
      lastAgentEntryEmitAtBySurface.removeValue(forKey: surfaceID)
      pendingAgentEntryBySurface.removeValue(forKey: surfaceID)
      if hadPublishedEntry {
        onAgentEntryRemoved?(surfaceID)
      }
      return
    }
    if let previous = lastEmittedAgentEntriesBySurface[surfaceID] {
      // `rawState` flickers every poll while an agent animates and drives no UI,
      // so it never justifies an emission on its own.
      if previous.equalsIgnoringRawState(entry) {
        // A title sequence can return to the value the consumer already displays before the
        // interval ends. Any withheld intermediate frame is obsolete at that point.
        pendingAgentEntryBySurface.removeValue(forKey: surfaceID)
        return
      }
      // Only the animated title moved. Hold it back until the interval elapses;
      // the suppressed entry is not recorded, so the next emission carries the
      // title as of that moment rather than a stale frame.
      if previous.equalsIgnoringRawStateAndPaneTitle(entry),
        let lastEmitAt = lastAgentEntryEmitAtBySurface[surfaceID],
        now.timeIntervalSince(lastEmitAt) < Self.agentEntryTitleCoalescingInterval
      {
        pendingAgentEntryBySurface[surfaceID] = entry
        return
      }
    }
    pendingAgentEntryBySurface.removeValue(forKey: surfaceID)
    lastEmittedAgentEntriesBySurface[surfaceID] = entry
    lastAgentEntryEmitAtBySurface[surfaceID] = now
    onAgentEntryChanged?(entry)
  }

  /// Emits a title-only entry that coalescing held back, once the interval has
  /// passed. Driven by the detection poll rather than a timer, so a spinner that
  /// stops mid-window still settles on its final title within one poll.
  func flushPendingAgentEntry(surfaceID: UUID, now: Date = Date()) {
    guard let pending = pendingAgentEntryBySurface[surfaceID],
      let lastEmitAt = lastAgentEntryEmitAtBySurface[surfaceID],
      now.timeIntervalSince(lastEmitAt) >= Self.agentEntryTitleCoalescingInterval
    else { return }
    pendingAgentEntryBySurface.removeValue(forKey: surfaceID)
    lastEmittedAgentEntriesBySurface[surfaceID] = pending
    lastAgentEntryEmitAtBySurface[surfaceID] = now
    onAgentEntryChanged?(pending)
  }

  func activeAgentEntry(surfaceID: UUID, tabId: TerminalTabID, state: PaneAgentState) -> ActiveAgentEntry? {
    // A local unknown hides the entry. A remote agent stays listed with an unknown state
    // until the snapshot rule or the `ssh` exit releases it (docs-ai 082, C3).
    guard let agent = state.detectedAgent, state.state != .unknown || state.remote != nil else { return nil }
    let paneIDs = trees[tabId]?.leaves().map(\.id) ?? []
    let paneIndex = paneIDs.firstIndex(of: surfaceID).map { $0 + 1 } ?? 1
    let tabTitle = tabManager.tabs.first(where: { $0.id == tabId })?.displayTitle ?? "?"
    let workingDirectory = activeAgentWorkingDirectory(surfaceID: surfaceID)
    return ActiveAgentEntry(
      id: surfaceID,
      worktreeID: worktree.id,
      worktreeName: worktree.name,
      workingDirectory: workingDirectory,
      tabID: tabId,
      paneTitle: paneTitle(surfaceID: surfaceID, fallbackTabTitle: tabTitle),
      surfaceID: surfaceID,
      paneIndex: paneIndex,
      iconLookupToken: state.iconLookupToken ?? agent.iconLookupToken,
      agent: agent,
      session: state.session,
      stateDecision: state.decision,
      rawState: state.fallbackState,
      displayState: state.displayState,
      lastChangedAt: state.lastChangedAt,
      launchProfileName: launchProfileName(surfaceID: surfaceID, detected: agent),
      remote: state.remote
    )
  }

  /// Runtime-gated like `SurfaceLaunchProfile.configRoot(forDetected:)`: after
  /// the launched agent exits, a manually started *different* agent in the
  /// same pane must not wear the old profile's name (docs-ai 053/005).
  func launchProfileName(surfaceID: UUID, detected agent: DetectedAgent) -> String? {
    guard let profile = launchProfilesBySurface[surfaceID], profile.runtime.agent == agent else {
      return nil
    }
    return profile.name
  }

  func activeAgentWorkingDirectory(surfaceID: UUID) -> URL? {
    guard let surface = surfaces[surfaceID] else { return nil }
    // A remote agent works on its host: its directory is the one the probe read there, never
    // this pane's local one. Unknown there, it is unknown (docs-ai 084 C4).
    if surfaceAgentStates[surfaceID]?.agentProcess.map({ $0.origin != .local }) == true {
      return remotePaneTrackers[surfaceID]?.agentWorkingDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    // This can run while handling Ghostty callbacks, so use cached Swift state instead of
    // re-entering Ghostty for inherited surface config.
    if let pwd = surface.bridge.state.pwd?.trimmingCharacters(in: .whitespacesAndNewlines),
      !pwd.isEmpty
    {
      return URL(fileURLWithPath: pwd, isDirectory: true)
    }
    return surface.launchWorkingDirectory ?? worktree.localURL
  }

  func cleanupAgentDetectionState(forSurfaceId surfaceId: UUID) {
    agentDetectionLifecycleBySurface[surfaceId, default: 0] &+= 1
    retireRemotePaneTracker(surfaceID: surfaceId)
    agentDetectionCoordinators.removeValue(forKey: surfaceId)?.invalidate()
    agentDetectionTasks[surfaceId]?.cancel()
    agentDetectionTasks.removeValue(forKey: surfaceId)
    agentDetectionLoopTokens.removeValue(forKey: surfaceId)
    clearAgentDetectionWakeState(forSurfaceID: surfaceId)
    // A surface retained for undo keeps its process and its records (docs-ai 079).
    if !isRetainedForUndo(surfaceId) {
      dropProgramStatusStores(forSurfaceIDs: [surfaceId])
    }
    agentDetectionSchedules.removeValue(forKey: surfaceId)
    surfaceAgentStates.removeValue(forKey: surfaceId)
    agentDetectionPresenceBySurface.removeValue(forKey: surfaceId)
    lastAgentDetectionDiagnosticsBySurface.removeValue(forKey: surfaceId)
    lastAgentScreenScanBySurface.removeValue(forKey: surfaceId)
    tmuxLocalScreenHashBySurface.removeValue(forKey: surfaceId)
    let hadPublishedEntry = lastEmittedAgentEntriesBySurface.removeValue(forKey: surfaceId) != nil
    lastAgentEntryEmitAtBySurface.removeValue(forKey: surfaceId)
    pendingAgentEntryBySurface.removeValue(forKey: surfaceId)
    if hadPublishedEntry {
      onAgentEntryRemoved?(surfaceId)
    }
  }

  func cleanupAllAgentDetectionState() {
    for coordinator in agentDetectionCoordinators.values { coordinator.invalidate() }
    for tracker in remotePaneTrackers.values { tracker.retire() }
    remotePaneTrackers.removeAll()
    agentDetectionCoordinators.removeAll()
    for task in agentDetectionTasks.values {
      task.cancel()
    }
    let removedIDs = Array(lastEmittedAgentEntriesBySurface.keys)
    for surfaceID in surfaces.keys { agentDetectionLifecycleBySurface[surfaceID, default: 0] &+= 1 }
    agentDetectionTasks.removeAll()
    agentDetectionFullTickRequests.removeAll()
    agentDetectionSettleUntilBySurface.removeAll()
    agentDetectionLoopTokens.removeAll()
    for sleeper in agentDetectionSleepersBySurface.values { sleeper.task.cancel() }
    agentDetectionSleepersBySurface.removeAll()
    agentDetectionWakeRequests.removeAll()
    agentDetectionFreshProbeRequests.removeAll()
    pendingCommandFinishedBySurface.removeAll()
    agentExitHandoffBySurface.removeAll()
    programStatusStoresBySurface.removeAll()
    programStatusUnmappedAppsLoggedBySurface.removeAll()
    programStatusOriginBySurface.removeAll()
    remoteFenceHistoryBySurface.removeAll()
    agentDetectionSchedules.removeAll()
    surfaceAgentStates.removeAll()
    agentDetectionPresenceBySurface.removeAll()
    lastAgentDetectionDiagnosticsBySurface.removeAll()
    lastAgentScreenScanBySurface.removeAll()
    tmuxLocalScreenHashBySurface.removeAll()
    lastEmittedAgentEntriesBySurface.removeAll()
    lastAgentEntryEmitAtBySurface.removeAll()
    pendingAgentEntryBySurface.removeAll()
    for id in removedIDs {
      onAgentEntryRemoved?(id)
    }
  }

  func logAgentDetectionDiagnostic(surfaceID: UUID, diagnostic: AgentDetectionDiagnostic) {
    #if DEBUG
      let message = diagnostic.summary
      guard lastAgentDetectionDiagnosticsBySurface[surfaceID] != message else { return }
      lastAgentDetectionDiagnosticsBySurface[surfaceID] = message
      terminalStateLogger.debug(
        "agent detection worktree=\(worktree.name) surface=\(surfaceID.uuidString.prefix(8)) \(message)"
      )
    #endif
  }
}
