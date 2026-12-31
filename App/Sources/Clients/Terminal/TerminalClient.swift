import ComposableArchitecture
import Foundation
import ProwlCLIShared

struct TerminalClient {
  var send: @MainActor @Sendable (Command) -> Void
  /// Launches a compiled profile request synchronously and returns the exact tab
  /// and pane identities. This is the CLI/workflow boundary used by workflow starts.
  var launchAgentProfile:
    @MainActor @Sendable (Worktree, AgentProfileLaunchRequest) async -> Result<LaunchedSurface, AgentProfileLaunchError>
  var events: @MainActor @Sendable () -> AsyncStream<Event>
  /// Per-surface multicast stream. Independent from the single-consumer event stream.
  var observeAgentState: @MainActor @Sendable (UUID) -> AgentObservationStream
  var hasProtectedPanes: @MainActor @Sendable (Worktree.ID) -> Bool = { _ in false }
  var canvasFocusedCard: @MainActor @Sendable () -> CanvasCardRef? = { nil }
  /// The card to focus when Canvas returns to `card`: the card itself while its tab is open,
  /// else the selected tab of its worktree, else the selected tab of another open worktree.
  var canvasRestorableCard: @MainActor @Sendable (CanvasCardRef) -> CanvasCardRef? = { $0 }
  var canvasFocusedWorktreeID: @MainActor @Sendable () -> Worktree.ID?
  /// Active surface in the selected tab. Lets the reducer capture the target
  /// synchronously before an async dispatch races against AppKit focus reshuffle
  /// (e.g. when a palette dismisses and the leftmost pane reclaims first responder).
  var selectedSurfaceID: @MainActor @Sendable (Worktree.ID) -> UUID?
  /// Captures source-pane session context for workflow native actions.
  var handoffSessionContextForSurface: @MainActor @Sendable (Worktree.ID, UUID) -> HandoffStore.SessionContext?
  var latestUnreadNotification: @MainActor @Sendable () -> NotificationLocation?
  var focusSurface: @MainActor @Sendable (Worktree.ID, UUID) -> Bool
  var markNotificationRead: @MainActor @Sendable (Worktree.ID, UUID) -> Void
  var markNotificationsReadForSurface: @MainActor @Sendable (Worktree.ID, UUID) -> Void
  /// Resumes the agent of a record (by ID) in a new background tab. Returns when the agent is back, nil then,
  /// or when it is not.
  var resumeAgent: @MainActor @Sendable (String) async -> AgentResumeFailure? = { _ in .other }
  /// Sends an answer of the person. Returns nil when Prowl saved it.
  var answerNeedsYou: @MainActor @Sendable (NeedsYouDecision) async -> NeedsYouFailure? = { _ in .other }
  /// The open pane of an agent record (by ID), or its last pane when the agent ended and the pane is still open.
  var agentPane: @MainActor @Sendable (String) -> AgentPane? = { _ in nil }
  /// Nil when the pane is not open.
  var openPane: @MainActor @Sendable (UUID) -> AgentPane? = { _ in nil }
  /// The person saw the end of a Mission.
  var markMissionSeen: @MainActor @Sendable (String) -> Void = { _ in }
  var keepMissionOpen: @MainActor @Sendable (String, MissionCloseNotice) -> MissionKeepOpenResult = { _, _ in .stale }

  /// Brings the lead of a Mission back. Returns nil then, or why it is not back.
  var recoverMission: @MainActor @Sendable (String, MissionRecovery) async -> String? = { _, _ in
    NeedsYouFailure.other.message
  }
  /// The last teams that closed, up to this number. Nil when Prowl cannot read them.
  var closedMissions: @MainActor @Sendable (Int) -> ClosedMissionPage? = { _ in nil }
  var reopenMission: @MainActor @Sendable (ClosedMission) async -> MissionReopenResult = { _ in
    .failed(NeedsYouFailure.other.message)
  }
  /// The events after a sequence, up to this close and this number. Nil when Prowl cannot read them.
  var closedMissionEvents: @MainActor @Sendable (ClosedMission, _ after: Int, _ limit: Int) -> [MissionLogEvent]? = {
    _, _, _ in nil
  }
  /// Nil when the Mission is not open.
  var missionAdoption: @MainActor @Sendable (String) -> MissionAdoptionOffer? = { _ in nil }
  /// Makes the agent (by ID) the parent. Returns nil then, or why nothing moved.
  var adoptMission: @MainActor @Sendable (MissionAdoptionOffer, String) -> String? = { _, _ in
    NeedsYouFailure.other.message
  }

  /// What the person asked a coordinator of New Mission for. Nil when it has no row.
  var newMissionRequest: @MainActor @Sendable (String) -> NewMissionRequest? = { _ in nil }
  /// Starts a coordinator, or a new agent in the row of a failed one (by ID).
  var startCoordinator: @MainActor @Sendable (NewMissionRequest, _ retrying: String?) -> NewMissionStart = { _, _ in
    .refused(NeedsYouFailure.other.message)
  }
  /// Starts one Mission of the person, without a coordinator.
  var startMission: @MainActor @Sendable (NewMissionLead) async -> NewMissionLeadStart = { _ in
    .refused(NeedsYouFailure.other.message)
  }
  /// The name of the Mission that uses the worktree (by ID).
  var missionUsing: @MainActor @Sendable (Worktree.ID) -> String? = { _ in nil }
  /// The agent of this Profile can ask if the person trusts the worktree. Nil is the folder of the coordinators.
  var asksNewMissionTrust: @MainActor @Sendable (AgentProfile, NewMissionWorktree?) -> Bool = { _, _ in false }
  /// A Mission agent with one of these Profiles has no network in the worktree. Nil is a different one.
  var lacksNetwork: @MainActor @Sendable ([AgentProfile], NewMissionWorktree?) async -> Bool = { _, _ in false }
  /// Ends the pause of all Missions. Nil when there is none.
  var endOfFullPause: @MainActor @Sendable () -> MissionPauseCommand? = { nil }
  /// Closes the pane and the row of a coordinator. Returns nil then, or why both stay.
  var removeCoordinator: @MainActor @Sendable (String) -> String? = { _ in NeedsYouFailure.other.message }

  var setMissionPause: @MainActor @Sendable (MissionPauseCommand) -> Bool = { _ in false }

  enum Command: Equatable {
    case createTab(Worktree, runSetupScriptIfNew: Bool)
    case createTabWithInput(
      Worktree,
      input: String,
      workingDirectory: URL? = nil,
      runSetupScriptIfNew: Bool,
      autoCloseOnSuccess: Bool,
      customCommandName: String? = nil,
      customCommandIcon: String? = nil
    )
    case createSplitWithInput(
      Worktree,
      direction: UserCustomSplitDirection,
      input: String,
      autoCloseOnSuccess: Bool,
      customCommandName: String? = nil,
      customCommandIcon: String? = nil
    )
    case launchAgentProfile(Worktree, plan: AgentProfileLaunchPlan)
    case createTabInDirectory(Worktree, directory: URL)
    case focusOrCreateTabInDirectory(Worktree, directory: URL, title: String?)
    case ensureInitialTab(Worktree, runSetupScriptIfNew: Bool, focusing: Bool)
    case runScript(Worktree, script: String)
    case insertText(Worktree, text: String)
    case stopRunScript(Worktree)
    case closeFocusedTab(Worktree)
    case closeFocusedSurface(Worktree)
    case performBindingAction(Worktree, action: String)
    case performBindingActionOnSurface(Worktree, surfaceID: UUID, action: String)
    case startSearch(Worktree)
    case searchSelection(Worktree)
    case navigateSearchNext(Worktree)
    case navigateSearchPrevious(Worktree)
    case endSearch(Worktree)
    case focusSelectedTab(Worktree)
    case prune(Set<Worktree.ID>)
    case prunePreservingRepositories(keeping: Set<Worktree.ID>, repositoryIDs: Set<Repository.ID>)
    /// A repository the user removed while it was not loaded: its saved remote layout goes too
    /// (docs-ai 084 C5).
    case discardSavedLayout(repositoryID: Repository.ID)
    case setNotificationsEnabled(Bool)
    case setCommandFinishedNotification(enabled: Bool, threshold: Int)
    case setCanvasMode(Bool)
    case setRemoteAgentDetection(RemoteAgentDetectionConsent)
    case setOffersMissionCloseNotices(Bool)
    case setSelectedWorktreeID(Worktree.ID?)
    case saveLayoutSnapshot
    /// Prowl is active again, so the person sees the focused pane.
    /// Saved worktrees that `worktrees` does not hold are skipped. A provisional restore runs
    /// from the cached repository list before the live load. It restores only when that list
    /// holds every saved worktree, so a stale cache does not drop part of the layout; otherwise
    /// the restore waits for the final list. The layout restores once per launch.
    case restoreLayoutSnapshot(worktrees: [Worktree], isProvisional: Bool = false)
    case presentTabIconPicker(Worktree)
  }

  enum Event: Equatable {
    case customCommandSucceeded(worktreeID: Worktree.ID, name: String, durationMs: Int)
    case notificationReceived(worktreeID: Worktree.ID, surfaceID: UUID, title: String, body: String, isViewed: Bool)
    /// The worktrees with an unread notification, and the number for the Dock badge. The second one also has the open
    /// items of the person and the prompts of Mission members.
    case notificationIndicatorChanged(count: Int, dockCount: Int)
    case tabCreated(worktreeID: Worktree.ID)
    case tabClosed(worktreeID: Worktree.ID, remainingTabs: Int)
    /// An undo put a closed tab or pane back. The reducer reveals it: the
    /// worktree in normal mode, the card in Canvas.
    case tabRestored(worktreeID: Worktree.ID, tabID: TerminalTabID)
    case focusChanged(worktreeID: Worktree.ID, surfaceID: UUID)
    case taskStatusChanged(worktreeID: Worktree.ID, status: WorktreeTaskStatus)
    case agentEntryChanged(ActiveAgentEntry)
    case agentEntryRemoved(ActiveAgentEntry.ID)
    /// The agents that stopped when Prowl last quit and can still be resumed (docs-ai 103.028).
    case stoppedAgentsChanged([StoppedAgent])
    /// What only the person can settle. `new` has the items that the person did not get yet (docs-ai 103.032).
    case needsYouChanged([NeedsYouItem], new: [NeedsYouItem])
    case missionNotice(MissionNotice)
    case reconsiderMerge(ReleasedMerge)
    /// The Missions that are not closed. Prowl sends it only with the switch of Missions (docs-ai 103.036).
    case missionsChanged([MissionRow], coordinators: [MissionCoordinator] = [])
    case missionPauseCommandsChanged([MissionPauseCommand])
    /// A pane's `ssh` waits for the user's answer before Prowl connects (docs-ai 082).
    case remoteAgentConsentNeeded(worktreeID: Worktree.ID, surfaceID: UUID, destination: String)
    /// A remote folder's tab did not start, so it closed (docs-ai 084 C3b).
    case remoteTerminalFailed(worktreeID: Worktree.ID, message: String)
    /// A profile launch created its surface. The reducer records the per-repo
    /// launch memory on this event — not at dispatch — so a failed launch
    /// never shifts the Recommended resolution (docs-ai 053/005).
    case agentProfileLaunched(worktreeID: Worktree.ID, profileID: AgentProfile.ID)
    case agentProfileLaunchWarning(worktreeID: Worktree.ID, profileName: String, message: String)
    case agentProfileLaunchFailed(worktreeID: Worktree.ID, profileName: String)
    case runScriptStatusChanged(worktreeID: Worktree.ID, isRunning: Bool)
    case commandPaletteToggleRequested(worktreeID: Worktree.ID)
    case setupScriptConsumed(worktreeID: Worktree.ID)
    case fontSizeChanged(Float32?)
    case layoutRestored(selectedWorktreeID: Worktree.ID?)
    case layoutRestoreFailed(message: String)
  }
}

extension TerminalClient: DependencyKey {
  static let liveValue = TerminalClient(
    send: { _ in fatalError("TerminalClient.send not configured") },
    launchAgentProfile: { _, _ in fatalError("TerminalClient.launchAgentProfile not configured") },
    events: { fatalError("TerminalClient.events not configured") },
    observeAgentState: { _ in fatalError("TerminalClient.observeAgentState not configured") },
    canvasFocusedWorktreeID: { nil },
    selectedSurfaceID: { _ in nil },
    handoffSessionContextForSurface: { _, _ in nil },
    latestUnreadNotification: { nil },
    focusSurface: { _, _ in false },
    markNotificationRead: { _, _ in },
    markNotificationsReadForSurface: { _, _ in }
  )

  static let testValue = TerminalClient(
    send: { _ in },
    launchAgentProfile: { _, _ in .failure(.tabCreationFailed) },
    events: { AsyncStream { $0.finish() } },
    observeAgentState: { _ in AgentObservationStream { $0.finish() } },
    canvasFocusedWorktreeID: { nil },
    selectedSurfaceID: { _ in nil },
    handoffSessionContextForSurface: { _, _ in nil },
    latestUnreadNotification: { nil },
    focusSurface: { _, _ in false },
    markNotificationRead: { _, _ in },
    markNotificationsReadForSurface: { _, _ in }
  )
}

extension TerminalClient {
  /// The pane that needs the person, or the one of the agent when that pane is closed.
  @MainActor func pane(of item: NeedsYouItem) -> AgentPane? {
    item.surfaceID.flatMap(openPane) ?? item.agentID.flatMap(agentPane)
  }
}

extension DependencyValues {
  var terminalClient: TerminalClient {
    get { self[TerminalClient.self] }
    set { self[TerminalClient.self] = newValue }
  }
}
