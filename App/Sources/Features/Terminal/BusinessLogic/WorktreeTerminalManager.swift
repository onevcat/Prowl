import Foundation
import Observation
import ProwlCLIShared
import Sharing
import SwiftUI

private let terminalLogger = ProwlLogger("Terminal")
private let layoutRestoreFailureMessage = "Saved terminal layout was invalid and has been reset"

@MainActor
@Observable
final class WorktreeTerminalManager {
  private let runtime: GhosttyRuntime?
  private let layoutPersistence: TerminalLayoutPersistenceClient
  private let skipsSurfaceCreationForTesting: Bool
  private let targetHandleRegistry = TerminalTargetHandleRegistry()
  @ObservationIgnored var transientLayoutPanes: () -> Set<UUID> = { [] }
  /// App-wide undo history for pane and tab closes (docs-ai 069). One stack
  /// for every worktree: ⌘Z undoes the most recent close wherever it happened.
  @ObservationIgnored let closeUndoStack: TerminalCloseUndoStack
  @ObservationIgnored private var isRedoingClose = false
  /// Codex forwarding records of retained (undoable) closes. The hook is
  /// revoked at close time like any other, but the record's file stays off
  /// the retirement list while the process may come back: retirement cleanup
  /// (2 s) would otherwise delete it inside the undo window.
  @ObservationIgnored private var deferredForwardingRecords: [UUID: CodexForwardingRecord] = [:]
  @ObservationIgnored private let agentObservationStore: AgentObservationStore
  @ObservationIgnored let agentDispatchStore: AgentDispatchStore
  /// `prowl message` lines that wait for their pane (docs-ai 103 A2).
  @ObservationIgnored let heldMessages: HeldMessageQueue
  @ObservationIgnored let needsYou: NeedsYouList
  /// The Missions of the sidebar (docs-ai 103.036).
  @ObservationIgnored let missionList: MissionList
  /// Starts the coordinators of New Mission (docs-ai 103.045). Nil while Missions are off.
  @ObservationIgnored var coordinators: CoordinatorLauncher?
  /// Starts a Mission of the person. Nil while Missions are off.
  @ObservationIgnored var startMission: (@MainActor (MissionStartInput) async throws -> MissionStartPayload)?
  /// Recently Closed in the sidebar (docs-ai 103.043). Nil while Missions are off.
  @ObservationIgnored var closedMissions: (@MainActor (Int) throws -> ClosedMissionPage)?
  @ObservationIgnored var reopenMission: (@MainActor (ClosedMission) async -> MissionReopenResult)?
  /// The pane as a command sees it. Only the app knows the repositories.
  @ObservationIgnored var resolvePane: @MainActor (UUID) -> TabResolvedTarget? = { _ in nil }
  @ObservationIgnored let commandFocus = CommandFocus()
  /// Durable records of the agents launched from a Profile (docs-ai 103 A6a).
  @ObservationIgnored let agentRecords: AgentRecordBook
  @ObservationIgnored private let codexConfigReadProcess: CodexConfigReadProcess
  @ObservationIgnored private let codexShellEnvironmentResolver:
    @Sendable (URL, String?) async -> CodexShellLaunchEnvironment?
  @ObservationIgnored private let codexVersionQuery: AgentManagedHookPreparer.CodexVersionQuery
  @ObservationIgnored private let hookResourcesProvider: @MainActor () -> AgentHookResources?
  @ObservationIgnored private let forwardingRecordBaseDirectory: URL
  @ObservationIgnored private var codexForwardingRecordStore: CodexForwardingRecordStore?
  private var states: [Worktree.ID: WorktreeTerminalState] = [:]
  private var notificationsEnabled = true
  private var commandFinishedNotificationEnabled = true
  private var commandFinishedNotificationThreshold = 10
  private var remoteAgentDetectionConsent: RemoteAgentDetectionConsent = .undecided
  private var preferredFontSize: Float32?
  private var lastNotificationCounts: (unread: Int, dock: Int)?
  private var eventContinuation: AsyncStream<TerminalClient.Event>.Continuation?
  private var pendingEvents: [TerminalClient.Event] = []
  private var eventCoalescer = TerminalEventCoalescer()
  /// Caps the live stream and the pre-subscription backlog so a producer that
  /// outruns the single main-actor consumer can't grow memory without bound.
  private static let eventBufferCap = 2048
  private static let pendingEventCap = 1024
  var selectedWorktreeID: Worktree.ID?
  /// The worktree+tab focused in Canvas, updated by CanvasView on card tap.
  /// Used by toggleCanvas to know which worktree to return to.
  var canvasFocusedWorktreeID: Worktree.ID?

  init(
    runtime: GhosttyRuntime,
    preferredFontSize: Float32? = nil,
    layoutPersistence: TerminalLayoutPersistenceClient = .liveValue,
    agentObservationBufferCapacity: Int = 64,
    agentDispatchStore: AgentDispatchStore = AgentDispatchStore(),
    codexConfigReadProcess: CodexConfigReadProcess = CodexConfigReadProcess(),
    codexShellEnvironmentResolver:
      @escaping @Sendable (URL, String?) async -> CodexShellLaunchEnvironment? = {
        await CodexShellLaunchEnvironmentProbe.resolve(cwd: $0, pathOverride: $1)
      },
    codexVersionQuery: @escaping AgentManagedHookPreparer.CodexVersionQuery = {
      await CodexVersionProbe.query(executableURL: $0, timeout: $1)
    },
    hookResourcesProvider: @escaping @MainActor () -> AgentHookResources? = {
      guard let url = ProwlPaths.bundledCLIURL else { return nil }
      return AgentHookResources(
        bundledCLIPath: url.path(percentEncoded: false),
        socketPath: ProwlSocket.defaultPath,
        copilotPluginPath: ProwlPaths.bundledCopilotHookPluginURL?.path(percentEncoded: false),
        piExtensionPath: ProwlPaths.bundledPiHookExtensionURL?.path(percentEncoded: false),
        ompExtensionPath: ProwlPaths.bundledOMPHookExtensionURL?.path(percentEncoded: false),
        opencodePluginPath: ProwlPaths.bundledOpenCodeHookPluginURL?.path(percentEncoded: false)
      )
    },
    forwardingRecordBaseDirectory: URL = ProwlPaths.agentHookForwardingDirectory,
    undoCloseClock: any Clock<Duration> = ContinuousClock(),
    skipsSurfaceCreationForTesting: Bool = false
  ) {
    self.runtime = runtime
    self.layoutPersistence = layoutPersistence
    self.skipsSurfaceCreationForTesting = skipsSurfaceCreationForTesting
    self.preferredFontSize = preferredFontSize
    self.closeUndoStack = TerminalCloseUndoStack(timeout: runtime.undoTimeout(), clock: undoCloseClock)
    self.agentObservationStore = AgentObservationStore(
      bufferCapacity: agentObservationBufferCapacity)
    self.agentDispatchStore = agentDispatchStore
    self.heldMessages = HeldMessageQueue(
      store: agentDispatchStore.coordination, pendingWrites: agentDispatchStore.pendingWrites)
    self.agentRecords = AgentRecordBook(
      store: agentDispatchStore.coordination, pendingWrites: agentDispatchStore.pendingWrites)
    self.needsYou = NeedsYouList(store: agentDispatchStore.coordination)
    self.missionList = MissionList(store: agentDispatchStore.coordination)
    self.heldMessages.tasks = agentDispatchStore
    agentRecords.tasks = agentDispatchStore
    heldMessages.awaitingRecovery = { [weak agentRecords] in agentRecords?.awaitingRecovery(in: $0) == true }
    heldMessages.isResuming = { [weak agentRecords] in agentRecords?.isResuming($0) == true }
    agentRecords.rosterAgent = { [weak agentObservationStore] in
      agentObservationStore?.snapshot(surfaceID: $0)?.agent?.agent
    }
    agentRecords.launchGeneration = { [weak agentObservationStore] in
      agentObservationStore?.launchGeneration(surfaceID: $0)
    }
    agentRecords.restoreInbox = { [weak heldMessages] in
      try heldMessages?.restoreInbox($0, at: $1, moved: $2, listsOpenWork: $3)
    }
    agentDispatchStore.coordination?.memberActivity = { [weak heldMessages] in
      heldMessages?.activity(in: $0.uuidString) ?? .init()
    }
    self.codexConfigReadProcess = codexConfigReadProcess
    self.codexShellEnvironmentResolver = codexShellEnvironmentResolver
    self.codexVersionQuery = codexVersionQuery
    self.hookResourcesProvider = hookResourcesProvider
    self.forwardingRecordBaseDirectory = forwardingRecordBaseDirectory
    agentRecords.agentReturned = { [weak self] in self?.agentReturned($0, to: $1) }
    heldMessages.answers = answerInput()
    agentRecords.hasForegroundJob = { [weak self] pane, caller in
      guard let bridge = self?.states.values.lazy.compactMap({ $0.surfaceView(for: pane)?.bridge }).first,
        let group = bridge.foregroundProcessGroupID()
          ?? bridge.childPID().flatMap(ProcessDetection.foregroundProcessGroupID)
      else { return false }
      let job = ProcessDetection.foregroundJob(processGroupID: group)
      // In the old pane the shell gives this command the foreground while it waits for our reply.
      if let caller, job?.containsOnly(caller) == true { return false }
      // The terminal child can be login, with the interactive shell in a separate group.
      return MirrorShellPrompt.refusal(for: job) != nil
    }
    agentRecords.stoppedAgentsChanged = { [weak self] in self?.emit(.stoppedAgentsChanged($0)) }
    agentDispatchStore.offerNotice = { [weak self] in self?.offerNotice($0) }
    agentDispatchStore.coordination?.offerQuestion = agentDispatchStore.offerNotice
    // Closing the panes emits agent removals synchronously. Use the same stream so the
    // repositories reducer sees those removals before it checks for other active agents.
    agentDispatchStore.coordination?.reconsiderMerge = { [weak self] in self?.emit(.reconsiderMerge($0)) }
    needsYou.changed = { [weak self] in self?.showNeedsYou($0, new: $1) }
    heldMessages.activityChanged = { [weak missionList] in missionList?.schedule() }
    missionList.timeToLaunchEnd = { [weak heldMessages] in heldMessages?.timeToLaunchEnd() }
    agentRecords.resumingChanged = { [weak missionList] in missionList?.schedule() }
    missionList.isResuming = { [weak agentRecords] in agentRecords?.isResuming($0) == true }
    missionList.canResume = { [weak agentRecords] in agentRecords?.canResume($0) == true }
    missionList.pane = { [weak self] in self?.pane(at: $0) }
    missionList.isViewed = { [weak self] pane in
      guard let self, !commandFocus.isUnattended else { return false }
      return states[pane.worktreeID]?.isViewedInItsWindow(pane.surfaceID) == true
    }
    missionList.prompted = { [weak self] in self?.remind(of: $1, in: $0) }
    missionList.changed = { [weak self] in
      guard let self else { return }
      emit(.missionsChanged($0, coordinators: missionList.coordinators))
      emitNotificationIndicatorCountIfNeeded()
    }
    missions?.missionListChanged = { [weak self] in
      self?.refreshMissionPauseCommands()
      self?.agentRecords.dropReleasedAgents()
    }
    missions?.pausesChanged = { [weak self] in
      self?.refreshMissionPauseCommands()
      Task { [weak self] in await self?.heldMessages.flushAll() }
    }
    configureDispatchEvidence()
    // A remembered size equal to the config's size means "follow the config".
    // Builds that read the config size as 0 saved such sizes, so clear them here
    // and send the cleared value to Settings.
    if preferredFontSize != nil, normalizedFontSize(preferredFontSize) == nil {
      self.preferredFontSize = nil
      emit(.fontSizeChanged(nil))
    }
    closeUndoStack.onExpire = { [weak self] surfaces in
      self?.free(surfaces)
    }
    runtime.onAppUndo = { [weak self] in self?.undoClose() ?? false }
    runtime.onAppRedo = { [weak self] in self?.redoClose() ?? false }
  }

  /// The undo/redo key with no terminal surface focused (docs-ai 069.002):
  /// Ghostty resolves the binding, `onAppUndo` / `onAppRedo` do the work.
  func performAppUndoRedoKey(_ event: NSEvent) -> Bool {
    runtime?.performAppUndoRedoBinding(for: event) ?? false
  }

  func handleCommand(_ command: TerminalClient.Command) {
    if handleTabCommand(command) {
      return
    }
    if handleBindingActionCommand(command) {
      return
    }
    if handleSearchCommand(command) {
      return
    }
    if handleSettingsCommand(command) {
      return
    }
    handleManagementCommand(command)
  }

  /// Synchronous launch boundary used by the CLI and workflow runner. Menu and
  /// palette launch events remain owned by the compatibility command below.
  func launchAgentProfile(
    _ request: AgentProfileLaunchRequest,
    in worktree: Worktree
  ) -> Result<LaunchedSurface, AgentProfileLaunchError> {
    if let reason = worktree.availability(of: .profileLaunch).unavailableReason {
      return .failure(.unavailable(reason))
    }
    return state(for: worktree).launchAgentProfile(request)
  }

  func prepareAgentProfileLaunch(
    _ request: AgentProfileLaunchRequest,
    in worktree: Worktree
  ) async -> Result<PreparedAgentProfileLaunch, AgentProfileLaunchError> {
    // Every launch path (Agents menu, palette, CLI, workflows) converges here;
    // the check runs before a terminal state exists for the target.
    if let reason = worktree.availability(of: .profileLaunch).unavailableReason {
      return .failure(.unavailable(reason))
    }
    let terminalState = state(for: worktree)
    guard terminalState.provisionAgentProfileHome(for: request.plan) else {
      return .failure(.homeProvisioningFailed)
    }
    var latestContext: FrozenAgentProfileLaunchContext?
    for attempt in 0..<2 {
      let context: FrozenAgentProfileLaunchContext
      switch terminalState.freezeAgentProfileLaunchContext(request, targetIsGitCheckout: worktree.isGitCheckout) {
      case .success(let value): context = value
      case .failure(let error): return .failure(error)
      }
      latestContext = context
      let resources = hookResourcesProvider()
      let codexShellEnvironment: CodexShellLaunchEnvironment?
      if context.request.plan.runtime == .codex, resources != nil {
        codexShellEnvironment = await codexShellEnvironmentResolver(
          context.inheritedCWD,
          context.request.plan.profileEnvironmentOverrides["PATH"]
        )
      } else {
        codexShellEnvironment = nil
      }
      guard !Task.isCancelled else { return .failure(.preparationCancelled) }
      let preparation = await AgentManagedHookPreparer.prepare(
        plan: context.request.plan,
        inheritedCWD: context.inheritedCWD,
        gitWorktree: request.gitWorktree,
        resources: resources,
        codexShellEnvironment: codexShellEnvironment,
        codexConfigReadProcess: codexConfigReadProcess,
        codexVersionQuery: codexVersionQuery,
        droidSettingsEnvironmentResolver: { cwd, pathOverride in
          await DroidSettingsEnvironmentProbe.resolve(cwd: cwd, pathOverride: pathOverride)
        },
        openCodeEnvironmentResolver: { cwd, pathOverride in
          await ShellEnvironmentProbe.resolve(
            variables: OpenCodeHookPluginPreparer.environmentVariableNames,
            cwd: cwd,
            pathOverride: pathOverride
          )
        }
      )
      guard !Task.isCancelled else { return .failure(.preparationCancelled) }
      guard canIdentifyMember(fallbackContext(context, preparation).request.plan) else {
        return .failure(.memberNeedsCodexOptOut)
      }
      guard terminalState.isAgentProfileLaunchContextValid(context) else {
        if attempt == 0 { continue }
        let warning = LifecycleCommandWarning(
          code: .managedHookDegraded,
          runtime: request.plan.runtime.rawValue,
          message: "The launch target changed during managed hook preparation."
        )
        return .success(
          PreparedAgentProfileLaunch(context: fallbackContext(context, preparation), warnings: [warning]))
      }
      return applyManagedHook(preparation, context: context, resources: resources)
    }
    guard let latestContext else { return .failure(.tabCreationFailed) }
    return .success(PreparedAgentProfileLaunch(context: latestContext, warnings: []))
  }

  /// Whether a member with this Profile reaches only Prowl, by the rule of the launch. It starts and saves nothing.
  func reachesOnlyProwl(_ profile: AgentProfile, in folder: URL) async -> Bool {
    guard profile.runtime == .codex, let resources = hookResourcesProvider(),
      let plan = try? AgentProfileLaunchPlanner.plan(
        for: profile, intent: .interactive, homeBaseDirectory: ProwlPaths.agentProfileHomesDirectory
      ).attachingMember()
    else { return false }
    let environment = await codexShellEnvironmentResolver(folder, plan.profileEnvironmentOverrides["PATH"])
    let preparation = await AgentManagedHookPreparer.prepare(
      plan: plan, inheritedCWD: folder, resources: resources, codexShellEnvironment: environment,
      codexConfigReadProcess: codexConfigReadProcess, codexVersionQuery: codexVersionQuery)
    return preparation.preparedInvocation?.invocation.arguments.contains(CodexSocketAllowance.socketsPlaceholder)
      == true
  }

  /// Turn a completed hook preparation into an execution-ready launch context: materialize
  /// any private files, patch the plan, and keep every failure path fail-open for the user's
  /// launch. Any file already exposed to no child is discarded before returning.
  private func applyManagedHook(
    _ preparation: AgentManagedHookPreparation,
    context: FrozenAgentProfileLaunchContext,
    resources: AgentHookResources?
  ) -> Result<PreparedAgentProfileLaunch, AgentProfileLaunchError> {
    let runtimeRawValue = context.request.plan.runtime.rawValue
    let fallbackContext = fallbackContext(context, preparation)
    func degraded(_ message: String) -> Result<PreparedAgentProfileLaunch, AgentProfileLaunchError> {
      .success(
        PreparedAgentProfileLaunch(
          context: fallbackContext,
          warnings: [
            LifecycleCommandWarning(
              code: .managedHookDegraded,
              runtime: runtimeRawValue,
              message: message
            )
          ]
        )
      )
    }

    // Droid's merged settings arrive as data because only this actor owns the owner-only
    // store. Write it first, then render the argv against the resulting path.
    let settingsFile = writePendingHookSettingsFile(preparation.pendingSettingsFile)
    if preparation.pendingSettingsFile != nil, settingsFile == nil {
      return degraded("The managed hook settings file could not be created.")
    }
    var privateFiles = [settingsFile?.record].compactMap { $0 }
    func discardPrivateFiles() {
      for file in privateFiles { codexForwardingRecordStore?.discardUnexposed(file) }
    }

    guard let capability = preparation.capability,
      let preparedInvocation = settingsFile?.prepared ?? preparation.preparedInvocation,
      let resources
    else {
      discardPrivateFiles()
      return .success(
        PreparedAgentProfileLaunch(
          context: fallbackContext,
          warnings: preparation.warning.map { [$0] } ?? []
        )
      )
    }

    if let argv = preparation.forwardingArgv {
      guard let store = forwardingRecordStore(),
        let record = try? store.create(argv: argv)
      else {
        discardPrivateFiles()
        return degraded("The existing Codex notifier could not be preserved safely.")
      }
      privateFiles.append(record)
    }
    if Task.isCancelled {
      discardPrivateFiles()
      return .failure(.preparationCancelled)
    }

    let executionPlan = context.request.plan.applyingManagedHook(
      preparedInvocation,
      resources: resources,
      launchCWD: preparation.launchCWD,
      token: UUID().uuidString,
      nativeEvents: capability.nativeEvents,
      coveredEvents: capability.coveredEvents,
      forwardingRecord: privateFiles.last
    )
    let preparedContext = context.replacingPlan(executionPlan)
    return .success(
      PreparedAgentProfileLaunch(
        context: preparedContext,
        warnings: preparation.warning.map { [$0] } ?? []
      )
    )
  }

  /// The commands of a Codex in the shared daemon do not lead back to its pane.
  private func canIdentifyMember(_ plan: AgentProfileLaunchPlan) -> Bool {
    guard plan.isMemberLaunch, plan.runtime == .codex else { return true }
    let arguments = plan.invocation.arguments
    let hasPrompt = plan.surfaceEnvironment[AgentProfileLaunchPlanner.promptCarrierName] != nil
    return !CodexDaemonOptOut.applies(to: arguments, promptArgumentIndex: hasPrompt ? arguments.indices.last : nil)
  }

  /// A launch without its managed hook still takes the runtime's fallback invocation.
  private func fallbackContext(
    _ context: FrozenAgentProfileLaunchContext,
    _ preparation: AgentManagedHookPreparation
  ) -> FrozenAgentProfileLaunchContext {
    guard let invocation = preparation.fallbackInvocation else { return context }
    return context.replacingPlan(context.request.plan.replacingInvocation(invocation))
  }

  /// Materialize a runtime's merged hook settings into the owner-only store and render the
  /// argv that names it. Returns `nil` only when the file could not be created.
  private func writePendingHookSettingsFile(
    _ pending: PendingManagedHookSettingsFile?
  ) -> (record: CodexForwardingRecord, prepared: AgentHookPreparedInvocation)? {
    guard let pending,
      let store = forwardingRecordStore(),
      let record = try? store.createPrivateFile(pending.data)
    else { return nil }
    return (
      record,
      DroidHookSettingsPreparer.applying(
        settingsPath: record.locator,
        invocation: pending.invocation,
        promptArgumentIndex: pending.promptArgumentIndex
      )
    )
  }

  func discardPreparedAgentProfileLaunch(_ preparation: PreparedAgentProfileLaunch) {
    guard let record = preparation.context.request.plan.hookRegistration?.forwardingRecord else {
      return
    }
    codexForwardingRecordStore?.discardUnexposed(record)
  }

  /// `resuming` names the gone record of `prowl agents resume` (docs-ai 103 A6a): the launch
  /// reuses that record and starts no new one.
  func launchPreparedAgentProfile(
    _ preparation: PreparedAgentProfileLaunch,
    in worktree: Worktree,
    resuming agentID: String? = nil,
    restarting restartedID: String? = nil
  ) -> Result<LaunchedSurface, AgentProfileLaunchError> {
    let result = state(for: worktree).launchAgentProfile(preparation.context.request)
    switch result {
    case .success(let surface):
      heldMessages.agentLaunched(in: surface.surfaceID.uuidString)
      if let agentID {
        agentRecords.resumeLaunched(agentID: agentID, surfaceID: surface.surfaceID)
      } else if let restartedID {
        agentRecords.restarted(
          restartedID, preparation.context.request.plan, surfaceID: surface.surfaceID, in: worktree)
      } else {
        agentRecords.launched(preparation.context.request.plan, surfaceID: surface.surfaceID, in: worktree)
      }
    case .failure:
      if let record = preparation.context.request.plan.hookRegistration?.forwardingRecord {
        codexForwardingRecordStore?.discardUnexposed(record)
      }
    }
    return result
  }

  func startAgentHookRuntimeMaintenance() {
    _ = forwardingRecordStore()
  }

  private func forwardingRecordStore() -> CodexForwardingRecordStore? {
    if let codexForwardingRecordStore { return codexForwardingRecordStore }
    guard
      let store = try? CodexForwardingRecordStore(baseDirectory: forwardingRecordBaseDirectory)
    else { return nil }
    store.sweepOrphans()
    codexForwardingRecordStore = store
    return store
  }

  /// The launch outcome is reported as an event either way: the reducer
  /// records the per-repo launch memory only on success and surfaces the
  /// failure as a toast (docs-ai 053/005).
  private func launchAgentProfile(_ plan: AgentProfileLaunchPlan, in worktree: Worktree) {
    Task { @MainActor [weak self] in
      guard let self else { return }
      var placement: AgentProfileLaunchRequest.Placement =
        plan.placement == .split
        ? .split(anchor: nil, direction: plan.splitDirection, background: false)
        : .tab(background: false)
      for attempt in 0..<2 {
        let request = AgentProfileLaunchRequest(plan: plan, placement: placement)
        switch await prepareAgentProfileLaunch(request, in: worktree) {
        case .failure where Task.isCancelled:
          return
        case .failure(let error):
          if attempt == 0, case .split = placement, error == .splitAnchorUnavailable {
            placement = .tab(background: false)
            continue
          }
          emit(.agentProfileLaunchFailed(worktreeID: worktree.id, profileName: plan.profileName))
          return
        case .success(let preparation):
          switch launchPreparedAgentProfile(preparation, in: worktree) {
          case .success:
            for warning in preparation.warnings {
              emit(
                .agentProfileLaunchWarning(
                  worktreeID: worktree.id,
                  profileName: plan.profileName,
                  message: warning.message
                )
              )
            }
            emit(.agentProfileLaunched(worktreeID: worktree.id, profileID: plan.profileID))
            return
          case .failure:
            if attempt == 0, case .split = placement {
              placement = .tab(background: false)
              continue
            }
            emit(.agentProfileLaunchFailed(worktreeID: worktree.id, profileName: plan.profileName))
            return
          }
        }
      }
    }
  }

  private func handleTabCommand(_ command: TerminalClient.Command) -> Bool {
    switch command {
    case .createTab(let worktree, let runSetupScriptIfNew):
      Task { createTabAsync(in: worktree, runSetupScriptIfNew: runSetupScriptIfNew) }
    case .createTabWithInput(
      let worktree, let input, let workingDirectory, let runSetupScriptIfNew,
      let autoCloseOnSuccess,
      let customCommandName, let customCommandIcon):
      Task {
        createTabAsync(
          in: worktree,
          runSetupScriptIfNew: runSetupScriptIfNew,
          initialInput: input,
          workingDirectory: workingDirectory,
          autoCloseOnSuccess: autoCloseOnSuccess,
          customCommandName: customCommandName,
          customCommandIcon: customCommandIcon
        )
      }
    case .createSplitWithInput(
      let worktree, let direction, let input, let autoCloseOnSuccess, let customCommandName,
      let customCommandIcon):
      Task {
        createSplitAsync(
          in: worktree,
          direction: direction,
          initialInput: input,
          autoCloseOnSuccess: autoCloseOnSuccess,
          customCommandName: customCommandName,
          customCommandIcon: customCommandIcon
        )
      }
    case .launchAgentProfile(let worktree, let plan):
      launchAgentProfile(plan, in: worktree)
    case .createTabInDirectory(let worktree, let directory):
      Task {
        createTabAsync(in: worktree, runSetupScriptIfNew: false, workingDirectory: directory)
      }
    case .focusOrCreateTabInDirectory(let worktree, let directory, let title):
      state(for: worktree).focusOrCreateTab(boundToDirectory: directory, title: title)
    case .ensureInitialTab(let worktree, let runSetupScriptIfNew, let focusing):
      let state = state(for: worktree) { runSetupScriptIfNew }
      state.ensureInitialTab(focusing: focusing)
    case .runScript(let worktree, let script):
      _ = state(for: worktree).runScript(script)
    case .insertText(let worktree, let text):
      if !state(for: worktree).focusAndRunCommand(text) {
        Task {
          createTabAsync(
            in: worktree,
            runSetupScriptIfNew: false,
            initialInput: text,
            autoCloseOnSuccess: false
          )
        }
      }
    case .stopRunScript(let worktree):
      _ = state(for: worktree).stopRunScript()
    case .closeFocusedTab(let worktree):
      _ = closeFocusedTab(in: worktree)
    case .closeFocusedSurface(let worktree):
      _ = closeFocusedSurface(in: worktree)
    case .focusSelectedTab(let worktree):
      state(for: worktree).focusSelectedTab()
    default:
      return false
    }
    return true
  }

  private func handleSearchCommand(_ command: TerminalClient.Command) -> Bool {
    switch command {
    case .startSearch(let worktree):
      state(for: worktree).performBindingActionOnFocusedSurface("start_search")
    case .searchSelection(let worktree):
      state(for: worktree).performBindingActionOnFocusedSurface("search_selection")
    case .navigateSearchNext(let worktree):
      state(for: worktree).navigateSearchOnFocusedSurface(.next)
    case .navigateSearchPrevious(let worktree):
      state(for: worktree).navigateSearchOnFocusedSurface(.previous)
    case .endSearch(let worktree):
      state(for: worktree).performBindingActionOnFocusedSurface("end_search")
    default:
      return false
    }
    return true
  }

  private func handleBindingActionCommand(_ command: TerminalClient.Command) -> Bool {
    switch command {
    case .performBindingAction(let worktree, let action):
      state(for: worktree).performBindingActionOnFocusedSurface(action)
    case .performBindingActionOnSurface(let worktree, let surfaceID, let action):
      state(for: worktree).performBindingAction(action, onSurfaceID: surfaceID)
    default:
      return false
    }
    return true
  }

  /// Settings the app pushes to every terminal state.
  private func handleSettingsCommand(_ command: TerminalClient.Command) -> Bool {
    switch command {
    case .setNotificationsEnabled(let enabled):
      setNotificationsEnabled(enabled)
    case .setCommandFinishedNotification(let enabled, let threshold):
      setCommandFinishedNotification(enabled: enabled, threshold: threshold)
    case .setOffersMissionCloseNotices(let offersNotices):
      missionList.setOffersCloseNotices(offersNotices)
    case .setRemoteAgentDetection(let consent):
      remoteAgentDetectionConsent = consent
      for state in states.values {
        state.setRemoteAgentDetectionConsent(consent)
      }
    default:
      return false
    }
    return true
  }

  private func select(worktreeID id: Worktree.ID?) {
    guard id != selectedWorktreeID else { return }
    let previousSelectedWorktreeID = selectedWorktreeID
    let leavingCanvas = previousSelectedWorktreeID == nil
    if let previousID = previousSelectedWorktreeID, let previousState = states[previousID] {
      previousState.lastDefocusedAt = Date()
      previousState.setAllSurfacesOccluded()
    } else if leavingCanvas {
      // Leaving canvas mode: occlude all worktrees except the newly selected one.
      for (wid, state) in states where wid != id {
        state.setAllSurfacesOccluded()
      }
    }
    selectedWorktreeID = id
    terminalLogger.info(
      "[CanvasExit] setSelectedWorktreeID previous=\(previousSelectedWorktreeID ?? "nil") "
        + "next=\(id ?? "nil") leavingCanvas=\(leavingCanvas) states=\(states.count)"
    )
    terminalLogger.info("Selected worktree \(id ?? "nil")")
  }

  private func handleManagementCommand(_ command: TerminalClient.Command) {
    switch command {
    case .prune(let ids):
      prune(keeping: ids)
    case .prunePreservingRepositories(let ids, let repositoryIDs):
      prune(keeping: ids, preservingRepositoryIDs: repositoryIDs)
    case .discardSavedLayout(let repositoryID):
      // The repository's own worktree has its ID. A linked worktree is found by the
      // repository that its saved layout names.
      let discarded = pendingRemoteLayouts.filter { id, layout in
        id == repositoryID || layout.repositoryID == repositoryID
      }.keys
      for id in discarded {
        pendingRemoteLayouts.removeValue(forKey: id)
        states[id]?.pendingLayoutSnapshot = nil
      }
    case .setCanvasMode(let enabled):
      if enabled {
        terminalLogger.info(
          "[CanvasExit] enteringCanvas previousSelectedWorktree=\(selectedWorktreeID ?? "nil")")
        selectedWorktreeID = nil
      }
    case .setSelectedWorktreeID(let id):
      select(worktreeID: id)
    case .saveLayoutSnapshot:
      terminalLogger.info("[LayoutRestore] received saveLayoutSnapshot command")
      Task { await persistLayoutSnapshot() }
    case .restoreLayoutSnapshot(let worktrees, let isProvisional):
      terminalLogger.info(
        "[LayoutRestore] received restoreLayoutSnapshot command, worktrees=\(worktrees.count)"
          + " provisional=\(isProvisional)")
      Task { await restoreLayoutSnapshot(from: worktrees, isProvisional: isProvisional) }
    case .presentTabIconPicker(let worktree):
      state(for: worktree).presentIconPickerForFocusedTab()
    default:
      return
    }
  }

  /// Independent per-surface multicast observation. This deliberately does not
  /// reuse `eventStream()`, whose single production subscriber is `AppFeature`.
  func observeAgentState(surfaceID: UUID) -> AgentObservationStream {
    agentObservationStore.observe(surfaceID: surfaceID, isLive: containsSurface(surfaceID))
  }

  @discardableResult
  func recordAgentSignal(_ signal: AgentSignal, surfaceID: UUID) -> Bool {
    guard containsSurface(surfaceID) else { return false }
    agentObservationStore.publishSignal(signal, surfaceID: surfaceID)
    return true
  }

  @discardableResult
  func recordAgentSignal(_ signal: AgentSignal, caller: CallerPane) -> AgentSignalRecordOutcome {
    guard containsSurface(caller.surfaceID) else { return .paneGone }
    let evidence = refreshEvidenceEpoch(surfaceID: caller.surfaceID)
    let generationMatches = evidence.generation.map(caller.belongs(to:)) ?? false
    let binding = agentObservationStore.bindingForSignal(
      surfaceID: caller.surfaceID,
      generationMatches: generationMatches,
      signalSessionID: signal.sessionID
    )
    agentObservationStore.publishSignal(signal, binding: binding, surfaceID: caller.surfaceID)
    guard
      binding == .current,
      let evidenceEpoch = agentObservationStore.currentEvidenceEpoch(surfaceID: caller.surfaceID)
    else { return .recorded(binding: binding) }
    noteDispatchEvidence(
      signal,
      surfaceID: caller.surfaceID,
      evidenceEpoch: evidenceEpoch
    )
    return .recorded(binding: binding)
  }

  @discardableResult
  func recordAgentNativeHook(_ input: AgentNativeHookInput, caller: CallerPane) -> AgentSignalBinding? {
    guard containsSurface(caller.surfaceID) else { return nil }
    let evidence = refreshEvidenceEpoch(surfaceID: caller.surfaceID)
    switch agentObservationStore.recordManagedHook(
      input,
      callerAncestry: caller.processAncestry,
      surfaceID: caller.surfaceID
    ) {
    case .rejected:
      return nil
    case .pending:
      terminalLogger.debug(
        "Managed hook deferred runtime=\(input.runtime.rawValue) pane=\(caller.surfaceID) "
          + "hookSession=\(input.signal.sessionID) detectedSession=\(evidence.sessionID ?? "unknown")"
      )
      return .unbound
    case .accepted(let signal, let evidenceEpoch):
      agentRecords.hookReported(sessionID: signal.sessionID, surfaceID: caller.surfaceID)
      noteDispatchEvidence(signal, surfaceID: caller.surfaceID, evidenceEpoch: evidenceEpoch)
      if signal.kind == .turnEnded { noteTurnEnd(input.signal, caller.processAncestry, surfaceID: caller.surfaceID) }
      return .current
    }
  }

  private func noteTurnEnd(
    _ hook: AgentNativeHookSignal, _ callerAncestry: [LocalProcessGeneration], surfaceID: UUID
  ) {
    // The hook process is the newest one in the ancestry.
    guard agentObservationStore.hookNamesTurns(surfaceID: surfaceID),
      let startedAt = callerAncestry.map(\.startedAt).max()
    else { return }
    let isNew = heldMessages.hookEndedTurn(
      surfaceID.uuidString,
      turn: .init(
        session: hook.sessionID, id: hook.turnID, hookStartedAt: startedAt,
        hasBackgroundWork: hook.hasBackgroundWork == true),
      end: hook.reportsFailure ? .failed : .finished)
    guard isNew, let state = state(ofSurface: surfaceID) else { return }
    state.turnAuthors[surfaceID]?.hookEndedTurn(startedAt: startedAt)
    state.answerHandOvers[surfaceID]?.hookEndedTurn(startedAt: startedAt)
  }

  /// Reconciles the surface's evidence epoch with the agent generation and session the
  /// detector currently proves, activating any hook signals that were waiting for it.
  @discardableResult
  private func refreshEvidenceEpoch(
    surfaceID: UUID
  ) -> (generation: LocalProcessGeneration?, sessionID: String?) {
    let evidence = currentAgentEvidence(surfaceID: surfaceID)
    // Managed hooks belong to a local launch; an agent on another origin retires them
    // with the rest of the local evidence.
    if evidence.isRemote { revokeManagedHook(surfaceID: surfaceID, state: nil, invalidatingEvidence: true) }
    handleEvidenceEpochUpdate(
      agentObservationStore.updateEvidenceEpoch(
        surfaceID: surfaceID,
        processGeneration: evidence.generation,
        sessionID: evidence.sessionID,
        isRemote: evidence.isRemote
      ),
      surfaceID: surfaceID
    )
    return (evidence.generation, evidence.sessionID)
  }

  private func handleEvidenceEpochUpdate(
    _ update: AgentEvidenceEpochUpdate,
    surfaceID: UUID
  ) {
    for signal in update.activatedSignals {
      agentRecords.hookReported(sessionID: signal.sessionID, surfaceID: surfaceID)
      guard let epoch = agentObservationStore.currentEvidenceEpoch(surfaceID: surfaceID) else {
        continue
      }
      noteDispatchEvidence(signal, surfaceID: surfaceID, evidenceEpoch: epoch, observedAt: signal.timestamp)
    }
    for hook in update.activatedHooks where hook.signal.event == .turnEnded {
      noteTurnEnd(hook.signal, hook.callerAncestry, surfaceID: surfaceID)
    }
    for record in update.revokedForwardingRecords {
      retireForwardingRecord(record)
    }
  }

  private func configureDispatchEvidence() {
    agentObservationStore.onEvidenceInvalidated = { [weak self] surfaceID, epoch in
      self?.agentDispatchStore.invalidateEvidence(surfaceID: surfaceID, evidenceEpoch: epoch)
      // A different session or process did not see the text of the person.
      self?.state(ofSurface: surfaceID)?.answerHandOvers.removeValue(forKey: surfaceID)
    }
    agentDispatchStore.refreshEvidence = { [weak self] surfaceID in
      _ = self?.refreshEvidenceEpoch(surfaceID: surfaceID)
    }
    agentDispatchStore.canResumeAgent = { [weak self] agentID in
      self?.agentRecords.keepsDispatches(agentID) ?? false
    }
  }

  private func retireForwardingRecord(_ record: CodexForwardingRecord) {
    codexForwardingRecordStore?.retire(record)
  }

  private func noteDispatchEvidence(
    _ signal: AgentSignal,
    surfaceID: UUID,
    evidenceEpoch: UUID,
    observedAt: Date? = nil
  ) {
    switch signal.kind {
    case .turnEnded:
      agentDispatchStore.noteTerminalEvidence(
        surfaceID: surfaceID,
        evidenceEpoch: evidenceEpoch,
        evidence: .turnEnded,
        observedAt: observedAt
      )
    case .needsInput:
      agentDispatchStore.noteTerminalEvidence(
        surfaceID: surfaceID,
        evidenceEpoch: evidenceEpoch,
        evidence: .needsInput,
        observedAt: observedAt
      )
    case .sessionEnd:
      agentDispatchStore.noteTerminalEvidence(
        surfaceID: surfaceID,
        evidenceEpoch: evidenceEpoch,
        evidence: .sessionEnd,
        observedAt: observedAt
      )
    case .sessionStart, .progress:
      agentDispatchStore.noteActivity(surfaceID: surfaceID, evidenceEpoch: evidenceEpoch)
    }
  }

  /// Internal observer-health diagnostic; not a user-facing API.
  func agentObservationSubscriberCount(surfaceID: UUID) -> Int {
    agentObservationStore.subscriberCount(surfaceID: surfaceID)
  }

  func agentObservationSnapshot(surfaceID: UUID) -> AgentObservationSnapshot? {
    agentObservationStore.snapshot(surfaceID: surfaceID)
  }

  func canReturnTask(to binding: AgentDispatchBinding) -> Bool {
    refreshEvidenceEpoch(surfaceID: binding.surfaceID)
    return agentObservationStore.currentEvidenceEpoch(surfaceID: binding.surfaceID) == binding.evidenceEpoch
  }

  func agentEvidenceEpochForTesting(surfaceID: UUID) -> UUID? {
    agentObservationStore.currentEvidenceEpoch(surfaceID: surfaceID)
  }

  func isSurfaceLive(_ surfaceID: UUID) -> Bool {
    containsSurface(surfaceID)
  }

  func agentSignalsPayload(
    surfaceID: UUID,
    includeDiagnosticLast: Bool = true
  ) -> AgentSignalsPayload {
    refreshEvidenceEpoch(surfaceID: surfaceID)
    return agentObservationStore.signalsPayload(
      surfaceID: surfaceID,
      formatter: Self.agentSignalDateFormatter,
      includeDiagnosticLast: includeDiagnosticLast
    )
  }

  func currentAgentSignalEvidence(surfaceID: UUID) -> AgentCurrentSignalEvidence {
    _ = agentSignalsPayload(surfaceID: surfaceID)
    return agentObservationStore.currentSignalEvidence(surfaceID: surfaceID)
  }

  func currentAgentSignalEvidenceSnapshot(surfaceID: UUID) -> AgentCurrentSignalEvidence {
    agentObservationStore.currentSignalEvidence(surfaceID: surfaceID)
  }

  func currentEligibleAgentSignal(surfaceID: UUID) -> AgentSignal? {
    currentAgentSignalEvidence(surfaceID: surfaceID).activeTerminal
  }

  private struct CurrentAgentEvidence {
    var generation: LocalProcessGeneration?
    var sessionID: String?
    /// The pane's agent runs on another origin; no local evidence describes it.
    var isRemote = false
  }

  private func currentAgentEvidence(surfaceID: UUID) -> CurrentAgentEvidence {
    for state in states.values {
      guard let paneState = state.surfaceAgentStates[surfaceID] else { continue }
      let process = paneState.launchProcess ?? paneState.agentProcess
      if let process, process.origin != .local { return CurrentAgentEvidence(isRemote: true) }
      // The launch process, not the identified one, is the generation subject:
      // hooks descend from both, and only the launch survives an engine child
      // taking over identification.
      let generation = process?.localPID.flatMap { pid in
        ProcessDetection.processStartDate(pid: pid).map {
          LocalProcessGeneration(pid: pid, startedAt: $0)
        }
      }
      let trustedSessionID = paneState.session.flatMap {
        $0.confidence == .medium ? nil : $0.id
      }
      return CurrentAgentEvidence(generation: generation, sessionID: trustedSessionID)
    }
    return CurrentAgentEvidence()
  }

  private static let agentSignalDateFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter
  }()

  func issueAgentDispatch() throws -> AgentDispatchSnapshot {
    try agentDispatchStore.issue()
  }

  func bindAgentDispatch(
    dispatchID: String, target: TabResolvedTarget, purpose: AgentDispatchBinding.Purpose = .dispatch
  ) throws {
    guard let surfaceID = UUID(uuidString: target.paneID) else {
      throw AgentDispatchStoreError.bindingMissing
    }
    guard let snapshot = agentDispatchStore.snapshot(dispatchID: dispatchID) else {
      throw AgentDispatchStoreError.notFound
    }
    let target = TabTarget(from: target)
    if let existing = snapshot.binding {
      guard existing.surfaceID == surfaceID, existing.target == target, existing.purpose == purpose else {
        throw AgentDispatchStoreError.alreadyBound
      }
      try agentDispatchStore.bind(dispatchID: dispatchID, binding: existing)
      return
    }
    guard snapshot.record.state == .pending else {
      throw AgentDispatchStoreError.alreadyTerminal
    }
    // Starting an epoch retires the pane's evidence, so reject a second assignment first.
    guard agentDispatchStore.pendingSnapshot(surfaceID: surfaceID, purpose: purpose) == nil else {
      throw AgentDispatchStoreError.surfacePending
    }
    let evidenceEpoch: UUID
    if agentObservationStore.hasManagedHook(surfaceID: surfaceID) {
      guard let current = agentObservationStore.currentEvidenceEpoch(surfaceID: surfaceID) else {
        throw AgentDispatchStoreError.bindingMissing
      }
      evidenceEpoch = current
    } else {
      evidenceEpoch = agentObservationStore.beginDispatchEpoch(surfaceID: surfaceID)
    }
    try agentDispatchStore.bind(
      dispatchID: dispatchID,
      binding: AgentDispatchBinding(
        surfaceID: surfaceID,
        target: target,
        evidenceEpoch: evidenceEpoch, purpose: purpose, agentID: agentRecords.agentID(surfaceID: surfaceID)
      )
    )
  }

  /// `agents resume` confirmed that `target` hosts the agent `agentID` again (docs-ai 103 A6a): its
  /// interrupted plain dispatches move to that pane and its current evidence.
  @discardableResult
  func resumeAgentDispatches(agentID: String, target: TabResolvedTarget, actor: String)
    -> AgentDispatchResumption
  {
    guard let surfaceID = UUID(uuidString: target.paneID), containsSurface(surfaceID),
      agentRecords.agentID(surfaceID: surfaceID) == agentID
    else { return AgentDispatchResumption(isListComplete: false) }
    refreshEvidenceEpoch(surfaceID: surfaceID)
    let evidenceEpoch =
      agentObservationStore.currentEvidenceEpoch(surfaceID: surfaceID)
      ?? agentObservationStore.beginDispatchEpoch(surfaceID: surfaceID)
    return agentDispatchStore.resumeDispatches(
      to: AgentDispatchBinding(
        surfaceID: surfaceID, target: TabTarget(from: target), evidenceEpoch: evidenceEpoch, agentID: agentID),
      actor: actor)
  }

  /// An undo brought the pane of this agent back. A task whose loss did not settle yet stays as it is. One that is
  /// interrupted goes back to the agent as a new assignment.
  private func agentReturned(_ agentID: String, to surfaceID: UUID) {
    var result = AgentDispatchResumption(isListComplete: false)
    if let target = resolvePane(surfaceID) {
      // No probe saw the restored pane yet. The epoch must accept the process that the first probe finds.
      let evidenceEpoch =
        agentObservationStore.hasManagedHook(surfaceID: surfaceID)
        ? agentObservationStore.currentEvidenceEpoch(surfaceID: surfaceID) : nil
      let pane = AgentDispatchBinding(
        surfaceID: surfaceID, target: TabTarget(from: target),
        evidenceEpoch: evidenceEpoch ?? agentObservationStore.beginDispatchEpoch(surfaceID: surfaceID),
        agentID: agentID)
      let undelivered = agentDispatchStore.surfaceRestored(pane)
      result = agentDispatchStore.resumeDispatches(to: pane, isSamePane: true, actor: AgentRecordBook.undoActor)
      result.assignments.insert(contentsOf: undelivered, at: 0)
    }
    if !result.isComplete { terminalLogger.warning("Could not return all tasks to the agent of a restored pane.") }
    agentRecords.dispatchesMoved(to: surfaceID, agentID: agentID, result.assignments)
  }

  /// The new session of a member takes the tasks that its last one lost. The agent gets them in one line with its
  /// unread items when Prowl detects it.
  func continueDispatches(agentID: String, target: TabResolvedTarget) -> AgentDispatchResumption {
    let result = resumeAgentDispatches(agentID: agentID, target: target, actor: CoordinationStore.actor)
    if let pane = UUID(uuidString: target.paneID) {
      agentRecords.dispatchesMoved(to: pane, agentID: agentID, result.assignments)
    }
    return result
  }

  /// The pane, its current evidence epoch, and its agent record: an interrupted task goes back to that agent.
  /// A resumed member gets no task before its session is confirmed: the task would belong to no agent.
  func currentTaskBinding(
    _ target: TabResolvedTarget, purpose: AgentDispatchBinding.Purpose = .dispatch
  ) throws -> AgentDispatchBinding {
    guard let surfaceID = UUID(uuidString: target.paneID), containsSurface(surfaceID) else {
      throw AgentDispatchStoreError.bindingMissing
    }
    refreshEvidenceEpoch(surfaceID: surfaceID)
    guard let evidenceEpoch = agentObservationStore.currentEvidenceEpoch(surfaceID: surfaceID)
    else {
      throw AgentDispatchStoreError.bindingMissing
    }
    let agentID = agentRecords.agentID(surfaceID: surfaceID)
    guard try agentDispatchStore.coordination?.awaitsMember(at: surfaceID, agentID: agentID) != true else {
      throw AgentDispatchStoreError.bindingMissing
    }
    return .init(
      surfaceID: surfaceID, target: TabTarget(from: target), evidenceEpoch: evidenceEpoch, purpose: purpose,
      agentID: agentID)
  }

  /// Issues a record for an agent already running in `target` and binds it to the pane's
  /// current evidence epoch in one main-actor step (docs-ai 064.014). Unlike a prompted
  /// launch this never begins a new epoch: the generation that will report the receipt is
  /// the one the pane holds now, so its hook and cooperative signals keep counting.
  func issueAgentDispatch(
    boundTo target: TabResolvedTarget, purpose: AgentDispatchBinding.Purpose = .dispatch, taskBody: String? = nil,
    serves: String? = nil, notify: Bool = false
  ) throws -> AgentDispatchSnapshot {
    let binding = try currentTaskBinding(target, purpose: purpose)
    guard taskBody != nil || agentDispatchStore.pendingSnapshot(surfaceID: binding.surfaceID, purpose: purpose) == nil
    else {
      throw AgentDispatchStoreError.surfacePending
    }
    let issued = try agentDispatchStore.issue(taskBody: taskBody, serves: serves, notify: notify)
    do {
      try agentDispatchStore.bind(
        dispatchID: issued.record.id,
        binding: binding
      )
    } catch {
      agentDispatchStore.cancelIssuance(dispatchID: issued.record.id)
      throw error
    }
    return agentDispatchStore.snapshot(dispatchID: issued.record.id) ?? issued
  }

  func cancelAgentDispatchIssuance(dispatchID: String) {
    agentDispatchStore.cancelIssuance(dispatchID: dispatchID)
  }

  func agentScreenDetection(surfaceID: UUID) -> AgentScreenDetection? {
    activeWorktreeStates.lazy.compactMap { $0.lastAgentScreenScanBySurface[surfaceID]?.detection }
      .first
  }

  /// The time of the last text of the person that the present turn of the pane can answer.
  func personTextTime(in surfaceID: UUID) -> Date? {
    activeWorktreeStates.lazy.compactMap { $0.turnAuthors[surfaceID]?.textTime }.first
  }

  /// The line about this question started the present turn of the pane.
  func canPassOnAnswer(to question: String, in surfaceID: UUID) -> Bool {
    refreshEvidenceEpoch(surfaceID: surfaceID)
    return state(ofSurface: surfaceID)?.answerHandOvers[surfaceID]?.permits(question) == true
  }

  private func answerInput() -> HeldMessageQueue.AnswerInput {
    .init(
      takeText: { [weak self] pane, hookStartedAt in
        self?.refreshEvidenceEpoch(surfaceID: pane)
        return self?.state(ofSurface: pane)?.answerHandOvers[pane]?.takeText(hookStartedAt: hookStartedAt)
      },
      isQueued: { [weak self] pane, text in
        self?.refreshEvidenceEpoch(surfaceID: pane)
        return self?.state(ofSurface: pane)?.answerHandOvers[pane]?.isQueued(text) == true
      },
      reminded: { [weak self] pane, questions in
        self?.state(ofSurface: pane)?.noteAnswerReminder(of: questions, surfaceID: pane)
      })
  }

  /// The coordinator's current resolution for readiness (docs-ai 079): the reducer
  /// entry drops reason-only changes from emission, and the published pane decision
  /// is held back during an OSC withdrawal, so neither carries the live reason.
  func agentCurrentDecision(surfaceID: UUID) -> AgentStateDecision? {
    activeWorktreeStates.lazy.compactMap { $0.agentDetectionCoordinators[surfaceID]?.decision }.first
  }

  /// The view of a pane that `agents wait`, `agents dispatch`, and the workflow
  /// runner evaluate (docs-ai 064.012/014, 079): the reducer's entry plus the live
  /// terminal evidence, including the coordinator's current decision.
  func agentConditionSnapshot(surfaceID: UUID, agent: ActiveAgentEntry?) -> AgentConditionSnapshot {
    let observed = agentObservationSnapshot(surfaceID: surfaceID)
    let evidence = currentAgentSignalEvidence(surfaceID: surfaceID)
    return AgentConditionSnapshot(
      agent: agent,
      signal: evidence.activeTerminal,
      changedSignal: evidence.latest,
      revision: observed?.revision ?? 0,
      isLive: isSurfaceLive(surfaceID),
      signals: agentSignalsPayload(surfaceID: surfaceID),
      screenDetection: agentScreenDetection(surfaceID: surfaceID),
      decision: agentCurrentDecision(surfaceID: surfaceID)
    )
  }

  func agentDispatchSnapshot(dispatchID: String) -> AgentDispatchSnapshot? {
    agentDispatchStore.snapshot(dispatchID: dispatchID)
  }

  func pendingWorkflowStepID(surfaceID: UUID) -> String? {
    agentDispatchStore.pendingSnapshot(surfaceID: surfaceID, purpose: .workflowStep)?.record.id
  }

  func pendingAgentDispatchSnapshot(surfaceID: UUID) -> AgentDispatchSnapshot? {
    agentDispatchStore.pendingSnapshot(surfaceID: surfaceID)
  }

  func completeAgentDispatch(
    dispatchID: String,
    outcome: DispatchCompletionOutcome,
    summary: String,
    callerSurfaceID: UUID
  ) throws -> AgentDispatchMutationResult {
    try agentDispatchStore.complete(
      dispatchID: dispatchID,
      outcome: outcome,
      summary: summary,
      callerSurfaceID: callerSurfaceID
    )
  }

  /// Completes the caller pane's current pending dispatch (see `AgentDispatchStore.complete(surfaceID:)`).
  func completeAgentDispatch(
    surfaceID: UUID,
    outcome: DispatchCompletionOutcome,
    summary: String
  ) throws -> AgentDispatchMutationResult {
    try agentDispatchStore.complete(surfaceID: surfaceID, outcome: outcome, summary: summary)
  }

  func abandonAgentDispatch(dispatchID: String, reason: String) async throws
    -> AgentDispatchMutationResult
  {
    try await heldMessages.abandon(dispatchID: dispatchID, reason: reason)
  }

  func settleWorkflowActivation(dispatchID: String, result: AgentDispatchStore.WorkflowSettlement) {
    agentDispatchStore.settleWorkflow(dispatchID: dispatchID, result: result)
  }

  func observeAgentDispatch(dispatchID: String) throws -> AgentDispatchObservationStream {
    try agentDispatchStore.observe(dispatchID: dispatchID)
  }

  func revalidateAgentDispatch(_ event: AgentDispatchObservation) -> AgentDispatchObservation {
    agentDispatchStore.revalidate(event)
  }

  func agentDispatchSubscriberCount(dispatchID: String) -> Int {
    agentDispatchStore.subscriberCount(dispatchID: dispatchID)
  }

  func eventStream() -> AsyncStream<TerminalClient.Event> {
    eventContinuation?.finish()
    let (stream, continuation) = AsyncStream.makeStream(
      of: TerminalClient.Event.self,
      bufferingPolicy: .bufferingNewest(Self.eventBufferCap)
    )
    eventContinuation = continuation
    lastNotificationCounts = nil
    // A new subscriber must be re-seeded with current state, so the dedup cache
    // can't suppress the next emit as a duplicate of one the old stream saw.
    eventCoalescer.reset()
    if !pendingEvents.isEmpty {
      let bufferedEvents = pendingEvents
      pendingEvents.removeAll()
      for event in bufferedEvents {
        if case .notificationIndicatorChanged = event {
          continue
        }
        continuation.yield(event)
      }
    }
    emitNotificationIndicatorCountIfNeeded()
    refreshMissionPauseCommands()
    if !agentRecords.stoppedAgents.isEmpty {
      emit(.stoppedAgentsChanged(agentRecords.stoppedAgents))
    }
    if !needsYou.items.isEmpty {
      emit(.needsYouChanged(needsYou.items, new: []))
    }
    if let rows = missionList.rows {
      emit(.missionsChanged(rows, coordinators: missionList.coordinators))
    }
    return stream
  }

  private func offerNotice(_ notice: TaskNotice) {
    guard notice.recipient == CoordinationStore.personID else { return heldMessages.offerNotice(notice) }
    do {
      guard let store = agentDispatchStore.coordination else { return }
      if let shown = try store.missionNotice(notice) {
        emit(.missionNotice(shown))
      } else if notice.item.kind != .memberGone {
        return
      }
      // The Needs You list shows a lead that is gone, so its notice does not wait either.
      try store.markInboxDelivered(id: notice.item.id, for: notice.recipient)
    } catch {
      terminalLogger.warning("Could not show a notice of a Mission to the person.", error: error)
    }
  }

  func pane(ofAgent agentID: String) -> AgentPane? {
    guard let store = agentDispatchStore.coordination else { return nil }
    let pane =
      store.inboxPane(for: agentID) ?? (try? store.agent(id: agentID)).flatMap { UUID(uuidString: $0.lastPane) }
    return pane.flatMap(self.pane(at:))
  }

  func pane(at surfaceID: UUID) -> AgentPane? {
    states.values.lazy.compactMap { state in
      state.tabId(containing: surfaceID).map {
        AgentPane(worktreeID: state.worktreeID, tabID: $0, surfaceID: surfaceID)
      }
    }.first
  }

  func state(
    for worktree: Worktree,
    runSetupScriptIfNew: () -> Bool = { false }
  ) -> WorktreeTerminalState {
    if let existing = states[worktree.id] {
      existing.setDefaultFontSize(preferredFontSize)
      if runSetupScriptIfNew() {
        existing.enableSetupScriptIfNeeded()
      }
      return existing
    }
    let runSetupScript = runSetupScriptIfNew()
    let state = WorktreeTerminalState(
      runtime: runtime!,
      worktree: worktree,
      runSetupScript: runSetupScript,
      defaultFontSize: preferredFontSize,
      targetHandleRegistry: targetHandleRegistry,
      skipsSurfaceCreationForTesting: skipsSurfaceCreationForTesting
    )
    state.setNotificationsEnabled(notificationsEnabled)
    state.setCommandFinishedNotification(
      enabled: commandFinishedNotificationEnabled,
      threshold: commandFinishedNotificationThreshold
    )
    state.setRemoteAgentDetectionConsent(remoteAgentDetectionConsent)
    wireRemoteCallbacks(of: state, worktree: worktree)
    state.undoCloseTimeout = closeUndoStack.timeout
    state.onCloseRecorded = { [weak self] record in
      guard let self else { return }
      closeUndoStack.recordClose(record, clearingRedo: !isRedoingClose)
    }
    state.onRetainedSurfaceExited = { [weak self] surfaceID in
      self?.closeUndoStack.discardSurface(id: surfaceID)
    }
    state.onManagedHookReadopted = { [weak self] surfaceID, registration in
      guard let self else { return }
      // The close revoked the hook; the process kept its token and forwarding
      // record, so register the same token again under a fresh evidence epoch
      // and keep the record out of retirement for good.
      deferredForwardingRecords.removeValue(forKey: surfaceID)
      _ = agentObservationStore.registerManagedHook(registration, surfaceID: surfaceID)
    }
    state.onSurfacesReset = { [weak self] in
      self?.closeUndoStack.discard { $0 == worktree.id }
    }
    state.onUndoRequested = { [weak self] in
      self?.undoClose() ?? false
    }
    state.onRedoRequested = { [weak self] in
      self?.redoClose() ?? false
    }
    state.isSelected = { [weak self] in
      self?.selectedWorktreeID == worktree.id
    }
    state.onPersonInput = { [weak heldMessages] in heldMessages?.personEdited($0) }
    state.missionPaneRole = { [weak missionList] in missionList?.panes[$0] }
    state.coordinatorQuestions = { [weak missionList] in missionList?.coordinatorQuestions(at: $0) }
    state.onNotificationReceived = { [weak self] surfaceID, title, body, isViewed in
      self?.emit(
        .notificationReceived(
          worktreeID: worktree.id,
          surfaceID: surfaceID,
          title: title,
          body: body,
          isViewed: isViewed
        )
      )
    }
    state.onNotificationIndicatorChanged = { [weak self] in
      self?.emitNotificationIndicatorCountIfNeeded()
    }
    state.onTabCreated = { [weak self] in
      self?.emit(.tabCreated(worktreeID: worktree.id))
    }
    state.onTabClosed = { [weak self, weak state] in
      guard let self else { return }
      let remaining = state?.tabManager.tabs.count ?? 0
      emit(.tabClosed(worktreeID: worktree.id, remainingTabs: remaining))
    }
    state.onFocusChanged = { [weak self] surfaceID in
      self?.emit(.focusChanged(worktreeID: worktree.id, surfaceID: surfaceID))
    }
    state.onTaskStatusChanged = { [weak self] status in
      self?.emit(.taskStatusChanged(worktreeID: worktree.id, status: status))
    }
    configureAgentObservationCallbacks(state)
    state.onRunScriptStatusChanged = { [weak self] isRunning in
      self?.emit(.runScriptStatusChanged(worktreeID: worktree.id, isRunning: isRunning))
    }
    state.onCommandPaletteToggle = { [weak self] in
      self?.emit(.commandPaletteToggleRequested(worktreeID: worktree.id))
    }
    state.onSetupScriptConsumed = { [weak self] in
      self?.emit(.setupScriptConsumed(worktreeID: worktree.id))
    }
    state.onFontSizeAdjusted = { [weak self] in
      self?.syncPreferredFontSize(from: worktree.id)
    }
    state.onCustomCommandSucceeded = { [weak self] name, durationMs in
      self?.emit(
        .customCommandSucceeded(worktreeID: worktree.id, name: name, durationMs: durationMs))
    }
    state.pendingLayoutSnapshot = pendingRemoteLayouts[worktree.id]
    states[worktree.id] = state
    terminalLogger.info("Created terminal state for worktree \(worktree.id)")
    return state
  }

  private func configureAgentObservationCallbacks(_ state: WorktreeTerminalState) {
    state.onAgentEntryChanged = { [weak self, weak state] entry in
      guard let self else { return }
      let beganWorking = agentObservationStore.publishAgentChanged(entry)
      refreshEvidenceEpoch(surfaceID: entry.surfaceID)
      if beganWorking,
        let evidenceEpoch = agentObservationStore.currentEvidenceEpoch(surfaceID: entry.surfaceID)
      {
        agentDispatchStore.noteActivity(surfaceID: entry.surfaceID, evidenceEpoch: evidenceEpoch)
      }
      // Before the session: when the store refuses it, the next resume still knows the process that owns it.
      if let paneState = state?.surfaceAgentStates[entry.surfaceID] {
        agentRecords.noteProcesses([paneState.launchProcess, paneState.agentProcess], surfaceID: entry.surfaceID)
      }
      // A new exact session can arrive with the last idle state of the previous one.
      agentRecords.detected(entry)
      let hookCountsTurns = agentObservationStore.hookNamesTurns(surfaceID: entry.surfaceID)
      heldMessages.targetChanged(
        entry.surfaceID.uuidString, state: entry.displayState, reason: entry.stateDecision?.reason,
        hookCountsTurns: hookCountsTurns
      ) {
        if case .programStatus(let status) = entry.stateDecision?.reason, status != .done {
          return status == .error ? .failed : .interrupted
        }
        // The hook reports this turn, also when the composer has a draft.
        if hookCountsTurns { return .finished }
        guard let state, entry.remote == nil else { return .interrupted }
        return state.isComposerClearForTurnEnd(surfaceID: entry.surfaceID) ? .finished : .interrupted
      }
      emit(.agentEntryChanged(entry))
    }
    state.onAgentEntryRemoved = { [weak self, weak state] surfaceID in
      guard let self else { return }
      revokeManagedHook(surfaceID: surfaceID, state: state)
      agentObservationStore.publishAgentRemoved(surfaceID: surfaceID)
      // Closing a pane removes its surface, then its agent entry, then reports the close:
      // there the close names the drop.
      if state?.surfaceView(for: surfaceID) != nil { heldMessages.targetAgentGone(surfaceID.uuidString) }
      emit(.agentEntryRemoved(surfaceID))
    }
    state.onSurfaceClosed = { [weak self, weak state] surfaceID in
      guard let self else { return }
      revokeManagedHook(surfaceID: surfaceID, state: state)
      agentObservationStore.publishSurfaceClosed(surfaceID: surfaceID)
      agentDispatchStore.surfaceClosed(surfaceID: surfaceID)
      heldMessages.targetClosed(surfaceID.uuidString)
      agentRecords.surfaceClosed(surfaceID, isRetained: state?.isRetainedForUndo(surfaceID) == true)
    }
    state.onLaunchedAgentEnded = { [weak self, weak state] surfaceID in
      guard let self else { return }
      // No probe saw the agent, so no entry goes away and revokes its hook. The replacement of an agent that Prowl saw
      // manages the hooks itself.
      if state?.surfaceAgentStates[surfaceID]?.detectedAgent == nil {
        revokeManagedHook(surfaceID: surfaceID, state: state)
      }
      // A Mission member keeps its work. Other undelivered task pointers are gone (A4b).
      heldMessages.targetAgentGone(surfaceID.uuidString)
      // Before the record ends: the settlement reads it after the completion window.
      if let agentID = agentRecords.agentID(surfaceID: surfaceID) {
        agentDispatchStore.agentEnded(agentID: agentID)
      }
      agentRecords.agentEnded(surfaceID)
    }
    state.onAgentProfileSurfacePrepared = { [weak self] surfaceID, plan in
      guard let self, containsSurface(surfaceID) else { return false }
      guard let registration = plan.hookRegistration else { return true }
      _ = agentObservationStore.registerManagedHook(registration, surfaceID: surfaceID)
      return true
    }
  }

  /// The remote callbacks of a worktree's terminal state: the L0 consent question
  /// (docs-ai 082) and a remote tab that did not start (084 C3b).
  private func wireRemoteCallbacks(of state: WorktreeTerminalState, worktree: Worktree) {
    state.onRemoteAgentConsentNeeded = { [weak self] surfaceID, destination in
      self?.emit(
        .remoteAgentConsentNeeded(worktreeID: worktree.id, surfaceID: surfaceID, destination: destination))
    }
    state.onRemoteTerminalFailed = { [weak self] message in
      self?.emit(.remoteTerminalFailed(worktreeID: worktree.id, message: message))
    }
    // A remote pane started: the folder's live tabs replace its saved layout from now on,
    // in the save and for the next empty open.
    state.onRemoteLaunchStarted = { [weak self, weak state] in
      self?.pendingRemoteLayouts.removeValue(forKey: worktree.id)
      state?.pendingLayoutSnapshot = nil
    }
  }

  @discardableResult
  private func createTabAsync(
    in worktree: Worktree,
    runSetupScriptIfNew: Bool,
    initialInput: String? = nil,
    workingDirectory: URL? = nil,
    autoCloseOnSuccess: Bool = false,
    customCommandName: String? = nil,
    customCommandIcon: String? = nil
  ) -> TerminalTabID? {
    let state = state(for: worktree) { runSetupScriptIfNew }
    let setupScript: String?
    // Skip setup injection when auto-close is requested so the setup script's
    // own exit code cannot trigger the close before the user's command runs.
    if !autoCloseOnSuccess, state.needsSetupScript() {
      @SharedReader(.repositorySettings(worktree.repositoryLocation))
      var settings = RepositorySettings.default
      setupScript = settings.setupScript
    } else {
      setupScript = nil
    }
    let tabId = state.createTab(
      setupScript: setupScript,
      initialInput: initialInput,
      workingDirectoryOverride: workingDirectory
    )
    if let tabId, let surfaceId = state.focusedSurfaceId(in: tabId) {
      if autoCloseOnSuccess {
        state.markSurfaceForAutoClose(surfaceId)
      }
      if let customCommandName {
        state.markSurfaceForCustomCommand(surfaceId, name: customCommandName)
      }
      if let customCommandIcon {
        state.applyCustomCommandIcon(customCommandIcon, surfaceId: surfaceId)
      }
    }
    return tabId
  }

  private func createSplitAsync(
    in worktree: Worktree,
    direction: UserCustomSplitDirection,
    initialInput: String,
    autoCloseOnSuccess: Bool,
    customCommandName: String? = nil,
    customCommandIcon: String? = nil
  ) {
    let state = state(for: worktree)
    guard
      let newSurfaceId = state.createSplitOnFocusedSurface(
        direction: direction,
        initialInput: initialInput
      )
    else {
      return
    }
    if autoCloseOnSuccess {
      state.markSurfaceForAutoClose(newSurfaceId)
    }
    if let customCommandName {
      state.markSurfaceForCustomCommand(newSurfaceId, name: customCommandName)
    }
    if let customCommandIcon {
      state.applyCustomCommandIcon(customCommandIcon, surfaceId: newSurfaceId)
    }
  }

  @discardableResult
  func closeFocusedTab(in worktree: Worktree) -> Bool {
    let state = state(for: worktree)
    return state.closeFocusedTab()
  }

  @discardableResult
  func closeFocusedSurface(in worktree: Worktree) -> Bool {
    let state = state(for: worktree)
    return state.closeFocusedSurface()
  }

  /// Restores the most recent close that is still restorable. Entries whose
  /// worktree is gone or whose tab changed shape since the close are freed and
  /// skipped. Returns `false` when nothing was restored, so the key falls
  /// through to the terminal program.
  @discardableResult
  func undoClose() -> Bool {
    while let record = closeUndoStack.popUndo() {
      guard let state = states[record.worktreeID] else {
        free(record.retainedSurfaces)
        continue
      }
      switch record {
      case .pane(let worktreeID, let pane):
        guard state.restore(pane: pane) else {
          free([pane.view])
          continue
        }
        agentRecords.surfaceRestored(pane.view.id)
        closeUndoStack.recordReopen(.pane(worktreeID: worktreeID, surfaceID: pane.view.id))
        emit(.tabRestored(worktreeID: worktreeID, tabID: pane.tabID))
        return true
      case .tabs(let worktreeID, let tabs):
        // Each record's index was taken from the array as it shrank, so the
        // batch replays in reverse to land every tab back where it was.
        var restored: [TerminalTabID] = []
        for tab in tabs.reversed() {
          if state.restore(tab: tab, select: tabs.count == 1 || tab.wasSelected) {
            restored.append(tab.tabID)
            for leaf in tab.tree.leaves() { agentRecords.surfaceRestored(leaf.id) }
          } else {
            free(tab.tree.leaves())
          }
        }
        guard !restored.isEmpty else { continue }
        closeUndoStack.recordReopen(.tabs(worktreeID: worktreeID, restored.reversed()))
        let revealed = tabs.first { $0.wasSelected && restored.contains($0.tabID) }?.tabID ?? restored.last
        if let revealed {
          emit(.tabRestored(worktreeID: worktreeID, tabID: revealed))
        }
        return true
      }
    }
    return false
  }

  /// Closes again what the last undo restored, without a confirmation prompt.
  @discardableResult
  func redoClose() -> Bool {
    guard let record = closeUndoStack.popRedo(), let state = states[record.worktreeID] else {
      return false
    }
    isRedoingClose = true
    defer { isRedoingClose = false }
    switch record {
    case .pane(_, let surfaceID):
      return state.closeSurface(id: surfaceID, confirmation: .skip)
    case .tabs(_, let tabIDs):
      let present = tabIDs.filter { id in state.tabManager.tabs.contains { $0.id == id } }
      guard !present.isEmpty else { return false }
      state.closeTabs(present)
      return true
    }
  }

  /// Final disposal of retained surfaces: whatever the close deferred for a
  /// possible restore is released now.
  private func free(_ surfaces: [GhosttySurfaceView]) {
    let surfaceIDs = surfaces.map(\.id)
    agentRecords.surfacesFreed(surfaceIDs)
    for state in states.values {
      state.dropProgramStatusStores(forSurfaceIDs: surfaceIDs)
    }
    for surface in surfaces {
      if let record = deferredForwardingRecords.removeValue(forKey: surface.id) {
        retireForwardingRecord(record)
      }
      surface.closeSurface()
    }
  }

  private func revokeManagedHook(
    surfaceID: UUID,
    state: WorktreeTerminalState?,
    invalidatingEvidence: Bool = false
  ) {
    guard
      let record = agentObservationStore.revokeManagedHook(
        surfaceID: surfaceID, invalidatingEvidence: invalidatingEvidence)
    else { return }
    if state?.isRetainedForUndo(surfaceID) == true {
      deferredForwardingRecords[surfaceID] = record
    } else {
      retireForwardingRecord(record)
    }
  }

  func prune(keeping worktreeIDs: Set<Worktree.ID>, preservingRepositoryIDs: Set<Repository.ID> = []) {
    // IDs are compared without trailing slashes: a failed repository's ID comes
    // from its entry path, which lacks the slash that a path URL gains while the
    // directory exists.
    let failedIDs = Set(preservingRepositoryIDs.map(PathPolicy.trimmingTrailingSlashes))
    // A failed load is not evidence that its terminal sessions were removed.
    let preservedIDs = states.compactMap { id, state in
      failedIDs.contains(PathPolicy.trimmingTrailingSlashes(state.repositoryID)) ? id : nil
    }
    let worktreeIDs = worktreeIDs.union(preservedIDs)
    var removed: [WorktreeTerminalState] = []
    var removedIDs: Set<Worktree.ID> = []
    for (id, state) in states where !worktreeIDs.contains(id) {
      removed.append(state)
      removedIDs.insert(id)
    }
    closeUndoStack.discard { removedIDs.contains($0) }
    // A removed remote folder's saved layout goes with it. One that never loaded has no state
    // here (its host is unreachable, or remote folders are off), so it is kept.
    for id in removedIDs { pendingRemoteLayouts.removeValue(forKey: id) }
    for state in removed {
      state.closeAllSurfaces()
    }
    if !removed.isEmpty {
      terminalLogger.info("Pruned \(removed.count) terminal state(s)")
    }
    states = states.filter { worktreeIDs.contains($0.key) }
    eventCoalescer.forget(worktreeIDs: removedIDs)
    emitNotificationIndicatorCountIfNeeded()
  }

  /// Every worktree state, including ones without tabs.
  var allWorktreeStates: [WorktreeTerminalState] { Array(states.values) }

  var activeWorktreeStates: [WorktreeTerminalState] {
    states.values.filter { !$0.tabManager.tabs.isEmpty }
  }

  func hasProtectedPanes(in worktreeID: Worktree.ID) -> Bool {
    stateIfExists(for: worktreeID)?.archiveCloseCheck().protectedPanes.isEmpty == false
  }

  func stateIfExists(for worktreeID: Worktree.ID) -> WorktreeTerminalState? {
    states[worktreeID]
  }

  /// Map of shell child PIDs to their owning pane across all live worktree
  /// states, for the CLI service's caller-pane resolution.
  func paneByShellPID() -> [pid_t: CallerPane] {
    var map: [pid_t: CallerPane] = [:]
    for (worktreeID, state) in states {
      for (surfaceID, pid) in state.shellPIDsBySurface() {
        map[pid] = CallerPane(worktreeID: worktreeID, surfaceID: surfaceID)
      }
    }
    return map
  }

  /// Nil when no Mission can start in this process: the switch is off, or a second instance has no store.
  var missions: CoordinationStore? {
    FeatureFlags.liveValue.missions ? agentDispatchStore.coordination : nil
  }

  /// The one resolution of a CLI caller to its pane.
  func callerPane(for context: CLICommandContext) -> CallerPane? {
    CallerPaneResolver.pane(for: context, paneByShellPID: paneByShellPID())
  }

  /// The pane of the launch that the member token of the caller names. The caller has the limits of that member; it is
  /// not in the pane and does not act for it, so only `MissionCommandGuard` asks.
  func paneOfMemberToken(for context: CLICommandContext) -> UUID? {
    context.memberToken.flatMap(pane(memberToken:))
  }

  func pane(memberToken token: String) -> UUID? {
    states.values.lazy.flatMap(\.surfaces.values).first { $0.memberToken == token }?.id
  }

  func stateContaining(tabId: TerminalTabID) -> WorktreeTerminalState? {
    activeWorktreeStates.first { $0.surfaceView(for: tabId) != nil }
  }

  func hasManagedHookForTesting(surfaceID: UUID) -> Bool {
    agentObservationStore.hasManagedHook(surfaceID: surfaceID)
  }

  func forwardingRecordStoreForTesting() -> CodexForwardingRecordStore? {
    forwardingRecordStore()
  }

  private func containsSurface(_ surfaceID: UUID) -> Bool {
    states.values.contains { $0.surfaceView(for: surfaceID) != nil }
  }

  /// Closes the pane of a member that gets a new session. Undo must not bring the earlier session back.
  func closeReplacedPane(_ surfaceID: UUID) {
    _ = states.values.first { $0.surfaceView(for: surfaceID) != nil }?
      .closeSurface(id: surfaceID, confirmation: .skip, retainForUndo: false)
  }

  /// Whether the pane hosts a detected agent now; nil when no worktree has the pane.
  func paneHostsAgent(_ surfaceID: UUID) -> Bool? {
    guard let state = states.values.first(where: { $0.surfaceView(for: surfaceID) != nil }) else { return nil }
    return state.surfaceAgentStates[surfaceID]?.detectedAgent != nil
  }

  @discardableResult
  func broadcastCommittedText(
    _ text: String,
    from primaryTabID: TerminalTabID,
    to selectedTabIDs: Set<TerminalTabID>
  ) -> Int {
    var mirrored = 0
    for tabId in selectedTabIDs where tabId != primaryTabID {
      if stateContaining(tabId: tabId)?.insertCommittedText(text, in: tabId) == true {
        mirrored += 1
      } else {
        terminalLogger.debug("Broadcast text failed for tab \(tabId)")
      }
    }
    return mirrored
  }

  @discardableResult
  func broadcastMirroredKey(
    _ key: MirroredTerminalKey,
    from primaryTabID: TerminalTabID,
    to selectedTabIDs: Set<TerminalTabID>
  ) -> Int {
    var mirrored = 0
    for tabId in selectedTabIDs where tabId != primaryTabID {
      if stateContaining(tabId: tabId)?.applyMirroredKey(key, in: tabId) == true {
        mirrored += 1
      } else {
        terminalLogger.debug("Broadcast key failed for tab \(tabId)")
      }
    }
    return mirrored
  }

  func taskStatus(for worktreeID: Worktree.ID) -> WorktreeTaskStatus? {
    states[worktreeID]?.taskStatus
  }

  /// Whether the worktree holds an agent awaiting an answer. Paired with
  /// `taskStatus(for:)` at the sidebar row so a blocked agent reads as needing
  /// input rather than as work in progress.
  func hasBlockedAgent(for worktreeID: Worktree.ID) -> Bool {
    states[worktreeID]?.hasBlockedAgent == true
  }

  /// Whether the worktree holds a working or blocked agent. The sidebar row
  /// uses it to tell agent work from a command that reports progress.
  func hasBusyAgent(for worktreeID: Worktree.ID) -> Bool {
    states[worktreeID]?.hasBusyAgent == true
  }

  func isRunScriptRunning(for worktreeID: Worktree.ID) -> Bool {
    states[worktreeID]?.isRunScriptRunning == true
  }

  func setNotificationsEnabled(_ enabled: Bool) {
    notificationsEnabled = enabled
    for state in states.values {
      state.setNotificationsEnabled(enabled)
    }
    emitNotificationIndicatorCountIfNeeded()
  }

  func setCommandFinishedNotification(enabled: Bool, threshold: Int) {
    commandFinishedNotificationEnabled = enabled
    commandFinishedNotificationThreshold = threshold
    for state in states.values {
      state.setCommandFinishedNotification(enabled: enabled, threshold: threshold)
    }
  }

  func hasUnseenNotifications(for worktreeID: Worktree.ID) -> Bool {
    states[worktreeID]?.hasUnseenNotification == true
  }

  func latestUnreadNotificationLocation() -> NotificationLocation? {
    var bestLocation: NotificationLocation?
    var bestCreatedAt: Date?
    for (worktreeID, state) in states {
      for notification in state.unreadNotifications() {
        if let bestCreatedAt, bestCreatedAt >= notification.createdAt {
          break
        }
        guard let tabID = state.tabID(containing: notification.surfaceId) else {
          continue
        }
        bestLocation = NotificationLocation(
          worktreeID: worktreeID,
          tabID: tabID,
          surfaceID: notification.surfaceId,
          notificationID: notification.id
        )
        bestCreatedAt = notification.createdAt
        break
      }
    }
    return bestLocation
  }

  @discardableResult
  func focusSurface(worktreeID: Worktree.ID, surfaceID: UUID) -> Bool {
    states[worktreeID]?.focusSurface(id: surfaceID) == true
  }

  func markNotificationRead(worktreeID: Worktree.ID, notificationID: UUID) {
    states[worktreeID]?.markNotificationRead(id: notificationID)
  }

  func markNotificationsRead(worktreeID: Worktree.ID, surfaceID: UUID) {
    states[worktreeID]?.markNotificationsRead(forSurfaceID: surfaceID)
  }

  func surfaceBackgroundOpacity() -> Double {
    runtime?.backgroundOpacity() ?? 1.0
  }

  /// The color that a terminal surface fills its background with, before the opacity.
  func surfaceBackgroundColor() -> NSColor {
    runtime?.backgroundColor() ?? .windowBackgroundColor
  }

  func unfocusedSplitOverlay() -> (fill: Color?, opacity: Double) {
    guard let runtime else { return (nil, 0) }
    return (runtime.unfocusedSplitFill(), runtime.unfocusedSplitOverlayOpacity())
  }

  func splitDividerAppearance() -> (color: Color?, width: CGFloat?) {
    guard let runtime else { return (nil, nil) }
    return (runtime.splitDividerColor(), runtime.splitDividerWidth())
  }

  var preferredFontSizeForTesting: Float32? {
    preferredFontSize
  }

  func syncPreferredFontSize(from worktreeID: Worktree.ID) {
    guard let state = states[worktreeID] else { return }
    let fontSize = state.focusedFontSize()
    let normalized = normalizedFontSize(fontSize)
    guard preferredFontSize != normalized else { return }
    preferredFontSize = normalized
    for worktreeState in states.values {
      worktreeState.setDefaultFontSize(normalized)
    }
    emit(.fontSizeChanged(normalized))
  }

  /// `nil` when `fontSize` equals the config's size, so the config stays in charge.
  private func normalizedFontSize(_ fontSize: Float32?) -> Float32? {
    guard let fontSize else { return nil }
    let epsilon: Float32 = 0.01
    if abs(fontSize - baselineFontSize) <= epsilon {
      return nil
    }
    return fontSize
  }

  /// The config's `font-size`, read each time so a reloaded config counts.
  private var baselineFontSize: Float32 {
    runtime?.defaultFontSize() ?? Self.previewBaselineFontSize
  }

  private static let previewBaselineFontSize: Float32 = 13

  private func refreshMissionPauseCommands() {
    guard let missions else { return }
    emit(.missionPauseCommandsChanged(MissionPauseCommand.commands(in: missions)))
  }

  private func emit(_ event: TerminalClient.Event) {
    guard eventCoalescer.shouldEmit(event) else { return }
    #if DEBUG
      ReminderRecorder.shared?.record(event)
    #endif
    guard let eventContinuation else {
      if pendingEvents.count >= Self.pendingEventCap {
        pendingEvents.removeFirst()
        terminalLogger.debug("Dropped oldest pending terminal event (backlog cap reached)")
      }
      pendingEvents.append(event)
      return
    }
    if case .dropped(.reconsiderMerge) = eventContinuation.yield(event) {
      terminalLogger.warning("Skipped a merge check because the terminal event buffer was full.")
    }
  }

  private func emitNotificationIndicatorCountIfNeeded() {
    let count = states.values.reduce(0) { count, state in
      count + (state.hasUnseenNotification ? 1 : 0)
    }
    let prompts = missionList.prompts
    let dockCount = Self.dockCount(
      unread: states.values.map(\.unreadNotificationIDs),
      promptNotices: Set(states.values.flatMap { state in prompts.compactMap { state.missionPrompts[$0]?.sent } }),
      prompts: prompts, openItems: needsYou.items)
    if lastNotificationCounts.map({ $0 == (count, dockCount) }) != true {
      lastNotificationCounts = (count, dockCount)
      emit(.notificationIndicatorChanged(count: count, dockCount: dockCount))
    }
  }

  /// `unread` has the unread notifications of each worktree. A prompt counts until its answer, so the notification
  /// about it does not count again. An item about the same pane also counts for its prompt. An old result calls nobody.
  nonisolated static func dockCount(
    unread: [[WorktreeTerminalNotification.ID]], promptNotices: Set<WorktreeTerminalNotification.ID>,
    prompts: Set<UUID>,
    openItems: [NeedsYouItem]
  ) -> Int {
    unread.count { !promptNotices.isSuperset(of: $0) } + prompts.subtracting(openItems.compactMap(\.surfaceID)).count
      + openItems.count { !$0.isQuiet }
  }

  private func showNeedsYou(_ items: [NeedsYouItem], new: [NeedsYouItem]) {
    let new = new.filter { item in
      // The Mission also reports the prompt in the pane of a role, and the person gets one reminder about it.
      guard case .gate(_, isPrompt: true) = item.kind, let surfaceID = item.surfaceID,
        let state = state(ofSurface: surfaceID)
      else { return true }
      return state.takeGateReminder(surfaceID: surfaceID, stoppedAt: item.time)
    }
    for item in new where item.coordinatorID != nil {
      guard let surfaceID = item.agentID.flatMap({ missionList.surface(of: $0) }) else { continue }
      state(ofSurface: surfaceID)?.noteQuestion(surfaceID: surfaceID)
    }
    emit(.needsYouChanged(items, new: new))
    emitNotificationIndicatorCountIfNeeded()
  }

  private func state(ofSurface surfaceID: UUID) -> WorktreeTerminalState? {
    states.values.first { $0.surfaceView(for: surfaceID) != nil }
  }

  private func remind(of prompt: MissionPrompt, in row: MissionRow) {
    state(ofSurface: prompt.surfaceID)?.remindOfMissionPrompt(
      title: String(localized: "\(row.name) needs you"),
      body: prompt.agent.map { String(localized: "\($0) shows a prompt in its pane and waits for your answer.") }
        ?? String(localized: "The agent that started it shows a prompt in its pane and waits for your answer."),
      surfaceID: prompt.surfaceID)
  }

  func persistLayoutSnapshot() async {
    guard let payload = makeLayoutSnapshotPayload() else {
      terminalLogger.info("[LayoutRestore] persist: no active states, clearing snapshot")
      _ = await layoutPersistence.clearSnapshot()
      return
    }
    terminalLogger.info("[LayoutRestore] persist: saving \(payload.worktrees.count) worktree(s)")
    let saved = await layoutPersistence.saveSnapshot(payload)
    terminalLogger.info("[LayoutRestore] persist: save result=\(saved)")
  }

  func persistLayoutSnapshotSync() {
    guard let payload = makeLayoutSnapshotPayload() else {
      terminalLogger.info("[LayoutRestore] persistSync: no active states, clearing snapshot")
      discardTerminalLayoutSnapshot(
        at: ProwlPaths.terminalLayoutSnapshotURL, fileManager: .default)
      return
    }
    terminalLogger.info(
      "[LayoutRestore] persistSync: saving \(payload.worktrees.count) worktree(s)")
    let saved = saveTerminalLayoutSnapshot(
      payload,
      at: ProwlPaths.terminalLayoutSnapshotURL,
      cacheDirectory: ProwlPaths.cacheDirectory,
      fileManager: .default
    )
    terminalLogger.info("[LayoutRestore] persistSync: save result=\(saved)")
  }

  /// Call this after the layout is saved, as the last step before the app quits.
  func hangUpStartingShells() {
    runtime?.hangUpStartingShells()
  }

  /// The saved layout as read from disk, shared by the provisional and the final restore.
  private var layoutSnapshotLoad: Task<TerminalLayoutSnapshotPayload?, Never>?
  /// Set when the launch restore emitted its result. Later restore requests do nothing.
  private var isLayoutRestoreSettled = false

  func restoreLayoutSnapshot(from worktrees: [Worktree], isProvisional: Bool = false) async {
    guard !isLayoutRestoreSettled else {
      terminalLogger.info("[LayoutRestore] restore: already settled, ignoring")
      return
    }
    let load: Task<TerminalLayoutSnapshotPayload?, Never>
    if let layoutSnapshotLoad {
      load = layoutSnapshotLoad
    } else {
      terminalLogger.info("[LayoutRestore] restore: loading snapshot from disk")
      let layoutPersistence = layoutPersistence
      load = Task { await layoutPersistence.loadSnapshot() }
      layoutSnapshotLoad = load
    }
    let loadedPayload = await load.value
    // Another request can settle the restore while this one waits for the load.
    guard !isLayoutRestoreSettled else {
      terminalLogger.info("[LayoutRestore] restore: settled while loading, ignoring")
      return
    }
    guard let payload = loadedPayload else {
      terminalLogger.info("[LayoutRestore] restore: no snapshot found on disk, skipping")
      isLayoutRestoreSettled = true
      emit(.layoutRestored(selectedWorktreeID: nil))
      return
    }
    if isProvisional,
      let missingID = Self.firstUnrestorableWorktreeID(in: payload, availableWorktrees: worktrees)
    {
      terminalLogger.info(
        "[LayoutRestore] restore: provisional list cannot restore \(missingID), waiting for the live load")
      return
    }
    isLayoutRestoreSettled = true
    terminalLogger.info(
      "[LayoutRestore] restore: loaded snapshot with \(payload.worktrees.count) worktree(s),"
        + " available worktrees=\(worktrees.count)"
    )
    for (index, snapshot) in payload.worktrees.enumerated() {
      terminalLogger.info(
        "[LayoutRestore] restore: snapshot[\(index)] worktreeID=\(snapshot.worktreeID)"
          + " tabs=\(snapshot.tabs.count) selectedTab=\(snapshot.selectedTabID ?? "nil")"
      )
    }
    for (index, worktree) in worktrees.enumerated() {
      terminalLogger.info(
        "[LayoutRestore] restore: available[\(index)] id=\(worktree.id) name=\(worktree.name)")
    }
    let skippedWorktreeIDs = applyLayoutSnapshotPayload(
      payload,
      availableWorktrees: worktrees
    )
    terminalLogger.info("[LayoutRestore] restore: applyResult=\(skippedWorktreeIDs != nil)")
    if let skippedWorktreeIDs {
      let selectedWorktreeID = payload.selectedWorktreeID.flatMap {
        skippedWorktreeIDs.contains($0) ? nil : $0
      }
      terminalLogger.info(
        "[LayoutRestore] restore: emitting layoutRestored selectedWorktreeID=\(selectedWorktreeID ?? "nil")"
      )
      emit(.layoutRestored(selectedWorktreeID: selectedWorktreeID))
    } else {
      terminalLogger.warning(
        "[LayoutRestore] restore: clearing invalid snapshot and emitting failure toast")
      _ = await layoutPersistence.clearSnapshot()
      emit(.layoutRestoreFailed(message: layoutRestoreFailureMessage))
    }
  }

  /// The first saved worktree that a provisional restore cannot bring back: one that
  /// `availableWorktrees` does not hold, or a local one whose directory is gone. A provisional
  /// restore that skipped it would drop its tabs for good, while the live load can still list it.
  nonisolated static func firstUnrestorableWorktreeID(
    in payload: TerminalLayoutSnapshotPayload,
    availableWorktrees: [Worktree],
    fileManager: FileManager = .default
  ) -> Worktree.ID? {
    let worktreeByID = Dictionary(
      availableWorktrees.map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    for snapshot in payload.worktrees {
      guard let worktree = worktreeByID[snapshot.worktreeID] else { return snapshot.worktreeID }
      if let directory = worktree.localURL {
        var isDirectory = ObjCBool(false)
        let exists = fileManager.fileExists(
          atPath: directory.path(percentEncoded: false), isDirectory: &isDirectory)
        if !exists || !isDirectory.boolValue { return snapshot.worktreeID }
      }
    }
    return nil
  }

  /// Saved remote folder layouts that no remote pane has replaced yet (docs-ai 084 C5).
  private var pendingRemoteLayouts: [Worktree.ID: TerminalLayoutSnapshotPayload.SnapshotWorktree] = [:]

  private func makeLayoutSnapshotPayload() -> TerminalLayoutSnapshotPayload? {
    // A remote folder's saved layout that no remote pane has replaced yet (it never opened,
    // its host never answered, or its restored panes still stage) is kept as it was, over
    // its unstarted tabs (docs-ai 084 C5).
    let pending = pendingRemoteLayouts.sorted { $0.key < $1.key }.map(\.value)
    let activeStates = activeWorktreeStates.filter { pendingRemoteLayouts[$0.worktreeID] == nil }
      .sorted { $0.worktreeID < $1.worktreeID }
    terminalLogger.info(
      "[LayoutRestore] makePayload: activeWorktreeStates=\(activeStates.count)"
        + " totalStates=\(states.count) pendingRemote=\(pending.count)"
    )
    guard !activeStates.isEmpty || !pending.isEmpty else {
      return nil
    }

    var snapshotWorktrees: [TerminalLayoutSnapshotPayload.SnapshotWorktree] = []
    snapshotWorktrees.reserveCapacity(activeStates.count)
    let transient = transientLayoutPanes()
    for state in activeStates {
      guard let snapshot = state.makeLayoutSnapshotWorktree(excludingSplits: transient) else {
        terminalLogger.warning(
          "[LayoutRestore] makePayload: failed to snapshot worktree \(state.worktreeID)"
        )
        return nil
      }
      snapshotWorktrees.append(snapshot)
    }
    snapshotWorktrees.append(contentsOf: pending)
    // The selection must name a saved worktree.
    return TerminalLayoutSnapshotPayload(
      selectedWorktreeID: snapshotWorktrees.contains { $0.worktreeID == selectedWorktreeID } ? selectedWorktreeID : nil,
      worktrees: snapshotWorktrees
    )
  }

  /// Returns the IDs of the saved worktrees that were skipped, or `nil` when the
  /// snapshot is invalid and nothing was restored.
  private func applyLayoutSnapshotPayload(
    _ payload: TerminalLayoutSnapshotPayload,
    availableWorktrees: [Worktree]
  ) -> Set<Worktree.ID>? {
    let worktreeByID = Dictionary(
      availableWorktrees.map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    var restoredStates: [WorktreeTerminalState] = []
    restoredStates.reserveCapacity(payload.worktrees.count)
    var skippedWorktreeIDs: Set<Worktree.ID> = []

    for snapshot in payload.worktrees {
      // A coordinator continues in a new tab, and a click on its row is the only way to this folder. A restored shell
      // would stay there for good.
      guard !Repository.isCoordinatorFolder(snapshot.worktreeID) else {
        skippedWorktreeIDs.insert(snapshot.worktreeID)
        continue
      }
      // A remote folder restores when its terminals first open (`pendingLayoutSnapshot`), so
      // launch opens no burst of connections and an unreachable host never drops the local
      // layout. Until a remote pane starts, its saved layout stays in the save (docs-ai 084 C5).
      if RepositoryLocation.hasRemoteForm(snapshot.worktreeID) {
        pendingRemoteLayouts[snapshot.worktreeID] = snapshot
        if let worktree = worktreeByID[snapshot.worktreeID] {
          state(for: worktree).pendingLayoutSnapshot = snapshot
        } else {
          skippedWorktreeIDs.insert(snapshot.worktreeID)
        }
        continue
      }
      // A saved worktree can be gone at launch: it was removed outside Prowl, or its repository
      // failed to load. The rest of the layout is still valid.
      guard let worktree = worktreeByID[snapshot.worktreeID] else {
        terminalLogger.warning(
          "[LayoutRestore] apply: worktreeID \(snapshot.worktreeID) not found in available worktrees"
        )
        skippedWorktreeIDs.insert(snapshot.worktreeID)
        continue
      }
      terminalLogger.info("[LayoutRestore] apply: restoring worktree \(worktree.id)")
      let state = state(for: worktree)
      guard state.applyLayoutSnapshot(snapshot) else {
        terminalLogger.warning(
          "[LayoutRestore] apply: applyLayoutSnapshot failed for \(worktree.id)")
        state.closeAllSurfaces()
        for restored in restoredStates {
          restored.closeAllSurfaces()
        }
        return nil
      }
      restoredStates.append(state)
    }

    terminalLogger.info(
      "[LayoutRestore] apply: successfully restored \(restoredStates.count) worktree(s),"
        + " skipped \(skippedWorktreeIDs.count)")
    return skippedWorktreeIDs
  }

  #if DEBUG
    /// Inert instance for SwiftUI previews — no GhosttyRuntime, all reads return defaults.
    static let preview: WorktreeTerminalManager = {
      let manager = WorktreeTerminalManager(preview: ())
      return manager
    }()

    private init(preview: Void) {
      self.runtime = nil
      self.layoutPersistence = .liveValue
      self.skipsSurfaceCreationForTesting = true
      self.preferredFontSize = nil
      self.agentObservationStore = AgentObservationStore(bufferCapacity: 64)
      self.agentDispatchStore = AgentDispatchStore()
      self.heldMessages = HeldMessageQueue(store: nil)
      self.needsYou = NeedsYouList(store: nil)
      self.missionList = MissionList(store: nil)
      self.agentRecords = AgentRecordBook(store: nil)
      self.heldMessages.tasks = agentDispatchStore
      self.codexConfigReadProcess = CodexConfigReadProcess()
      self.codexShellEnvironmentResolver = { _, _ in nil }
      self.codexVersionQuery = { _, _ in nil }
      self.hookResourcesProvider = { nil }
      self.forwardingRecordBaseDirectory = ProwlPaths.agentHookForwardingDirectory
      self.closeUndoStack = TerminalCloseUndoStack(timeout: .zero)
      configureDispatchEvidence()
    }
  #endif
}
