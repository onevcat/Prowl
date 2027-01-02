import AppKit
import CoreGraphics
import Foundation
import GhosttyKit
import Observation
import ProwlCLIShared
import Sharing

let terminalStateLogger = ProwlLogger("TerminalState")
let activeAgentDetectionInterval: Duration = .milliseconds(300)
let idleAgentDetectionInterval: Duration = .seconds(2)

enum TerminalCloseConfirmationMode {
  case prompt(TerminalCloseConfirmationTarget)
  case skip
}

enum TerminalCloseConfirmationTarget {
  case pane
  case tab
  case tabs(count: Int)

  var messageText: String {
    switch self {
    case .pane:
      return String(localized: "Close Terminal Pane?")
    case .tab:
      return String(localized: "Close Terminal Tab?")
    case .tabs(let count):
      return count == 1 ? String(localized: "Close Terminal Tab?") : String(localized: "Close Terminal Tabs?")
    }
  }

  var confirmButtonTitle: String {
    switch self {
    case .pane:
      return String(localized: "Close Pane")
    case .tab:
      return String(localized: "Close Tab")
    case .tabs(let count):
      return count == 1 ? String(localized: "Close Tab") : String(localized: "Close Tabs")
    }
  }
}

/// Transition metadata only. Never carry rendered screen text in diagnostics.
struct AgentDetectionDiagnostic {
  /// What one poll's process probe saw, before any agent-dependent work.
  struct Probe {
    let tabId: TerminalTabID
    let childPID: pid_t?
    let processGroupID: pid_t?
    let job: ForegroundJob?
    let identified: IdentifiedAgentProcess?
  }

  let tabId: TerminalTabID
  let childPID: pid_t?
  let processGroupID: pid_t?
  let job: ForegroundJob?
  let identified: IdentifiedAgentProcess?
  let retainedAgent: DetectedAgent?
  let raw: AgentRawState?
  let reason: AgentScreenDetectionReason?
  let stabilized: AgentRawState?

  init(
    tabId: TerminalTabID,
    childPID: pid_t?,
    processGroupID: pid_t?,
    job: ForegroundJob?,
    identified: IdentifiedAgentProcess?,
    retainedAgent: DetectedAgent?,
    raw: AgentRawState?,
    reason: AgentScreenDetectionReason?,
    stabilized: AgentRawState?
  ) {
    self.tabId = tabId
    self.childPID = childPID
    self.processGroupID = processGroupID
    self.job = job
    self.identified = identified
    self.retainedAgent = retainedAgent
    self.raw = raw
    self.reason = reason
    self.stabilized = stabilized
  }

  init(
    probe: Probe,
    retainedAgent: DetectedAgent? = nil,
    raw: AgentRawState? = nil,
    reason: AgentScreenDetectionReason? = nil,
    stabilized: AgentRawState? = nil
  ) {
    self.init(
      tabId: probe.tabId, childPID: probe.childPID, processGroupID: probe.processGroupID, job: probe.job,
      identified: probe.identified, retainedAgent: retainedAgent, raw: raw, reason: reason, stabilized: stabilized)
  }

  var summary: String {
    func list(_ processes: [ForegroundProcess]) -> String {
      processes.isEmpty
        ? "none" : processes.map { "\($0.ref):\($0.argv0 ?? $0.name)" }.joined(separator: ",")
    }
    let processSummary = job.map { list($0.processes) } ?? "none"
    // A launcher-hosted agent is identified from outside the job, so without this
    // the identified pid matches nothing in the listing — and this summary is the
    // only record of a pane that lost its agent.
    let hostedSummary = job.map { list($0.hosted) } ?? "none"
    return [
      "tab=\(tabId.rawValue.uuidString.prefix(8))",
      "childPID=\(childPID.map(String.init) ?? "nil")",
      "ptyPGID=\(processGroupID.map(String.init) ?? "nil")",
      "fgPGID=\(job.map { String($0.processGroupID) } ?? "nil")",
      "processes=\(processSummary)",
      "hosted=\(hostedSummary)",
      "identified=\(identified.map { "\($0.agent.rawValue)(\($0.name)):\($0.process.ref)" } ?? "nil")",
      "launch=\(identified.map { String(describing: $0.launchProcess) } ?? "nil")",
      "retained=\(retainedAgent?.rawValue ?? "nil")",
      "raw=\(raw?.rawValue ?? "nil")",
      "reason=\(reason?.identifier ?? "nil")",
      "state=\(stabilized?.rawValue ?? "nil")",
    ].joined(separator: " ")
  }
}

@MainActor
@Observable
final class WorktreeTerminalState {
  struct SurfaceActivity: Equatable {
    let isVisible: Bool
    let isFocused: Bool
  }

  /// One memoized agent-screen scan: the complete detection result produced for
  /// `text` under `agent`. Cached per surface so an unchanged screen is not
  /// re-parsed on the next poll and retains the rule or fallback reason.
  struct AgentScreenScan: Equatable {
    let agent: DetectedAgent
    let text: String
    let detection: AgentScreenDetection
  }

  let tabManager: TerminalTabManager
  let runtime: GhosttyRuntime
  let worktree: Worktree
  private let targetHandleRegistry: TerminalTargetHandleRegistry
  let skipsSurfaceCreationForTesting: Bool
  let failsSurfaceCreationForTesting: Bool
  @ObservationIgnored
  @SharedReader private var repositorySettings: RepositorySettings
  var trees: [TerminalTabID: SplitTree<GhosttySurfaceView>] = [:]
  var surfaces: [UUID: GhosttySurfaceView] = [:]
  /// Agent input Prowl inserted but could not submit, per surface (see `AgentUnsentLine`).
  var unsentAgentLines: [UUID: AgentUnsentLine] = [:]
  var focusedSurfaceIdByTab: [TerminalTabID: UUID] = [:]
  struct SurfaceLaunchProfile: Equatable {
    let profileID: UUID
    /// Display name recorded at launch. Deliberately frozen: later profile
    /// renames or deletions never relabel a live pane.
    let name: String
    /// The runtime this profile launched. The config root only applies to
    /// detections of the same runtime: after the launched agent exits, a
    /// manually started *different* agent in the same pane uses its default
    /// home, and handing it the profile home would break its session
    /// attribution.
    let runtime: AgentProfileRuntime
    /// Relocated runtime home for account-bound profiles; the session
    /// resolver uses it as the config root for this surface. Nil for pure
    /// presets (default home layout).
    let dedicatedHome: URL?
    /// The native session layout may be nested below the provisioned home
    /// (Gemini: `.gemini`, Cline: `data`). Keep provisioning and attribution
    /// roots distinct instead of teaching the resolver launch semantics.
    let sessionConfigRoot: URL?

    init(
      profileID: UUID,
      name: String,
      runtime: AgentProfileRuntime,
      dedicatedHome: URL?,
      sessionConfigRoot: URL? = nil
    ) {
      self.profileID = profileID
      self.name = name
      self.runtime = runtime
      self.dedicatedHome = dedicatedHome
      self.sessionConfigRoot = sessionConfigRoot ?? dedicatedHome
    }

    func configRoot(forDetected agent: DetectedAgent) -> URL? {
      runtime.agent == agent ? sessionConfigRoot : nil
    }
  }

  var surfaceAgentStates: [UUID: PaneAgentState] = [:]
  /// Shows the close confirmation for a caller that suspends on it. Tests replace it.
  @ObservationIgnored var presentSuspendingCloseConfirmation:
    @MainActor (TerminalCloseConfirmationAlert.Content) async -> Bool = {
      await TerminalCloseConfirmationAlert.confirmOutsideMainQueue($0)
    }
  @ObservationIgnored var agentDetectionCoordinators: [UUID: AgentDetectionCoordinator] = [:]
  /// The most recent tab created in the foreground (focused), until Canvas
  /// claims it to focus and reveal the new card. Background creations, layout
  /// restore, and undo never set it.
  @ObservationIgnored var lastForegroundCreatedTabID: TerminalTabID?
  /// Launch identity recorded at surface creation for Prowl-launched agent
  /// profiles (docs-ai 053). Never rewritten: recommendation or designation
  /// edits must not relabel a live pane. Detected-but-not-launched agents
  /// have no entry here.
  var launchProfilesBySurface: [UUID: SurfaceLaunchProfile] = [:]
  /// The managed-hook registration handed to the manager at Profile launch,
  /// kept so an undone close can register the surviving process again.
  @ObservationIgnored var launchHookRegistrationsBySurface: [UUID: AgentHookLaunchRegistration] = [:]
  var agentDetectionSchedules: [UUID: AgentDetectionSchedule] = [:]
  var agentDetectionTasks: [UUID: Task<Void, Never>] = [:]
  var agentDetectionPresenceBySurface: [UUID: AgentDetectionPresence] = [:]
  var lastAgentDetectionDiagnosticsBySurface: [UUID: String] = [:]
  /// OSC 7501 record trees per surface (docs-ai 079). Records belong to the terminal,
  /// not to a process: a store outlives `forgetSurface` while its surface is retained
  /// for undo and is dropped when the surface is freed or closed for good.
  @ObservationIgnored var programStatusStoresBySurface: [UUID: ProgramStatusRecordStore] = [:]
  /// The origin of the last agent identified on each surface and when it began, kept as
  /// long as the surface's record store. A store record that arrived before an origin
  /// change came from the departed origin, so it never counts for the current agent
  /// (docs-ai 082), even after the coordinator is rebuilt.
  @ObservationIgnored var programStatusOriginBySurface: [UUID: ProgramStatusOrigin] = [:]
  /// The sleeping half of each detection loop; `wakeAgentDetection` cancels it so a
  /// report, a key press, or a finished command gets an immediate probe.
  @ObservationIgnored var agentDetectionSleepersBySurface: [UUID: AgentDetectionSleeper] = [:]
  /// The loop that currently owns each surface's schedule and sleeper.
  @ObservationIgnored var agentDetectionLoopTokens: [UUID: UInt64] = [:]
  @ObservationIgnored var agentDetectionLoopCounter: UInt64 = 0
  struct AgentDetectionSleeper {
    let token: UInt64
    let task: Task<Void, any Error>
  }
  /// Wakes that arrived while a loop was mid-tick; the next sleep is skipped.
  @ObservationIgnored var agentDetectionWakeRequests: Set<UUID> = []
  /// Surfaces whose next probe bypasses the process cache (a `COMMAND_FINISHED` arrived).
  @ObservationIgnored var agentDetectionFreshProbeRequests: Set<UUID> = []
  /// Surfaces a key press asked for one full (non-delegated) tick; consumed only by a
  /// tick that actually reads the screen, so a press during a delegated tick's
  /// suspension still gets its full tick next.
  @ObservationIgnored var agentDetectionFullTickRequests: Set<UUID> = []
  /// Until when a wake keeps a surface on the active cadence
  /// (`AgentDetectionSchedule.settleWindow`), so the frame a session switch settles into
  /// is read before the tick delegates again.
  @ObservationIgnored var agentDetectionSettleUntilBySurface: [UUID: Date] = [:]
  /// Bumped by every cleanup of a surface's detection state. A poll re-reads it after
  /// each suspension: a close followed by an undo restores the same surface id, and
  /// the old poll's continuation must not act on the restored pane.
  @ObservationIgnored var agentDetectionLifecycleBySurface: [UUID: UInt64] = [:]
  /// What a `COMMAND_FINISHED` captured, consumed by the fresh probe that follows it.
  @ObservationIgnored var pendingCommandFinishedBySurface: [UUID: PendingCommandFinished] = [:]
  /// Unmapped `app` values already reported once per surface.
  @ObservationIgnored var programStatusUnmappedAppsLoggedBySurface: [UUID: Set<String>] = [:]
  /// One tracker per pane whose foreground is an `ssh` (docs-ai 082, L0).
  @ObservationIgnored var remotePaneTrackers: [UUID: RemotePaneTracker] = [:]
  /// The remote OSC fence per surface and `ssh` generation (a pane can hold several
  /// suspended `ssh` clients), kept as long as the surface's record store so an undone close
  /// restores it with the records it fences.
  @ObservationIgnored var remoteFenceHistoryBySurface: [UUID: [LocalProcessGeneration: RemoteFenceHistory]] = [:]
  @ObservationIgnored var remoteSnapshotSourceForTesting: RemoteSnapshotSource?
  @ObservationIgnored var remoteUptimeForTesting: (() -> TimeInterval)?

  /// Overrides the mode in tests: true is `.enabled`, false `.disabled`.
  @ObservationIgnored var remoteAgentDetectionEnabledForTesting: Bool?
  @ObservationIgnored var remoteDetectionEnvironmentForTesting: [String: String]?
  /// The stored answer about the side channel; the manager pushes it from the settings.
  @ObservationIgnored var remoteAgentDetectionConsent: RemoteAgentDetectionConsent = .undecided
  /// The `ssh` generation each pane asked about, so one `ssh` asks once.
  @ObservationIgnored var remoteConsentAskedSSHBySurface: [UUID: LocalProcessGeneration] = [:]
  /// A pane's `ssh` needs the user's answer before Prowl connects: (surface, destination).
  @ObservationIgnored var onRemoteAgentConsentNeeded: ((UUID, String) -> Void)?
  /// The panes that Prowl opened for a remote folder (docs-ai 084 C3b).
  @ObservationIgnored var remoteLaunchOriginBySurface: [UUID: RemoteLaunchOrigin] = [:]
  /// The staging of each remote pane that waits for its launcher.
  @ObservationIgnored var remoteLaunchTasksBySurface: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored var remoteTerminalStagerForTesting: RemoteTerminalStager?
  /// A remote pane could not start: the message for the user.
  @ObservationIgnored var onRemoteTerminalFailed: ((String) -> Void)?
  /// A remote pane started its `ssh`.
  @ObservationIgnored var onRemoteLaunchStarted: (() -> Void)?
  /// A remote folder's saved layout, restored when its terminals first open (docs-ai 084 C5).
  @ObservationIgnored var pendingLayoutSnapshot: TerminalLayoutSnapshotPayload.SnapshotWorktree?
  @ObservationIgnored var accessibilityPosterForTesting: (@MainActor (Any, NSAccessibility.Notification) -> Void)?
  var remoteAgentDetectionMode: RemoteAgentDetection.Mode {
    remoteAgentDetectionMode(consent: remoteAgentDetectionConsent)
  }
  /// The mode for `consent`; a pane that Prowl opened in a remote folder passes `.enabled`:
  /// no consent to wait for, but the kill switch (docs-ai 084 C3b).
  func remoteAgentDetectionMode(consent: RemoteAgentDetectionConsent) -> RemoteAgentDetection.Mode {
    if let enabled = remoteAgentDetectionEnabledForTesting { return enabled ? .enabled : .disabled }
    return RemoteAgentDetection.mode(
      environment: remoteDetectionEnvironmentForTesting ?? ProcessInfo.processInfo.environment, consent: consent)
  }
  /// Times the grace before a remote first command without a marker completes nothing.
  @ObservationIgnored var remoteLaunchClock: any Clock<Duration> = ContinuousClock()
  /// Whether a local process still runs, for the `ssh` of a remote pane.
  @ObservationIgnored var processIsAliveForTesting: ((LocalProcessGeneration) -> Bool)?
  /// Test seams: the process probe, the OSC support table, and the diagnostics sink.
  @ObservationIgnored var agentProcessProbeForTesting: AgentProcessProbeOverride?
  @ObservationIgnored var programStatusSupportForTesting: ((DetectedAgent) -> ProgramStatusSupport)?
  @ObservationIgnored var programStatusLogForTesting: ((String) -> Void)?
  typealias AgentProcessProbeOverride =
    @MainActor (_ processGroupID: pid_t?, _ childPID: pid_t?, _ fresh: Bool) async -> ForegroundJob?
  struct AgentExitHandoff {
    /// The latest command title's icon, applied only when the probe finds no agent.
    var commandIcon: TabIconSource?
  }
  struct PendingCommandFinished: Equatable {
    /// The store revision when the 133 D arrived; the cleanup is scoped to it.
    let storeRevision: UInt64
  }
  /// Memoizes the last agent-screen scan per surface so `detectAgentState` can
  /// reuse it while the terminal text and detected agent are unchanged. A
  /// live-but-idle agent is polled every 300 ms; without this each poll re-ran
  /// `DetectedAgent.detectState` — line splitting, lowercasing, and heuristic
  /// scans over identical text. Observation-ignored: a pure cache that never
  /// drives the UI.
  @ObservationIgnored
  var lastAgentScreenScanBySurface: [UUID: AgentScreenScan] = [:]
  /// The local screen of a pane inside a remote tmux, as a hash: a change asks for a fresh
  /// capture (docs-ai 082, S5).
  @ObservationIgnored var tmuxLocalScreenHashBySurface: [UUID: Int] = [:]
  /// Last `ActiveAgentEntry` emitted per surface. `detectAgentState` re-emits
  /// whenever any `PaneAgentState` field changes, including internal
  /// bookkeeping (raw-state oscillation, session miss streaks, presence
  /// holds); comparing against the consumer-visible entry here keeps that
  /// churn out of the terminal event stream and the TCA action log.
  var lastEmittedAgentEntriesBySurface: [UUID: ActiveAgentEntry] = [:]
  /// When each surface last emitted, used to space out title-only emissions.
  /// Pure bookkeeping for `emitAgentEntry`; no view reads it.
  @ObservationIgnored var lastAgentEntryEmitAtBySurface: [UUID: Date] = [:]
  /// The most recent title-only entry held back by coalescing. A spinner that
  /// stops animating produces no further title change, so without a trailing
  /// flush the last frame would stay on screen until some unrelated state
  /// change happened to carry the current title along.
  @ObservationIgnored var pendingAgentEntryBySurface: [UUID: ActiveAgentEntry] = [:]
  var tabIsRunningById: [TerminalTabID: Bool] = [:]
  /// Per-tab aggregate of agent busy-state: `true` when at least one surface in
  /// the tab has a detected agent whose stabilized `displayState` is `.working`
  /// or `.blocked`. OR-ed into `taskStatus` alongside `tabIsRunningById` so the
  /// sidebar spinner and `prowl list` reflect agent activity, not just OSC 9;4
  /// command progress (which Claude Code does not emit while it works).
  var tabAgentBusyById: [TerminalTabID: Bool] = [:]
  /// Per-tab aggregate of the `.blocked` slice of `tabAgentBusyById`: `true`
  /// when a surface in the tab holds an agent awaiting an answer (permission
  /// prompt, AskUserQuestion). Kept separate rather than folded into
  /// `taskStatus` because the two states call for opposite affordances — a
  /// spinner tells you to wait, a blocked agent is waiting on you — and
  /// `WorktreeTaskStatus` has no case to carry the difference.
  var tabAgentBlockedById: [TerminalTabID: Bool] = [:]
  var boundDirectoryTabIDs: [String: TerminalTabID] = [:]
  var surfaceRunningStartedAtById: [UUID: Date] = [:]
  var lastDefocusedAt: Date?
  var runScriptTabId: TerminalTabID?
  var pendingSetupScript: Bool
  var defaultFontSize: Float32?
  var isEnsuringInitialTab = false
  var lastReportedTaskStatus: WorktreeTaskStatus?
  var lastEmittedFocusSurfaceId: UUID?
  var lastWindowIsKey: Bool?
  var lastWindowIsVisible: Bool?
  /// When `true`, Canvas owns occlusion management for this state's surfaces.
  /// `syncFocusIfNeeded` skips `applySurfaceActivity` to avoid overriding
  /// Canvas-set occlusion with stale normal-mode window activity values.
  var isCanvasManaged = false
  /// Tab whose icon picker should be presented. `nil` hides the picker.
  var iconPickerTabId: TerminalTabID?
  var notifications: [WorktreeTerminalNotification] = []
  var notificationsEnabled = true
  var commandFinishedNotificationEnabled = true
  var commandFinishedNotificationThreshold = 10
  var lastKeyInputTimeBySurface: [UUID: ContinuousClock.Instant] = [:]
  /// Who gave each pane its present work (docs-ai 103.039).
  var turnAuthors: [UUID: PaneTurnAuthor] = [:]
  var missionPrompts: [UUID: MissionPromptReminder] = [:]
  var askingTurns: [UUID: MissionAskingTurn] = [:]
  var onPersonInput: ((UUID) -> Void)?
  /// Nil for a pane that has no part in an open Mission.
  var missionPaneRole: (UUID) -> MissionPaneRole? = { _ in nil }
  var coordinatorQuestions: (UUID) -> CoordinatorQuestions? = { _ in nil }
  var commandFinishedWaiters: [UUID: AsyncStream<(exitCode: Int?, durationMs: Int)>.Continuation] = [:]
  /// Surfaces that should auto-close on the next `command_finished` event with exit code 0.
  /// Populated by `markSurfaceForAutoClose` and consumed (one-shot) in `handleCommandFinished`.
  var autoCloseSurfaceIds: Set<UUID> = []
  /// Surfaces running a tracked Custom Command. The stored name is surfaced as a success
  /// toast when the command exits with code 0. One-shot: removed on the first finish event.
  var pendingCustomCommands: [UUID: String] = [:]
  /// Ghostty's `undo-timeout`. While positive, closed panes and tabs are
  /// detached and handed to `onCloseRecorded` instead of freed; zero keeps the
  /// historical free-on-close behavior (docs-ai 069).
  var undoCloseTimeout: Duration = .zero
  /// Collects the tab records of one batch close (Close Other Tabs, ...) so
  /// they reach `onCloseRecorded` as a single undoable entry.
  @ObservationIgnored var pendingCloseGroup: [TerminalClosedTabRecord]?
  /// Surfaces whose `forgetSurface` is running for a retained (undoable) close.
  @ObservationIgnored var retainedForUndoSurfaceIDs: Set<UUID> = []
  /// Per-surface set of titles known to be the shell's idle prompt
  /// (the title `precmd` restores between commands). Populated by
  /// observing the first title that arrives after each
  /// `command_finished` — reliably the precmd-set prompt. Subsequent
  /// occurrences are skipped so they can't clobber the icon set by a
  /// real command.
  var learnedIdleTitlesBySurface: [UUID: Set<String>] = [:]
  /// Surfaces whose next title-change should be added to
  /// `learnedIdleTitlesBySurface`. Armed by `command_finished`,
  /// consumed by the next title arrival.
  var awaitingIdleTitleLearningBySurface: Set<UUID> = []
  /// Surfaces with a detected agent whose `command_finished` waits for the fresh
  /// probe's verdict. The agent may have exited, so the shell can already be running
  /// the user's next command.
  @ObservationIgnored var agentExitHandoffBySurface: [UUID: AgentExitHandoff] = [:]
  var hasUnseenNotification: Bool {
    notifications.contains { !$0.isRead }
  }

  var unreadNotificationIDs: [WorktreeTerminalNotification.ID] {
    notifications.filter { !$0.isRead }.map(\.id)
  }

  func hasUnseenNotification(forSurfaceID surfaceID: UUID) -> Bool {
    notifications.contains { !$0.isRead && $0.surfaceId == surfaceID }
  }

  func hasUnseenNotification(for tabId: TerminalTabID) -> Bool {
    let surfaceIds = trees[tabId]?.leaves().map(\.id) ?? []
    return notifications.contains { !$0.isRead && surfaceIds.contains($0.surfaceId) }
  }

  func unreadNotifications() -> [WorktreeTerminalNotification] {
    notifications.filter { !$0.isRead }.sorted { left, right in
      if left.createdAt != right.createdAt {
        return left.createdAt > right.createdAt
      }
      return left.id.uuidString > right.id.uuidString
    }
  }

  var canCloseFocusedTab: Bool {
    tabManager.selectedTabId != nil
  }

  var canCloseFocusedSurface: Bool {
    guard let tabId = tabManager.selectedTabId,
      let focusedId = focusedSurfaceIdByTab[tabId]
    else {
      return false
    }
    return surfaces[focusedId] != nil
  }

  var isSelected: () -> Bool = { false }
  /// `isViewed` is true when the notification's surface is the one the user is
  /// actively looking at (selected worktree, focused pane, key + visible window),
  /// so the reducer can suppress a redundant banner/sound for it.
  var onNotificationReceived: ((_ surfaceId: UUID, _ title: String, _ body: String, _ isViewed: Bool) -> Void)?
  var onNotificationIndicatorChanged: (() -> Void)?
  var onTabCreated: (() -> Void)?
  var onTabClosed: (() -> Void)?
  var onFocusChanged: ((UUID) -> Void)?
  var onTaskStatusChanged: ((WorktreeTaskStatus) -> Void)?
  var onAgentEntryChanged: ((ActiveAgentEntry) -> Void)?
  var onAgentEntryRemoved: ((ActiveAgentEntry.ID) -> Void)?
  /// The agent of a Profile launch ended and its pane stays: the launch identity is retired.
  var onLaunchedAgentEnded: ((UUID) -> Void)?
  /// Emitted exactly once after agent cleanup for each torn-down surface.
  var onSurfaceClosed: ((UUID) -> Void)?
  /// A close kept its surfaces alive; the receiver owns them until it restores
  /// them through `restore(tab:)` / `restore(pane:)` or frees them.
  var onCloseRecorded: ((TerminalCloseRecord) -> Void)?
  /// A retained surface's process exited during the grace window.
  var onRetainedSurfaceExited: ((UUID) -> Void)?
  /// An undo put a Profile-launched surface back; its process still signals
  /// under this registration, so the receiver registers it again.
  var onManagedHookReadopted: ((UUID, AgentHookLaunchRegistration) -> Void)?
  /// Every surface of this worktree is being torn down outside the undoable
  /// close paths (layout restore, prune); retained closes are void.
  var onSurfacesReset: (() -> Void)?
  /// Ghostty `undo` / `redo` from a surface in this worktree. Return `true`
  /// when something was restored or re-closed.
  var onUndoRequested: (() -> Bool)?
  var onRedoRequested: (() -> Bool)?
  /// The exact surface is installed but its Profile command has not been sent.
  /// Returning false rolls the surface back before agent input can execute.
  var onAgentProfileSurfacePrepared: ((UUID, AgentProfileLaunchPlan) -> Bool)?
  var onRunScriptStatusChanged: ((Bool) -> Void)?
  var onCommandPaletteToggle: (() -> Void)?
  var onSetupScriptConsumed: (() -> Void)?
  var onFontSizeAdjusted: (() -> Void)?
  /// Emitted when a tracked Custom Command finishes with exit code 0.
  /// Payload carries the user-facing command name and run duration in milliseconds.
  var onCustomCommandSucceeded: ((String, Int) -> Void)?

  init(
    runtime: GhosttyRuntime,
    worktree: Worktree,
    runSetupScript: Bool = false,
    defaultFontSize: Float32? = nil,
    targetHandleRegistry: TerminalTargetHandleRegistry? = nil,
    titleFlushClock: any Clock<Duration> = ContinuousClock(),
    skipsSurfaceCreationForTesting: Bool = false,
    failsSurfaceCreationForTesting: Bool = false
  ) {
    self.runtime = runtime
    self.worktree = worktree
    self.targetHandleRegistry = targetHandleRegistry ?? TerminalTargetHandleRegistry()
    self.skipsSurfaceCreationForTesting = skipsSurfaceCreationForTesting
    self.failsSurfaceCreationForTesting = failsSurfaceCreationForTesting
    self.pendingSetupScript = runSetupScript
    self.defaultFontSize = defaultFontSize
    self.tabManager = TerminalTabManager(titleFlushClock: titleFlushClock)
    _repositorySettings = SharedReader(
      wrappedValue: RepositorySettings.default,
      .repositorySettings(worktree.repositoryLocation)
    )
    self.tabManager.onCoalescedTitlesFlushed = { [weak self] tabIDs in
      for tabID in tabIDs {
        self?.refreshAgentEntriesForTitleChange(in: tabID)
      }
    }
  }

  var worktreeID: Worktree.ID { worktree.id }
  var worktreeName: String { worktree.name }
  /// The repository root on this Mac. Nil for a remote worktree.
  var repositoryLocalURL: URL? { worktree.repositoryLocalURL }
  /// The `Repository.ID` of the worktree's repository.
  var repositoryID: Repository.ID { worktree.repositoryLocation.id }

  func registerTargetHandle(for tabID: TerminalTabID) -> Int {
    targetHandleRegistry.register(tabID: tabID)
  }

  func registerTargetHandle(for paneID: UUID) -> Int {
    targetHandleRegistry.register(paneID: paneID)
  }

  func tabHandle(for tabID: TerminalTabID) -> Int? {
    targetHandleRegistry.handle(for: tabID)
  }

  func paneHandle(for paneID: UUID) -> Int? {
    targetHandleRegistry.handle(for: paneID)
  }

  func unregisterTargetHandle(for tabID: TerminalTabID) {
    targetHandleRegistry.unregister(tabID: tabID)
  }

  func unregisterTargetHandle(for paneID: UUID) {
    targetHandleRegistry.unregister(paneID: paneID)
  }

  var activeSurfaceView: GhosttySurfaceView? {
    guard let selectedTabId = tabManager.selectedTabId,
      let surfaceId = focusedSurfaceIdByTab[selectedTabId]
    else {
      return nil
    }
    return surfaces[surfaceId]
  }

  var activeSurfaceID: UUID? {
    currentFocusedSurfaceId()
  }

  func surfaceView(for tabId: TerminalTabID) -> GhosttySurfaceView? {
    guard let surfaceId = focusedSurfaceIdByTab[tabId] else { return nil }
    return surfaces[surfaceId]
  }

  func surfaceView(for surfaceID: UUID) -> GhosttySurfaceView? {
    surfaces[surfaceID]
  }

  @discardableResult
  func insertCommittedText(_ text: String, in tabId: TerminalTabID) -> Bool {
    guard let surface = surfaceView(for: tabId) else { return false }
    surface.insertCommittedTextForBroadcast(text)
    wakeAgentDetection(forSurfaceID: surface.id)
    return true
  }

  @discardableResult
  func insertCommittedText(
    _ text: String, in surfaceID: UUID, origin: TerminalInputOrigin = .interactive
  ) -> Bool {
    guard let surface = surfaceView(for: surfaceID) else { return false }
    surface.insertCommittedTextForBroadcast(text, origin: origin)
    wakeAgentDetection(forSurfaceID: surface.id)
    return true
  }

  @discardableResult
  func applyMirroredKey(_ key: MirroredTerminalKey, in tabId: TerminalTabID) -> Bool {
    guard let surface = surfaceView(for: tabId) else { return false }
    return surface.applyMirroredKeyForBroadcast(key)
  }

  @discardableResult
  func submitLine(in surfaceID: UUID, origin: TerminalInputOrigin = .interactive) -> Bool {
    guard let surface = surfaceView(for: surfaceID) else { return false }
    let submitted = surface.submitLine(origin: origin)
    if submitted {
      if origin == .automated { noteDelivery(surfaceID: surfaceID) }
      wakeAgentDetection(forSurfaceID: surface.id)
    }
    return submitted
  }

  @discardableResult
  func sendKeyToken(_ token: String, in surfaceID: UUID, origin: TerminalInputOrigin = .interactive) -> Bool {
    guard let surface = surfaceView(for: surfaceID) else { return false }
    let sent = surface.withInputOrigin(origin) { surface.sendCLIKeyToken(token) }
    if sent {
      wakeAgentDetection(forSurfaceID: surface.id)
    }
    return sent
  }

  var taskStatus: WorktreeTaskStatus {
    let hasRunningCommand = tabIsRunningById.values.contains(true)
    let hasBusyAgent = tabAgentBusyById.values.contains(true)
    return (hasRunningCommand || hasBusyAgent) ? .running : .idle
  }

  /// Whether any tab holds an agent awaiting an answer. Read alongside
  /// `taskStatus` by the sidebar so a blocked worktree shows an attention
  /// affordance instead of the running spinner. `taskStatus` itself is
  /// unchanged, so `prowl list` keeps reporting `running` for these.
  var hasBlockedAgent: Bool {
    tabAgentBlockedById.values.contains(true)
  }

  /// Whether any tab holds a working or blocked agent, as opposed to a command
  /// that only reports progress through `tabIsRunningById`.
  var hasBusyAgent: Bool {
    tabAgentBusyById.values.contains(true)
  }

  var isRunScriptRunning: Bool {
    runScriptTabId != nil
  }

  func setDefaultFontSize(_ fontSize: Float32?) {
    defaultFontSize = fontSize
  }

  func focusedFontSize() -> Float32? {
    guard let surfaceId = currentFocusedSurfaceId() else { return nil }
    return inheritedSurfaceConfig(fromSurfaceId: surfaceId, context: GHOSTTY_SURFACE_CONTEXT_TAB).fontSize
  }

  func ensureInitialTab(focusing: Bool) {
    guard worktree.location.availability(of: .terminalTab).isAvailable else { return }
    guard tabManager.tabs.isEmpty else { return }
    // A remote folder's saved layout, once: a failed restore opens a plain first tab.
    if let snapshot = pendingLayoutSnapshot {
      pendingLayoutSnapshot = nil
      if applyLayoutSnapshot(snapshot) { return }
    }
    guard !isEnsuringInitialTab else { return }
    isEnsuringInitialTab = true
    Task {
      let setupScript: String?
      if pendingSetupScript {
        setupScript = repositorySettings.setupScript
      } else {
        setupScript = nil
      }
      await MainActor.run {
        if tabManager.tabs.isEmpty {
          _ = createTab(focusing: focusing, setupScript: setupScript)
        }
        isEnsuringInitialTab = false
      }
    }
  }

  @discardableResult
  func createTab(
    focusing: Bool = true,
    selecting: Bool = true,
    title: String? = nil,
    setupScript: String? = nil,
    initialInput: String? = nil,
    inheritingFromSurfaceId: UUID? = nil,
    workingDirectoryOverride: URL? = nil
  ) -> TerminalTabID? {
    let context = GHOSTTY_SURFACE_CONTEXT_TAB
    let resolvedInheritanceSurfaceId = inheritingFromSurfaceId ?? currentFocusedSurfaceId()
    let title = title ?? "\(worktree.name) \(nextTabIndex())"
    let setupInput = setupScriptInput(setupScript: setupScript)
    let commandInput = initialInput.flatMap { runScriptInput($0) }
    let resolvedInput: String?
    switch (setupInput, commandInput) {
    case (nil, nil):
      resolvedInput = nil
    case (let setupInput?, nil):
      resolvedInput = setupInput
    case (nil, let commandInput?):
      resolvedInput = commandInput
    case (let setupInput?, let commandInput?):
      resolvedInput = setupInput + commandInput
    }
    let shouldConsumeSetupScript = pendingSetupScript && setupScript != nil
    if shouldConsumeSetupScript {
      pendingSetupScript = false
    }
    let tabId = createTab(
      TabCreation(
        title: title,
        icon: "terminal",
        isTitleLocked: false,
        initialInput: resolvedInput,
        focusing: focusing,
        selecting: selecting,
        inheritingFromSurfaceId: resolvedInheritanceSurfaceId,
        context: context,
        workingDirectoryOverride: workingDirectoryOverride,
        consumesSetupScript: shouldConsumeSetupScript
      )
    )
    // A remote tab consumes it once its launcher is staged (`finishRemoteLaunch`).
    if shouldConsumeSetupScript, tabId != nil, worktree.location.localURL != nil {
      onSetupScriptConsumed?()
    }
    return tabId
  }

  /// `targetIsGitCheckout` comes from the launch target, not from `worktree`: a cached terminal
  /// state keeps the `Worktree` it was made with, and a refresh can change the project kind of
  /// the same path (docs-ai 103/007).
  func freezeAgentProfileLaunchContext(
    _ request: AgentProfileLaunchRequest,
    targetIsGitCheckout: Bool
  ) -> Result<FrozenAgentProfileLaunchContext, AgentProfileLaunchError> {
    // Profiles launch in local worktrees only (docs-ai 084 A4a; remote launches come with 082 L1f).
    guard let worktreeDirectory = worktree.localURL else {
      return .failure(.unavailable(.remoteFolder(.profileLaunch)))
    }
    let anchor: UUID?
    let context: ghostty_surface_context_e
    let tracksFocusedAnchor: Bool
    switch request.placement {
    case .tab:
      anchor = request.inheritanceAnchor ?? currentFocusedSurfaceId()
      context = GHOSTTY_SURFACE_CONTEXT_TAB
      tracksFocusedAnchor = request.inheritanceAnchor == nil
    case .split(let requestedAnchor, _, _):
      guard let resolved = requestedAnchor ?? currentFocusedSurfaceId(), surfaces[resolved] != nil else {
        return .failure(.splitAnchorUnavailable)
      }
      anchor = resolved
      context = GHOSTTY_SURFACE_CONTEXT_SPLIT
      tracksFocusedAnchor = requestedAnchor == nil
    }
    let inheritedCWD =
      request.workingDirectoryOverride
      ?? inheritedSurfaceConfig(fromSurfaceId: anchor, context: context).workingDirectory
      ?? worktreeDirectory
    let frozenPlacement: AgentProfileLaunchRequest.Placement =
      switch request.placement {
      case .tab(let background): .tab(background: background)
      case .split(_, let direction, let background):
        .split(anchor: anchor, direction: direction, background: background)
      }
    // The trust arguments wait for the launch folder (docs-ai 103/007). Only a Git checkout
    // counts: a plain folder or a workspace is not trusted, also when it has a `.git` entry.
    let plan =
      request.plan.pendingProjectTrustArguments.isEmpty
      ? request.plan
      : request.plan.resolvingProjectTrust(
        trustedFolder: targetIsGitCheckout
          ? AgentProfileLaunchPlanner.trustedProjectFolder(inheritedCWD, within: worktreeDirectory) : nil
      )
    return .success(
      FrozenAgentProfileLaunchContext(
        request: AgentProfileLaunchRequest(
          plan: plan,
          placement: frozenPlacement,
          workingDirectoryOverride: inheritedCWD,
          inheritanceAnchor: anchor,
          title: request.title
        ),
        inheritedCWD: inheritedCWD.standardizedFileURL,
        anchorSurfaceID: anchor,
        tracksFocusedAnchor: tracksFocusedAnchor,
        tracksInheritedCWD: request.workingDirectoryOverride == nil
      )
    )
  }

  func isAgentProfileLaunchContextValid(
    _ context: FrozenAgentProfileLaunchContext,
    inheritedCWDOverride: URL? = nil
  ) -> Bool {
    guard let worktreeDirectory = worktree.localURL else { return false }
    if let anchor = context.anchorSurfaceID, surfaces[anchor] == nil { return false }
    if context.tracksFocusedAnchor, currentFocusedSurfaceId() != context.anchorSurfaceID { return false }
    guard context.tracksInheritedCWD else { return true }
    let surfaceContext: ghostty_surface_context_e =
      switch context.request.placement {
      case .tab: GHOSTTY_SURFACE_CONTEXT_TAB
      case .split: GHOSTTY_SURFACE_CONTEXT_SPLIT
      }
    let currentCWD =
      inheritedCWDOverride
      ?? inheritedSurfaceConfig(
        fromSurfaceId: context.anchorSurfaceID,
        context: surfaceContext
      ).workingDirectory
      ?? worktreeDirectory
    return AgentProfileLaunchPlanner.pathString(currentCWD)
      == AgentProfileLaunchPlanner.pathString(context.inheritedCWD)
  }

  /// Launches an agent profile through the deterministic A2 boundary. Explicit
  /// split placement never falls back to a tab; callers receive both identities
  /// synchronously and can resolve the exact created target without using focus.
  @discardableResult
  func launchAgentProfile(
    _ request: AgentProfileLaunchRequest
  ) -> Result<LaunchedSurface, AgentProfileLaunchError> {
    guard provisionAgentProfileHome(for: request.plan) else {
      return .failure(.homeProvisioningFailed)
    }
    return launchProvisionedAgentProfile(request)
  }

  /// Compatibility wrapper for the shipped menu/palette path. It preserves the
  /// original split-to-tab fallback and UUID-only result while the CLI/runner use
  /// the typed request boundary above.
  @discardableResult
  func launchAgentProfile(_ plan: AgentProfileLaunchPlan) -> UUID? {
    guard provisionAgentProfileHome(for: plan) else { return nil }
    if plan.placement == .split {
      let splitRequest = AgentProfileLaunchRequest(
        plan: plan,
        placement: .split(
          anchor: nil,
          direction: plan.splitDirection,
          background: false
        )
      )
      if case .success(let launched) = launchProvisionedAgentProfile(splitRequest) {
        return launched.surfaceID
      }
    }
    return try? launchProvisionedAgentProfile(
      AgentProfileLaunchRequest(
        plan: plan,
        placement: .tab(background: false)
      )
    ).get().surfaceID
  }

  func provisionAgentProfileHome(for plan: AgentProfileLaunchPlan) -> Bool {
    guard let home = plan.dedicatedHome else { return true }
    do {
      try AgentProfileHomeProvisioner.provision(
        home: home,
        base: ProwlPaths.agentProfileHomesDirectory
      )
      return true
    } catch {
      terminalStateLogger.warning("Agent profile home provisioning failed", error: error)
      return false
    }
  }

  private func launchProvisionedAgentProfile(
    _ request: AgentProfileLaunchRequest
  ) -> Result<LaunchedSurface, AgentProfileLaunchError> {
    let plan = request.plan
    let launched: Result<LaunchedSurface, AgentProfileLaunchError>
    switch request.placement {
    case .tab(let background):
      launched = createAgentProfileTab(request, background: background)
    case .split(let requestedAnchor, let direction, let background):
      guard let anchor = requestedAnchor ?? currentFocusedSurfaceId() else {
        return .failure(.splitAnchorUnavailable)
      }
      switch createSplit(
        of: anchor,
        direction: direction,
        initialInput: plan.terminalInput,
        workingDirectoryOverride: request.workingDirectoryOverride,
        additionalEnvironment: plan.surfaceEnvironment,
        focusing: !background,
        defersSurfaceCreation: true
      ) {
      case .success(let surfaceID):
        guard let tabID = tabID(containing: surfaceID) else {
          return .failure(.splitCreationFailed(.insertionFailed))
        }
        launched = .success(LaunchedSurface(tabID: tabID, surfaceID: surfaceID))
      case .failure(let error):
        launched = .failure(.splitCreationFailed(error))
      }
    }

    guard case .success(let surface) = launched else { return launched }
    launchProfilesBySurface[surface.surfaceID] = SurfaceLaunchProfile(
      profileID: plan.profileID,
      name: plan.profileName,
      runtime: plan.runtime,
      dedicatedHome: plan.dedicatedHome,
      sessionConfigRoot: plan.sessionConfigRoot
    )
    launchHookRegistrationsBySurface[surface.surfaceID] = plan.hookRegistration
    if case .split = request.placement,
      let icon = Self.launchTabIcon(for: plan.runtime)
    {
      applyResolvedIcon(icon, surfaceId: surface.surfaceID, tabId: surface.tabID)
    }
    guard onAgentProfileSurfacePrepared?(surface.surfaceID, plan) != false else {
      rollbackAgentProfileSurface(surface, placement: request.placement)
      return .failure(.hookRegistrationFailed)
    }
    guard let view = surfaces[surface.surfaceID], view.armSurfaceCreation() else {
      rollbackAgentProfileSurface(surface, placement: request.placement)
      return .failure(.surfaceCreationFailed)
    }
    wakeAgentDetection(for: view, tabId: surface.tabID)
    return launched
  }

  private func createAgentProfileTab(
    _ request: AgentProfileLaunchRequest,
    background: Bool
  ) -> Result<LaunchedSurface, AgentProfileLaunchError> {
    let plan = request.plan
    guard
      let tabID = createTab(
        TabCreation(
          title: request.title ?? plan.profileName,
          icon: Self.launchTabIcon(for: plan.runtime)?.storageString ?? "terminal",
          isTitleLocked: false,
          initialInput: runScriptInput(plan.terminalInput),
          focusing: !background,
          selecting: !background,
          inheritingFromSurfaceId: request.inheritanceAnchor ?? currentFocusedSurfaceId(),
          context: GHOSTTY_SURFACE_CONTEXT_TAB,
          workingDirectoryOverride: request.workingDirectoryOverride,
          additionalEnvironment: plan.surfaceEnvironment,
          defersSurfaceCreation: true
        )
      )
    else {
      return .failure(.tabCreationFailed)
    }
    guard let surfaceID = trees[tabID]?.root?.leftmostLeaf().id else {
      return .failure(.launchedSurfaceMissing(tabID))
    }
    return .success(LaunchedSurface(tabID: tabID, surfaceID: surfaceID))
  }

  /// Binding failed after launch. Never keep a running duplicate in the undo stack.
  func rollbackProfileLaunch(_ resource: LifecycleResource, tabID: String, paneID: String) {
    switch resource {
    case .tab:
      guard let tabUUID = UUID(uuidString: tabID) else { return }
      _ = closeTab(TerminalTabID(rawValue: tabUUID), confirmation: .skip, retainForUndo: false)
    case .pane:
      guard let paneID = UUID(uuidString: paneID) else { return }
      _ = closeSurface(id: paneID, confirmation: .skip, retainForUndo: false)
    }
  }

  private func rollbackAgentProfileSurface(
    _ surface: LaunchedSurface,
    placement: AgentProfileLaunchRequest.Placement
  ) {
    // The surface never ran its Profile command: nothing worth restoring.
    switch placement {
    case .tab:
      _ = closeTab(surface.tabID, confirmation: .skip, retainForUndo: false)
    case .split:
      _ = closeSurface(id: surface.surfaceID, confirmation: .skip, retainForUndo: false)
    }
  }

  /// Icon for a profile launch. The launch path knows its runtime, so it
  /// resolves the brand icon directly instead of waiting for `CommandIconMap`
  /// to recognise the shell title: a profile that sets launch-scoped
  /// environment variables runs as `env VAR=… claude`, whose first token is
  /// `env`, and an unmatched token leaves the icon untouched. The lock stays
  /// `.auto`, so a later recognised command in the same tab can still take the
  /// slot, exactly as it does for a hand-typed agent. `nil` means the runtime
  /// has no mapping, in which case the tab keeps whatever icon it has.
  static func launchTabIcon(for runtime: AgentProfileRuntime) -> TabIconSource? {
    CommandIconMap.iconForFirstToken(runtime.agent.iconLookupToken)
  }

  @discardableResult
  func focusOrCreateTab(
    boundToDirectory directory: URL,
    title: String?
  ) -> TerminalTabID? {
    let directoryKey = boundDirectoryKey(for: directory)
    if let tabId = boundDirectoryTabIDs[directoryKey],
      tabManager.tabs.contains(where: { $0.id == tabId })
    {
      selectTab(tabId)
      return tabId
    }
    boundDirectoryTabIDs.removeValue(forKey: directoryKey)

    if let tabId = tabID(withWorkingDirectoryKey: directoryKey) {
      boundDirectoryTabIDs[directoryKey] = tabId
      selectTab(tabId)
      return tabId
    }

    let tabId = createTab(
      title: title,
      workingDirectoryOverride: directory
    )
    if let tabId {
      boundDirectoryTabIDs[directoryKey] = tabId
    }
    return tabId
  }

  @discardableResult
  func runScript(_ script: String) -> TerminalTabID? {
    guard let input = runScriptInput(script) else { return nil }
    if let existing = runScriptTabId {
      closeTab(existing, confirmation: .skip, retainForUndo: false)
    }
    let tabId = createTab(
      TabCreation(
        title: String(localized: "RUN SCRIPT"),
        icon: "play.fill",
        isTitleLocked: true,
        initialInput: input,
        focusing: true,
        inheritingFromSurfaceId: currentFocusedSurfaceId(),
        context: GHOSTTY_SURFACE_CONTEXT_TAB,
        workingDirectoryOverride: nil
      )
    )
    if let tabId {
      // Lock in the play glyph as a script-level override so OSC-2
      // titles emitted by the script (e.g. `npm run dev`) can't swap
      // the icon out from under it.
      tabManager.setScriptIcon(tabId, icon: "play.fill")
    }
    setRunScriptTabId(tabId)
    return tabId
  }

  @discardableResult
  func stopRunScript() -> Bool {
    guard let runScriptTabId else { return false }
    return closeTab(runScriptTabId, confirmation: .skip, retainForUndo: false)
  }

  private struct TabCreation: Equatable {
    let title: String
    let icon: String?
    let isTitleLocked: Bool
    var initialInput: String?
    let focusing: Bool
    var selecting: Bool = true
    let inheritingFromSurfaceId: UUID?
    let context: ghostty_surface_context_e
    var workingDirectoryOverride: URL?
    var additionalEnvironment: [String: String] = [:]
    var defersSurfaceCreation = false
    /// The input carries the pending setup script.
    var consumesSetupScript = false
  }

  private func createTab(_ creation: TabCreation) -> TerminalTabID? {
    // Every tab passes here: in a remote folder, from any entry point, a tab is a local
    // pane that runs the remote launcher (docs-ai 084 C3b), never a plain local shell.
    if case .remote(let hostProfileID, let path) = worktree.location {
      return createRemoteTab(creation, hostProfileID: hostProfileID, path: path)
    }
    return insertTab(creation).tabID
  }

  /// A remote folder's tab: a deferred local pane, which types
  /// `ssh -t <recipe> -- exec sh <launcher>` once the launcher is staged on the host.
  /// Its local working directory is the recipe's, so relative `-F` and `-i` options resolve
  /// as when the host was added. The tab's input (a setup, run or custom script) is the
  /// launch's first command on the host, never typed into the local shell (C3c); a working
  /// directory override (CLI `create tab --path`) is a host path inside the folder.
  private func createRemoteTab(_ creation: TabCreation, hostProfileID: UUID, path: String) -> TerminalTabID? {
    let stager = remoteTerminalStager
    guard let profile = stager.profile(hostProfileID) else {
      onRemoteTerminalFailed?(RepositoryHostError.hostProfileMissing(hostProfileID).localizedDescription)
      return nil
    }
    let remoteDirectory =
      creation.workingDirectoryOverride.map { Self.hostPath($0.path(percentEncoded: false)) } ?? path
    var remote = creation
    remote.initialInput = nil
    remote.defersSurfaceCreation = true
    remote.workingDirectoryOverride = Self.localDirectory(for: profile)
    let inserted = insertTab(remote)
    guard let surfaceID = inserted.surfaceID else { return inserted.tabID }
    startRemoteLaunch(
      remoteLaunch(surfaceID: surfaceID, workingDirectory: remoteDirectory, firstCommand: creation.initialInput),
      profile: profile, surfaceID: surfaceID, tabID: inserted.tabID,
      consumesSetupScript: creation.consumesSetupScript)
    return inserted.tabID
  }

  /// A host path from a `URL`, without the trailing slash of a directory URL.
  static func hostPath(_ path: String) -> String {
    path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
  }

  private func insertTab(_ creation: TabCreation) -> (tabID: TerminalTabID, surfaceID: UUID?) {
    let tabId = tabManager.createTab(
      title: creation.title,
      icon: creation.icon,
      isTitleLocked: creation.isTitleLocked,
      select: creation.selecting
    )
    let tree = splitTree(
      for: tabId,
      inheritingFromSurfaceId: creation.inheritingFromSurfaceId,
      initialInput: creation.initialInput,
      workingDirectoryOverride: creation.workingDirectoryOverride,
      context: creation.context,
      additionalEnvironment: creation.additionalEnvironment,
      defersSurfaceCreation: creation.defersSurfaceCreation
    )
    _ = registerTargetHandle(for: tabId)
    for surface in tree.leaves() {
      _ = registerTargetHandle(for: surface.id)
    }
    tabIsRunningById[tabId] = false
    if creation.focusing, let surface = tree.root?.leftmostLeaf() {
      focusSurface(surface, in: tabId)
    }
    if creation.focusing {
      lastForegroundCreatedTabID = tabId
    }
    onTabCreated?()
    return (tabId, tree.root?.leftmostLeaf().id)
  }

  func selectTab(_ tabId: TerminalTabID) {
    tabManager.selectTab(tabId)
    focusSurface(in: tabId)
    emitTaskStatusIfChanged()
  }

  func focusSelectedTab() {
    terminalStateLogger.interval("focusSelectedTab") {
      guard let tabId = tabManager.selectedTabId else { return }
      focusSurface(in: tabId)
    }
  }

  @discardableResult
  func focusAndInsertText(_ text: String) -> Bool {
    guard let tabId = tabManager.selectedTabId,
      let focusedId = focusedSurfaceIdByTab[tabId],
      let surface = surfaces[focusedId]
    else { return false }
    surface.requestFocus()
    surface.insertText(text, replacementRange: NSRange(location: 0, length: 0))
    return true
  }

  @discardableResult
  func focusAndRunCommand(_ text: String) -> Bool {
    guard let tabId = tabManager.selectedTabId,
      let focusedId = focusedSurfaceIdByTab[tabId],
      let surface = surfaces[focusedId]
    else { return false }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    let command = text.trimmingCharacters(in: .newlines)
    surface.requestFocus()
    surface.insertText(command, replacementRange: NSRange(location: 0, length: 0))
    return surface.submitLine()
  }

  func syncFocus(windowIsKey: Bool, windowIsVisible: Bool) {
    terminalStateLogger.interval("syncFocus") {
      lastWindowIsKey = windowIsKey
      lastWindowIsVisible = windowIsVisible
      applySurfaceActivity()
    }
  }

  func applySurfaceActivity() {
    terminalStateLogger.interval("applySurfaceActivity") {
      applySurfaceActivityImpl()
    }
  }

  private func applySurfaceActivityImpl() {
    let selectedTabId = tabManager.selectedTabId
    var surfaceToFocus: GhosttySurfaceView?
    for (tabId, tree) in trees {
      let focusedId = focusedSurfaceIdByTab[tabId]
      let isSelectedTab = (tabId == selectedTabId)
      let visibleSurfaceIDs = Set(tree.visibleLeaves().map(\.id))
      for surface in tree.leaves() {
        let activity = Self.surfaceActivity(
          isSurfaceVisibleInTree: visibleSurfaceIDs.contains(surface.id),
          isSelectedTab: isSelectedTab,
          windowIsVisible: lastWindowIsVisible == true,
          windowIsKey: lastWindowIsKey == true,
          focusedSurfaceID: focusedId,
          surfaceID: surface.id
        )
        surface.setOcclusion(activity.isVisible)
        surface.focusDidChange(activity.isFocused)
        if activity.isFocused {
          surfaceToFocus = surface
        }
      }
    }
    if let surfaceToFocus, surfaceToFocus.window?.firstResponder is GhosttySurfaceView {
      surfaceToFocus.window?.makeFirstResponder(surfaceToFocus)
    }
  }

  static func surfaceActivity(
    isSurfaceVisibleInTree: Bool = true,
    isSelectedTab: Bool,
    windowIsVisible: Bool,
    windowIsKey: Bool,
    focusedSurfaceID: UUID?,
    surfaceID: UUID
  ) -> SurfaceActivity {
    let isVisible = isSurfaceVisibleInTree && isSelectedTab && windowIsVisible
    let isFocused = isVisible && windowIsKey && focusedSurfaceID == surfaceID
    return SurfaceActivity(isVisible: isVisible, isFocused: isFocused)
  }

  @discardableResult
  func focusSurface(id: UUID) -> Bool {
    guard let tabId = tabId(containing: id),
      let surface = surfaces[id]
    else {
      return false
    }
    tabManager.selectTab(tabId)
    focusSurface(surface, in: tabId)
    return true
  }

  @discardableResult
  func closeFocusedTab() -> Bool {
    guard let tabId = tabManager.selectedTabId else { return false }
    requestClose(of: [tabId], as: .tab)
    return true
  }

  @discardableResult
  func closeFocusedSurface() -> Bool {
    guard let tabId = tabManager.selectedTabId,
      let focusedId = focusedSurfaceIdByTab[tabId],
      let surface = surfaces[focusedId]
    else {
      return false
    }
    surface.performBindingAction("close_surface")
    return true
  }

  @discardableResult
  func performBindingActionOnFocusedSurface(_ action: String) -> Bool {
    guard let tabId = tabManager.selectedTabId,
      let focusedId = focusedSurfaceIdByTab[tabId],
      let surface = surfaces[focusedId]
    else {
      return false
    }
    surface.performBindingAction(action)
    return true
  }

  @discardableResult
  func performBindingAction(_ action: String, onSurfaceID surfaceID: UUID) -> Bool {
    guard let surface = surfaces[surfaceID] else { return false }
    surface.performBindingAction(action)
    return true
  }

  @discardableResult
  func navigateSearchOnFocusedSurface(_ direction: GhosttySearchDirection) -> Bool {
    guard let tabId = tabManager.selectedTabId,
      let focusedId = focusedSurfaceIdByTab[tabId],
      let surface = surfaces[focusedId]
    else {
      return false
    }
    surface.navigateSearch(direction)
    return true
  }

  @discardableResult
  func closeTab(_ tabId: TerminalTabID) -> Bool {
    closeTab(tabId, confirmation: .prompt(.tab))
  }

  /// `retainForUndo: false` frees the surfaces at once, for closes that make
  /// no sense to restore (a replaced Run Script tab, a rolled-back launch).
  @discardableResult
  func closeTab(
    _ tabId: TerminalTabID,
    confirmation: TerminalCloseConfirmationMode,
    retainForUndo: Bool = true
  ) -> Bool {
    guard confirmCloseIfNeeded(tabIds: [tabId], mode: confirmation) else { return false }
    let wasRunScriptTab = tabId == runScriptTabId
    let record = retainForUndo ? makeClosedTabRecord(for: tabId) : nil
    if record != nil {
      detachTree(for: tabId)
    } else {
      removeTree(for: tabId)
    }
    unregisterTargetHandle(for: tabId)
    removeBoundDirectoryTab(tabId)
    tabManager.closeTab(tabId)
    if let selected = tabManager.selectedTabId {
      focusSurface(in: selected)
    } else {
      lastEmittedFocusSurfaceId = nil
    }
    emitTaskStatusIfChanged()
    if wasRunScriptTab {
      setRunScriptTabId(nil)
    }
    onTabClosed?()
    if let record {
      recordClosedTab(record)
    }
    return true
  }

  /// `closeTab(_:confirmation:)` for a caller that runs as a main-actor job
  /// (the CLI socket): the confirmation suspends it instead of blocking the
  /// main queue.
  func closeTabSuspendingForConfirmation(
    _ tabId: TerminalTabID,
    confirmation: TerminalCloseConfirmationMode
  ) async -> Bool {
    guard await confirmCloseSuspending(tabIds: [tabId], mode: confirmation) else { return false }
    return closeTab(tabId, confirmation: .skip)
  }

  private func confirmCloseSuspending(tabIds: [TerminalTabID], mode: TerminalCloseConfirmationMode) async -> Bool {
    func panes() -> [Set<UUID>] {
      tabIds.map { Set(trees[$0]?.leaves().map(\.id) ?? []) }
    }
    let asked = panes()
    guard let content = closeConfirmationContent(surfaceIDs: asked.flatMap(\.self), mode: mode) else {
      return true
    }
    guard await confirmCloseSuspending(content) else { return false }
    // The answer covers the panes the tabs had when the alert went up. If a
    // tab has gone or its panes changed meanwhile (a split from the CLI, a
    // pane that exited), close nothing: the caller can ask again.
    return panes() == asked
  }

  /// Closes tabs for a request that can come from a main-actor job: a menu item
  /// or a palette command arrives in a TCA effect, also through Ghostty. A close
  /// that needs no prompt is immediate. The prompt does not run in place there:
  /// see `TerminalCloseConfirmationAlert.confirmOutsideMainQueue`.
  func requestClose(of tabIds: [TerminalTabID], as target: TerminalCloseConfirmationTarget) {
    func close() {
      if case .tab = target, let tabId = tabIds.first {
        closeTab(tabId, confirmation: .skip)
      } else {
        closeTabs(tabIds)
      }
    }
    let surfaceIDs = tabIds.flatMap { trees[$0]?.leaves().map(\.id) ?? [] }
    guard closeConfirmationContent(surfaceIDs: surfaceIDs, mode: .prompt(target)) != nil else { return close() }
    Task {
      if await confirmCloseSuspending(tabIds: tabIds, mode: .prompt(target)) { close() }
    }
  }

  func closeOtherTabs(keeping tabId: TerminalTabID) {
    let ids = otherTabs(than: tabId)
    guard confirmCloseIfNeeded(tabIds: ids, mode: .prompt(.tabs(count: ids.count))) else { return }
    closeTabs(ids)
  }

  func closeTabsToRight(of tabId: TerminalTabID) {
    let ids = tabsToRight(of: tabId)
    guard confirmCloseIfNeeded(tabIds: ids, mode: .prompt(.tabs(count: ids.count))) else { return }
    closeTabs(ids)
  }

  func otherTabs(than tabId: TerminalTabID) -> [TerminalTabID] {
    tabManager.tabs.map(\.id).filter { $0 != tabId }
  }

  func tabsToRight(of tabId: TerminalTabID) -> [TerminalTabID] {
    guard let index = tabManager.tabs.firstIndex(where: { $0.id == tabId }) else { return [] }
    return tabManager.tabs.dropFirst(index + 1).map(\.id)
  }

  func closeAllTabs() {
    let ids = tabManager.tabs.map(\.id)
    guard confirmCloseIfNeeded(tabIds: ids, mode: .prompt(.tabs(count: ids.count))) else { return }
    closeTabs(ids)
  }

  /// Closes already-confirmed tabs as one undoable batch.
  func closeTabs(_ ids: [TerminalTabID]) {
    pendingCloseGroup = []
    for id in ids {
      closeTab(id, confirmation: .skip)
    }
    let records = pendingCloseGroup ?? []
    pendingCloseGroup = nil
    if !records.isEmpty {
      onCloseRecorded?(.tabs(worktreeID: worktreeID, records))
    }
  }

  func needsSetupScript() -> Bool {
    pendingSetupScript
  }

  func enableSetupScriptIfNeeded() {
    if pendingSetupScript {
      return
    }
    if tabManager.tabs.isEmpty {
      pendingSetupScript = true
    }
  }

  private func setupScriptInput(setupScript: String?) -> String? {
    guard pendingSetupScript, let script = setupScript else { return nil }
    return formatCommandInput(script)
  }

  func removeBoundDirectoryTab(_ tabId: TerminalTabID) {
    boundDirectoryTabIDs = boundDirectoryTabIDs.filter { $0.value != tabId }
  }

  private func tabID(withWorkingDirectoryKey directoryKey: String) -> TerminalTabID? {
    for tab in tabManager.tabs {
      let paneIDs = trees[tab.id]?.leaves().map(\.id) ?? []
      let hasMatchingPane = paneIDs.contains { paneID in
        guard
          let workingDirectory = inheritedSurfaceConfig(
            fromSurfaceId: paneID,
            context: GHOSTTY_SURFACE_CONTEXT_TAB
          ).workingDirectory
        else {
          return false
        }
        return boundDirectoryKey(for: workingDirectory) == directoryKey
      }
      if hasMatchingPane {
        return tab.id
      }
    }
    return nil
  }

  private func boundDirectoryKey(for url: URL) -> String {
    url.standardizedFileURL.path(percentEncoded: false)
  }

  // Env vars are injected into the surface's shell process via
  // `GhosttySurfaceView(environment:)`, so scripts no longer need a shell
  // export prefix.
  private func formatCommandInput(_ script: String) -> String? {
    makeCommandInput(script: script)
  }

  func runScriptInput(_ script: String) -> String? {
    formatCommandInput(script)
  }

  // Appends a bare `exit`, which preserves the most recent command status in
  // bash, zsh, and fish while remaining portable across those shells.
  // Without this, the interactive shell stays alive after the script finishes
  // and GHOSTTY_ACTION_SHOW_CHILD_EXITED never fires for completion detection.
  private func blockingScriptInput(_ script: String) -> String? {
    makeBlockingScriptInput(script: script)
  }

  func setRunScriptTabId(_ tabId: TerminalTabID?) {
    let wasRunning = runScriptTabId != nil
    runScriptTabId = tabId
    let isRunning = tabId != nil
    if wasRunning != isRunning {
      onRunScriptStatusChanged?(isRunning)
    }
  }

}
