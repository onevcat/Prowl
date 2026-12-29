// App/Sources/App/WorkflowRuntimeComposition.swift
// The live boundaries of the workflow runner (docs-ai 063 B3): the activation bridge over the
// dispatch store, the idle wait built on the #733 evidence rules, the profile launch with
// child-only workflow environment, the per-activation watchdog sources, admission facts, and the
// CLI coordinator. Nothing here holds run state; the reducer does.

import ComposableArchitecture
import Foundation
import ProwlCLIShared

/// Lets the responder dependency (installed before the store exists) reach the coordinator that
/// is built with the CLI router.
@MainActor
final class WorkflowCoordinatorBox {
  var coordinator: WorkflowRuntimeCoordinator?
}

/// Panes a workflow launch created but the reducer has not bound yet (dsl-spec §10: one run per
/// pane). A launch without `expect` opens no dispatch record, so between surface creation and
/// the reducer's `.launched` nothing else would keep admission from binding that pane.
@MainActor
final class WorkflowPaneReservations {
  private var surfaceIDs: Set<UUID> = []

  func reserve(_ surfaceID: UUID) {
    surfaceIDs.insert(surfaceID)
  }

  func release(_ surfaceID: UUID) {
    surfaceIDs.remove(surfaceID)
  }

  /// Reservations still worth honoring: the pane exists and no run — live, ended, or relaunched
  /// away from it — has ever bound it (a pane a finished run kept is free again).
  func pending(everBound: Set<UUID>, isLive: (UUID) -> Bool) -> Set<UUID> {
    surfaceIDs = surfaceIDs.filter { !everBound.contains($0) && isLive($0) }
    return surfaceIDs
  }

  /// The reservations admission still honors, pruned against every pane a run ever owned —
  /// a relaunch's old pane included, so a reservation ends the moment its launch was taken up.
  func pending(for workflowRuns: WorkflowRunsFeature.State, isLive: (UUID) -> Bool) -> Set<UUID> {
    pending(everBound: Set(workflowRuns.paneOwners.keys), isLive: isLive)
  }
}

/// Everything the app installs for the workflow runner at its composition root.
struct WorkflowRuntimeInstallation {
  let coordinatorBox: WorkflowCoordinatorBox
  let reservations: WorkflowPaneReservations
  let activation: WorkflowActivationClient
  let runtime: WorkflowRuntimeClient
  let watchdog: WorkflowWatchdogClient
  let queue: WorkflowEffectQueueClient
  let responder: WorkflowCLIResponderClient
  let start: WorkflowStartClient
  let settings: WorkflowSettingsClient

  func install(into values: inout DependencyValues) {
    values.workflowActivationClient = activation
    values.workflowRuntimeClient = runtime
    values.workflowWatchdogClient = watchdog
    values.workflowEffectQueue = queue
    values.workflowCLIResponder = responder
    values.workflowStartClient = start
    values[WorkflowSettingsClient.self] = settings
  }
}

extension ProwlApp {
  private static let workflowLogger = ProwlLogger("Workflow")

  @MainActor
  static func makeWorkflowRuntime(
    terminalManager: WorktreeTerminalManager,
    storeBox: ProwlAppStoreBox
  ) -> WorkflowRuntimeInstallation {
    terminalManager.transientLayoutPanes = { storeBox.store?.state.workflowRuns.transientGatePanes ?? [] }
    let bridge = makeWorkflowActivationBridge(terminalManager: terminalManager, storeBox: storeBox)
    let coordinatorBox = WorkflowCoordinatorBox()
    let reservations = WorkflowPaneReservations()
    return WorkflowRuntimeInstallation(
      coordinatorBox: coordinatorBox,
      reservations: reservations,
      activation: makeWorkflowActivationClient(bridge: bridge),
      runtime: makeWorkflowRuntimeClient(
        terminalManager: terminalManager, storeBox: storeBox, reservations: reservations),
      watchdog: makeWorkflowWatchdogClient(
        terminalManager: terminalManager, activationBridge: bridge, storeBox: storeBox),
      queue: WorkflowEffectQueue().client,
      responder: WorkflowCLIResponderClient(respond: { requestID, resolution in
        coordinatorBox.coordinator?.resolve(requestID, resolution)
      }),
      start: makeWorkflowStartClient(
        terminalManager: terminalManager, storeBox: storeBox,
        coordinatorBox: coordinatorBox, reservations: reservations),
      settings: makeWorkflowSettingsClient(terminalManager: terminalManager, storeBox: storeBox)
    )
  }

  // MARK: - Activation bridge

  @MainActor
  static func makeWorkflowActivationBridge(
    terminalManager: WorktreeTerminalManager,
    storeBox: ProwlAppStoreBox
  ) -> LiveWorkflowActivationBridge {
    LiveWorkflowActivationBridge(terminalManager: terminalManager) { surfaceID in
      guard let appStore = storeBox.store else { return nil }
      let resolver = makeTargetResolver(appStore: appStore, terminalManager: terminalManager)
      guard case .success(let target) = resolver.resolve(.pane(surfaceID.uuidString)) else {
        return nil
      }
      return TabResolvedTarget(from: target)
    }
  }

  @MainActor
  static func makeWorkflowActivationClient(bridge: LiveWorkflowActivationBridge)
    -> WorkflowActivationClient
  {
    WorkflowActivationClient(
      openMessage: { bridge.openMessageActivation(surfaceID: $0) },
      cancel: { bridge.cancelActivation(dispatchID: $0) },
      abandon: { bridge.abandonActivation(dispatchID: $0, reason: $1) },
      complete: { bridge.completeActivation(dispatchID: $0, summary: $1) },
      observe: { bridge.observeActivation(dispatchID: $0) }
    )
  }

  // MARK: - Evidence

  /// The same view of a pane `agents wait` and `agents dispatch` use (docs-ai 064.012/014).
  @MainActor
  static func makeWorkflowConditionSnapshot(
    surfaceID: UUID,
    terminalManager: WorktreeTerminalManager,
    storeBox: ProwlAppStoreBox
  ) -> AgentConditionSnapshot {
    let agent = storeBox.store?.state.repositories.activeAgents.entries.first {
      $0.surfaceID == surfaceID
    }
    return terminalManager.agentConditionSnapshot(surfaceID: surfaceID, agent: agent)
  }

  // MARK: - Watchdog

  @MainActor
  static func makeWorkflowWatchdogClient(
    terminalManager: WorktreeTerminalManager,
    activationBridge: LiveWorkflowActivationBridge,
    storeBox: ProwlAppStoreBox
  ) -> WorkflowWatchdogClient {
    WorkflowWatchdogClient(arm: { _, request in
      let sources = WorkflowWatchdog.Sources(
        observeAgent: { terminalManager.observeAgentState(surfaceID: request.surfaceID) },
        observeDispatch: {
          request.dispatchID.flatMap { activationBridge.observeActivation(dispatchID: $0) }
        },
        snapshot: {
          WorkflowWatchdog.snapshot(
            from: makeWorkflowConditionSnapshot(
              surfaceID: request.surfaceID, terminalManager: terminalManager, storeBox: storeBox))
        }
      )
      let watchdog = WorkflowWatchdog(
        request: request, settings: WorkflowWatchdogSettings(), sources: sources)
      return WorkflowWatchdogHandle(verdicts: watchdog.start(), cancel: { watchdog.cancel() })
    })
  }

  // MARK: - Runtime

  /// How long a pane without a detected agent may take to show one before the idle wait gives up
  /// (the CLI wait's appearance grace), and how long a heuristic `blocked` must persist (the
  /// watchdog's blocked grace).
  nonisolated static let workflowRoleWaitPollMilliseconds = 250
  nonisolated static let workflowRoleWaitAppearanceMilliseconds = 10_000
  nonisolated static let workflowRoleWaitBlockedMilliseconds = 30_000

  @MainActor
  static func makeWorkflowRuntimeClient(
    terminalManager: WorktreeTerminalManager,
    storeBox: ProwlAppStoreBox,
    reservations: WorkflowPaneReservations = WorkflowPaneReservations()
  ) -> WorkflowRuntimeClient {
    WorkflowRuntimeClient(
      observe: { run in
        var values: [String: WorkflowJSONValue] = [
          "branch": WorktreeBranchReader.branchName(of: run.context.worktree.rootURL).map(WorkflowJSONValue.string)
            ?? .null
        ]
        for pane in run.bindings.values.compactMap(\.pane) {
          let snapshot = makeWorkflowConditionSnapshot(
            surfaceID: pane.surfaceID,
            terminalManager: terminalManager, storeBox: storeBox)
          values[pane.surfaceID.uuidString] = .object([
            "exists": .boolean(snapshot.isLive),
            "state": .string(AgentConditionEvidence.normalizedState(snapshot)),
            "session_identity": storeBox.store?.state.repositories.activeAgents.entries
              .first(where: { $0.surfaceID == pane.surfaceID }).flatMap { entry in
                WorkflowHistorySessionIdentity.resolve(
                  agent: entry.agent, detected: entry.session,
                  currentSignal: terminalManager.currentAgentSignalEvidence(surfaceID: pane.surfaceID).latestManagedHook
                ).map(WorkflowJSONValue.string)
              } ?? .null,
          ])
        }
        return values
      },
      waitForRole: { surfaceID in
        await waitForWorkflowRole(
          surfaceID: surfaceID, terminalManager: terminalManager, storeBox: storeBox)
      },
      deliverLine: { worktree, surfaceID, line, isLive in
        guard let state = terminalManager.stateIfExists(for: worktree.id) else {
          return .insertFailed
        }
        guard isLive() else { return .stale }
        let submission = await state.submitAgentLine(
          line, surfaceID: surfaceID, purpose: .workflowMessage, isLive: isLive)
        guard isLive() else { return .stale }
        switch submission {
        case .submitted: return .delivered
        case .notInserted: return .insertFailed
        case .notSubmitted: return .submitFailed
        }
      },
      launch: { worktree, frozenPlan, request in
        await launchWorkflowRole(
          worktree: worktree, frozenPlan: frozenPlan, request: request,
          boundary: WorkflowLaunchBoundary(
            terminalManager: terminalManager, storeBox: storeBox, reservations: reservations))
      },
      close: { worktree, surfaceID, runID in
        // Same main-actor turn as the close: a run that ended no longer counts as busy at
        // admission, so a later run may have bound the pane — and kept it when it ended.
        if let owner = storeBox.store?.state.workflowRuns.paneOwners[surfaceID], owner != runID {
          workflowLogger.warning(
            "[Workflow] Run \(runID) left pane \(surfaceID) open: workflow run \(owner) bound it since.")
          return false
        }
        return terminalManager.stateIfExists(for: worktree.id)?.closeSurface(
          id: surfaceID, confirmation: .skip) ?? false
      },
      notify: { worktree, notification in
        workflowLogger.notice("[\(worktree.name)] \(notification.title): \(notification.body)")
        let session = notification.workflowRunID.flatMap { storeBox.store?.state.workflowRuns.sessions[$0] }
        // The member that started the run gets its result, and the Mission reports what it needs.
        if notification.subject == .end, let maker = session?.maker,
          terminalManager.missionList.hasMember(maker)
        {
          return
        }
        let state = terminalManager.stateIfExists(for: worktree.id)
        let requestedSurface = WorkflowRunNotice.openSurfaceID(for: notification.targetSurfaceID, in: session) {
          state?.surfaceView(for: $0) != nil
        }
        let fallbackSurface = state?.tabManager.selectedTabId.flatMap { state?.activeSurfaceID(for: $0) }
        if let surfaceID = requestedSurface ?? fallbackSurface, let state {
          state.receiveNotification(notification, surfaceID: surfaceID)
          return
        }
        guard let appStore = storeBox.store else { return }
        let settings = appStore.state.settings
        let isViewed = notification.treatAsViewedWhenWorktreeIsVisible && state?.isViewingWorktree() == true
        guard !(settings.muteNotificationsForActiveSurface && isViewed), settings.systemNotificationsEnabled else {
          return
        }
        @Dependency(SystemNotificationClient.self) var notifications
        Task { @MainActor in
          await notifications.send(
            notification.title,
            notification.body,
            worktree.id,
            notification.targetSurfaceID
          )
        }
      }
    )
  }

  /// The #733 idle precondition without its five-second cap (docs-ai 063.007, "What B3 must do
  /// with each effect"), decided by `WorkflowRoleWaitPolicy` against the baseline captured when
  /// the wait started: a fresh exact `turn-ended` ends it at once, a detector-only idle view must
  /// stay stable for two seconds, `working` keeps waiting, an exact `needs-input` or a heuristic
  /// `blocked` that persists for the blocked grace ends the wait as blocked, and a pane that holds
  /// another pending workflow step ends it as `dispatchPending`.
  @MainActor
  private static func waitForWorkflowRole(
    surfaceID: UUID,
    terminalManager: WorktreeTerminalManager,
    storeBox: ProwlAppStoreBox
  ) async -> WorkflowRoleWaitOutcome {
    let clock = ContinuousClock()
    var elapsed = 0
    var policy = WorkflowRoleWaitPolicy(
      blockedGraceMilliseconds: workflowRoleWaitBlockedMilliseconds,
      appearanceGraceMilliseconds: workflowRoleWaitAppearanceMilliseconds)
    while !Task.isCancelled {
      let snapshot = makeWorkflowConditionSnapshot(
        surfaceID: surfaceID, terminalManager: terminalManager, storeBox: storeBox)
      let pending = terminalManager.pendingWorkflowStepID(surfaceID: surfaceID)
      if let outcome = policy.observe(snapshot, pendingDispatchID: pending, elapsedMilliseconds: elapsed) {
        return outcome
      }
      do {
        try await clock.sleep(for: .milliseconds(workflowRoleWaitPollMilliseconds))
      } catch {
        return .cancelled
      }
      elapsed += workflowRoleWaitPollMilliseconds
    }
    return .cancelled
  }

  /// A2's plan → prepare → launch sequence for a `launch` role: the dispatch record is issued
  /// first (when the step expects a delivery), the frozen plan is prepared with its placeholder
  /// prompt, the rendered kickoff prompt and the child-only `PROWL_WORKFLOW_*` values are attached
  /// after preflight (like `attachingDispatch`), and the record is bound to the new pane. Every
  /// failure after a step rolls the earlier ones back: the issuance is cancelled and the pane closed.
  @MainActor
  private static func launchWorkflowRole(
    worktree: Worktree,
    frozenPlan: AgentProfileLaunchPlan,
    request: WorkflowLaunchRequest,
    boundary: WorkflowLaunchBoundary
  ) async -> Result<WorkflowLaunchResult, WorkflowLaunchError> {
    let (terminalManager, storeBox, reservations) = (boundary.terminalManager, boundary.storeBox, boundary.reservations)
    let missionPlace: MissionWorkflowPlace?
    switch MissionWorkflowPlace.reserve(for: request, in: terminalManager.missions) {
    case .failure(let error): return .failure(error)
    case .success(let value): missionPlace = value
    }
    var dispatchID: String?
    func rollback(closing surfaceID: UUID?) {
      missionPlace?.release(pendingWrites: terminalManager.agentDispatchStore.pendingWrites)
      if let dispatchID { terminalManager.cancelAgentDispatchIssuance(dispatchID: dispatchID) }
      if let surfaceID {
        reservations.release(surfaceID)
        // An undo would bring back a running role that has no run and no place in its Mission.
        _ = terminalManager.stateIfExists(for: worktree.id)?.closeSurface(
          id: surfaceID, confirmation: .skip, retainForUndo: false)
      }
    }
    if request.expectsDelivery {
      do {
        dispatchID = try terminalManager.issueAgentDispatch().record.id
      } catch {
        rollback(closing: nil)
        return .failure(.failed("the launch activation could not be issued: \(error)"))
      }
    }
    let attached: PreparedAgentProfileLaunch
    let prepared = await prepareWorkflowLaunch(
      worktree: worktree, frozenPlan: frozenPlan, request: request, terminalManager: terminalManager)
    switch requirePlace(missionPlace, for: prepared, terminalManager: terminalManager) {
    case .failure(let error):
      rollback(closing: nil)
      return .failure(error)
    case .success(let value):
      attached = value
    }
    let launched: LaunchedSurface
    switch terminalManager.launchPreparedAgentProfile(attached, in: worktree) {
    case .failure(let error):
      rollback(closing: nil)
      return .failure(.failed("the profile could not be launched: \(error)"))
    case .success(let value):
      launched = value
    }
    // Reserved until the reducer binds the pane (or a later admission finds it bound / gone).
    reservations.reserve(launched.surfaceID)
    if let failure = missionPlace?.bind(to: launched.surfaceID) {
      rollback(closing: launched.surfaceID)
      return .failure(failure)
    }
    guard let appStore = storeBox.store else {
      rollback(closing: launched.surfaceID)
      return .failure(.failed("the app store is unavailable"))
    }
    let resolver = makeTargetResolver(appStore: appStore, terminalManager: terminalManager)
    guard case .success(let target) = resolver.resolve(.pane(launched.surfaceID.uuidString)) else {
      rollback(closing: launched.surfaceID)
      return .failure(.failed("the launched pane could not be resolved"))
    }
    if let dispatchID {
      do {
        try terminalManager.bindAgentDispatch(
          dispatchID: dispatchID, target: TabResolvedTarget(from: target), purpose: .workflowStep)
      } catch {
        rollback(closing: launched.surfaceID)
        return .failure(.failed("the launch activation could not be bound: \(error)"))
      }
    }
    if !request.background {
      if case .tab = request.placement {
        selectCLIWorktreeContextForNewTab(
          worktreeID: worktree.id, appStore: appStore, terminalManager: terminalManager)
      } else {
        selectCLIWorktreeContext(
          worktreeID: worktree.id, appStore: appStore, terminalManager: terminalManager)
      }
      terminalManager.state(for: worktree).selectTab(launched.tabID)
    }
    let snapshot = TargetResolutionSnapshotBuilder.makeSnapshot(
      repositoriesState: appStore.state.repositories,
      terminalManager: terminalManager
    )
    let handle = snapshot.worktrees.flatMap(\.tabs).flatMap(\.panes).first {
      $0.id == launched.surfaceID
    }?.handle
    return .success(
      WorkflowLaunchResult(
        pane: WorkflowPaneIdentity(
          surfaceID: launched.surfaceID,
          tabID: launched.tabID.rawValue,
          handle: handle.map { "p\($0)" } ?? launched.surfaceID.uuidString,
          displayName: request.profile.name,
          agent: request.profile.agent),
        dispatchID: dispatchID))
  }

  /// The Mission can close during the preparation. Then the role must not start.
  @MainActor
  private static func requirePlace(
    _ place: MissionWorkflowPlace?,
    for prepared: Result<PreparedAgentProfileLaunch, WorkflowLaunchError>,
    terminalManager: WorktreeTerminalManager
  ) -> Result<PreparedAgentProfileLaunch, WorkflowLaunchError> {
    guard case .success(let launch) = prepared, let failure = place?.launchFailure() else { return prepared }
    terminalManager.discardPreparedAgentProfileLaunch(launch)
    return .failure(failure)
  }

  /// Placement, A2 preflight with the placeholder prompt, then the kickoff prompt and the
  /// `PROWL_WORKFLOW_*` carriers attached to the prepared plan.
  @MainActor
  private static func prepareWorkflowLaunch(
    worktree: Worktree,
    frozenPlan: AgentProfileLaunchPlan,
    request: WorkflowLaunchRequest,
    terminalManager: WorktreeTerminalManager
  ) async -> Result<PreparedAgentProfileLaunch, WorkflowLaunchError> {
    let placement: AgentProfileLaunchRequest.Placement
    switch request.placement {
    case .tab:
      placement = .tab(background: request.background)
    case .split:
      placement = .split(
        anchor: request.anchorSurfaceID,
        direction: splitDirection(request.direction),
        background: request.background
      )
    }
    // Checked before the cwd below is read; prepareAgentProfileLaunch refuses again.
    guard worktree.availability(of: .profileLaunch).isAvailable, let workingDirectory = worktree.localURL else {
      return .failure(.failed("Agent Profiles cannot launch in a remote folder yet."))
    }
    let launchRequest = AgentProfileLaunchRequest(
      plan: frozenPlan,
      placement: placement,
      workingDirectoryOverride: workingDirectory,
      inheritanceAnchor: request.anchorSurfaceID,
      title: request.profile.name
    )
    let preparation: PreparedAgentProfileLaunch
    switch await terminalManager.prepareAgentProfileLaunch(launchRequest, in: worktree) {
    case .failure(let error):
      return .failure(.failed("the profile launch could not be prepared: \(error)"))
    case .success(let value):
      preparation = value
    }
    let attachedPlan: AgentProfileLaunchPlan
    do {
      attachedPlan = try preparation.context.request.plan.attachingWorkflow(
        prompt: request.prompt, environment: request.environment)
    } catch {
      return .failure(.failed("the kickoff prompt could not be attached: \(error)"))
    }
    let attached = PreparedAgentProfileLaunch(
      context: FrozenAgentProfileLaunchContext(
        request: AgentProfileLaunchRequest(
          plan: attachedPlan,
          placement: preparation.context.request.placement,
          workingDirectoryOverride: preparation.context.request.workingDirectoryOverride,
          inheritanceAnchor: preparation.context.request.inheritanceAnchor,
          title: preparation.context.request.title),
        inheritedCWD: preparation.context.inheritedCWD,
        anchorSurfaceID: preparation.context.anchorSurfaceID,
        tracksFocusedAnchor: preparation.context.tracksFocusedAnchor,
        tracksInheritedCWD: preparation.context.tracksInheritedCWD),
      warnings: preparation.warnings)
    return .success(attached)
  }

  nonisolated private static func splitDirection(_ direction: WorkflowSplitDirection)
    -> UserCustomSplitDirection
  {
    switch direction {
    case .right: .right
    case .left: .left
    case .top: .top
    case .down: .down
    }
  }

  // MARK: - Admission and coordination

  @MainActor
  static func makeWorkflowAdmissionEnvironment(
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager,
    reservations: WorkflowPaneReservations
  ) -> WorkflowAdmissionEnvironment {
    @Shared(.userGlobalSettings) var settings
    let profiles = settings.agentProfiles
    let bundledSkills =
      Bundle.main.resourceURL.flatMap { try? ProwlSkills.bundled(resourcesURL: $0) } ?? []
    return WorkflowAdmissionEnvironment(
      profiles: profiles,
      recommendation: { repositoryRootURL in
        @Shared(.userRepositorySettings(repositoryRootURL)) var repositorySettings
        return (
          repositorySettings.defaultAgentProfileID, repositorySettings.lastLaunchedAgentProfileID
        )
      },
      rememberedBinding: { key in
        @Shared(.userGlobalSettings) var settings
        return settings.rememberedWorkflowBinding(for: key)
      },
      detectedAgent: { surfaceID in
        appStore.state.repositories.activeAgents.entries.first { $0.surfaceID == surfaceID }.map { entry in
          WorkflowDetectedAgent(
            token: entry.agent.rawValue, displayName: entry.agent.displayName,
            sessionIdentity: WorkflowHistorySessionIdentity.resolve(
              agent: entry.agent, detected: entry.session,
              currentSignal: terminalManager.currentAgentSignalEvidence(surfaceID: surfaceID).latestManagedHook),
            isRemote: entry.remote != nil)
        }
      },
      pendingDispatchID: { surfaceID in
        terminalManager.pendingWorkflowStepID(surfaceID: surfaceID)
      },
      busySurfaceIDs: reservations.pending(
        for: appStore.state.workflowRuns, isLive: { terminalManager.isSurfaceLive($0) }),
      worktree: { id in
        resolveCLITerminalWorktree(
          id: id, repositories: Array(appStore.state.repositories.repositories))
      },
      branchName: { worktree in
        // Workflows run only in local worktrees (admission refuses remote ones).
        worktree.localURL.flatMap(WorktreeBranchReader.branchName(of:)) ?? worktree.name
      },
      makeLaunchPlan: { profile in
        try AgentProfileLaunchPlanner.plan(
          for: profile,
          intent: .prompt(WorkflowRunAdmissionPlaceholder.prompt),
          homeBaseDirectory: ProwlPaths.agentProfileHomesDirectory)
      },
      bundledSkill: { id in bundledSkills.first { $0.id == id } }
    )
  }

  @MainActor
  static func makeWorkflowCoordinator(
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager,
    rendezvous: WorkflowCLIRendezvous,
    reservations: WorkflowPaneReservations
  ) -> WorkflowRuntimeCoordinator {
    var dependencies = WorkflowRuntimeCoordinator.Dependencies(
      admissionEnvironment: {
        makeWorkflowAdmissionEnvironment(
          appStore: appStore, terminalManager: terminalManager, reservations: reservations)
      },
      sessions: { Array(appStore.state.workflowRuns.sessions.values) },
      send: { appStore.send(.workflowRuns($0)) },
      pendingDispatchID: {
        terminalManager.pendingWorkflowStepID(surfaceID: $0)
      },
      worktreeRoots: {
        workflowRunRoots(of: Array(appStore.state.repositories.repositories)).map {
          URL(filePath: $0, directoryHint: .isDirectory)
        }
      },
      paneOwner: { appStore.state.workflowRuns.paneOwners[$0] },
      rendezvous: rendezvous
    )
    dependencies.missionGuard = makeMissionCommandGuard(
      appStore: appStore, terminalManager: terminalManager, resolveCaller: terminalManager.callerPane(for:))
    dependencies.gateStore = terminalManager.missions
    let coordinator = WorkflowRuntimeCoordinator(dependencies: dependencies)
    if let store = dependencies.gateStore {
      let runner = GateRunner(store: store, runtime: coordinator) {
        makeWorkflowRuntimeSnapshot(appStore: appStore, terminalManager: terminalManager)
      }
      coordinator.gateRunner = runner
      runner.install()
    }
    return coordinator
  }

  /// The `WORKFLOW_DELIVERY_REQUIRED` refusal of `agents dispatch-complete` for a pane whose
  /// pending record is a workflow activation (decision W3), live or already ended.
  @MainActor
  static func workflowDeliveryRefusal(
    surfaceID: UUID,
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager
  ) -> CommandError? {
    guard terminalManager.pendingAgentDispatchSnapshot(surfaceID: surfaceID) == nil,
      let dispatchID = terminalManager.pendingWorkflowStepID(surfaceID: surfaceID)
    else {
      return nil
    }
    return WorkflowRuntimeCoordinator.deliveryRefusal(
      dispatchID: dispatchID, sessions: Array(appStore.state.workflowRuns.sessions.values))
  }
}

/// The app objects a workflow launch touches.
@MainActor
struct WorkflowLaunchBoundary {
  let terminalManager: WorktreeTerminalManager
  let storeBox: ProwlAppStoreBox
  let reservations: WorkflowPaneReservations
}

/// The prompt a frozen `launch` plan is compiled with; `attachingWorkflow` replaces it at launch.
nonisolated enum WorkflowRunAdmissionPlaceholder {
  static let prompt = "[Prowl workflow kickoff]"
}

/// `git symbolic-ref --short HEAD` of a worktree, synchronously and cheaply; nil outside Git.
nonisolated enum WorktreeBranchReader {
  static func branchName(of worktree: URL) -> String? {
    guard let git = GitExecutableResolver.shared.cachedExecutable else { return nil }
    let process = Process()
    process.executableURL = git.url
    process.environment = git.processEnvironment
    process.arguments = [
      "-C", worktree.path(percentEncoded: false), "symbolic-ref", "--short", "-q", "HEAD",
    ]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
    } catch {
      return nil
    }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    guard let branch = String(bytes: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !branch.isEmpty
    else { return nil }
    return branch
  }
}
