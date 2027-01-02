//
//  ProwlApp.swift
//  Prowl
//
//  Created by khoi on 20/1/26.
//

import AppKit
import ComposableArchitecture
import Foundation
import GhosttyKit
import PostHog
import ProwlCLIShared
import Sentry
import Sharing
import SwiftUI

@MainActor
final class ProwlAppStoreBox {
  weak var store: StoreOf<AppFeature>?
}

private enum GhosttyCLI {
  static func argv(resolvedKeybindings: ResolvedKeybindingMap) -> [UnsafeMutablePointer<CChar>?] {
    var args: [UnsafeMutablePointer<CChar>?] = []
    let executable = CommandLine.arguments.first ?? "prowl"
    args.append(strdup(executable))
    for keybindArgument in AppShortcuts.ghosttyCLIKeybindArguments(from: resolvedKeybindings) {
      args.append(strdup(keybindArgument))
    }
    args.append(nil)
    return args
  }
}

@MainActor
final class ProwlAppDelegate: NSObject, NSApplicationDelegate {
  var appStore: StoreOf<AppFeature>? {
    didSet {
      guard let appStore else { return }
      setSystemNotificationTapHandler { [weak appStore] worktreeID, surfaceID in
        appStore?.send(.systemNotificationTapped(worktreeID: worktreeID, surfaceID: surfaceID))
      }
    }
  }

  /// Finder "Open With" and Dock drops. The reducer holds the folders until startup has
  /// restored the saved project list, so a cold launch does not need the delegate to wait.
  func application(_ application: NSApplication, open urls: [URL]) {
    let folders = FolderOpenRequest.folderURLs(in: urls)
    guard !folders.isEmpty else { return }
    application.surfaceMainWindow()
    appStore?.send(.repositories(.repositoryManagement(.openSystemFolders(folders))))
  }

  var terminalManager: WorktreeTerminalManager?
  var cliSocketServer: CLISocketServer?
  var remoteMirror: RemoteMirrorStore?
  var agentIslandWindowController: AgentIslandWindowController?

  func applicationDidFinishLaunching(_ notification: Notification) {
    WindowLifecycleDiagnostics.startMainThreadHeartbeat()
    WindowLifecycleDiagnostics.logWithWindows("applicationDidFinishLaunching")
    WindowLifecycleDiagnostics.noteWindowlessIfNoMainWindow("launch")
    WindowLifecycleDiagnostics.applyLaunchStallIfConfigured()
    // Disable press-and-hold accent menu so that key repeat works in the terminal.
    UserDefaults.standard.register(defaults: [
      "ApplePressAndHoldEnabled": false
    ])
    AgentProfileSeeder.seedIfNeeded()
    Task { await AgentRuntimeAvailabilityProbe.refresh() }
    agentIslandWindowController?.activate()
    // A launch in the background never resigns active, so seed the pause before the first
    // load. A normal launch becomes active right after this and resumes the polls.
    appStore?.send(.repositories(.setRemoteRefreshActive(NSApplication.shared.isActive)))
    appStore?.send(.appLaunched)
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    appStore?.send(.settings(.refreshAppLanguage))
    appStore?.send(.appActivityChanged(isActive: true))
    let app = NSApplication.shared
    let hasVisibleMainWindow = MainWindowSurface.hasVisibleMainWindow(in: app.windows)
    WindowLifecycleDiagnostics.logWithWindows(
      "applicationDidBecomeActive hasVisibleMainWindow=\(hasVisibleMainWindow)"
    )
    guard !hasVisibleMainWindow else { return }
    WindowLifecycleDiagnostics.log("applicationDidBecomeActive -> surfaceMainWindow()")
    app.surfaceMainWindow()
  }

  func applicationDidResignActive(_ notification: Notification) {
    appStore?.send(.appActivityChanged(isActive: false))
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    WindowLifecycleDiagnostics.logWithWindows(
      "applicationShouldHandleReopen hasVisibleWindows=\(flag)")
    if flag, MainWindowSurface.hasVisibleMainWindow(in: sender.windows) {
      WindowLifecycleDiagnostics.noteMainWindowAppeared()
      return true
    }
    let surfaced = sender.surfaceMainWindow()
    WindowLifecycleDiagnostics.log(
      "applicationShouldHandleReopen surfaced=\(surfaced) -> handled=\(!surfaced)")
    return !surfaced
  }

  func applicationWillTerminate(_ notification: Notification) {
    WindowLifecycleDiagnostics.logWithWindows("applicationWillTerminate")
    defer {
      agentIslandWindowController?.stop()
      cliSocketServer?.stop()
      remoteMirror?.stop()
    }
    saveTerminalLayout()
    terminalManager?.missionList.saveCloseTimers()
    terminalManager?.needsYou.saveReminders()
    terminalManager?.hangUpStartingShells()
  }

  private func saveTerminalLayout() {
    guard appStore?.state.savesTerminalLayout == true else { return }
    terminalManager?.persistLayoutSnapshotSync()
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    false
  }

}

/// The process entry. The app executable is also Ghostty's CLI through the
/// `Contents/MacOS/ghostty` symlink (docs-ai 085), so this check runs before any app setup.
@main
enum ProwlMain {
  static func main() {
    if GhosttyCLIEntry.isGhosttyInvocation(argv0: CommandLine.arguments.first) {
      GhosttyCLIEntry.run()
    }
    #if DEBUG
      // Each test shard needs AppKit and libghostty. Starting the workspace in every
      // host also starts competing file watchers, socket servers and agent scans.
      if NSClassFromString("XCTestCase") != nil, GhosttyRuntime.isRunningInTestEnvironment() {
        NSWindow.allowsAutomaticWindowTabbing = false
        GhosttyBundledResources.export()
        let bindings = KeybindingResolver.resolve(schema: .appResolverSchema())
        ProwlApp.initializeGhostty(resolvedKeybindings: bindings)
        NSApplication.shared.run()
        return
      }
    #endif
    ProwlApp.main()
  }
}

@MainActor
struct ProwlApp: App {
  @NSApplicationDelegateAdaptor(ProwlAppDelegate.self) private var appDelegate
  @State private var ghostty: GhosttyRuntime
  @State private var ghosttyShortcuts: GhosttyShortcutManager
  @State private var terminalManager: WorktreeTerminalManager
  @State private var remoteMirror: RemoteMirrorStore
  @State private var worktreeInfoWatcher: WorktreeInfoWatcherManager
  @State private var pullRequestRefreshCoordinator: PullRequestRefreshCoordinator
  @State private var commandKeyObserver: CommandKeyObserver
  @State private var cliSocketServer: CLISocketServer
  @State private var store: StoreOf<AppFeature>
  @State private var memoryWatchdog: MemoryWatchdog
  @State private var askAgentHelp = AskAgentHelpPresenter()

  private static func cliLaunchOpenPath() -> String? {
    let args = ProcessInfo.processInfo.arguments
    guard let flagIndex = args.firstIndex(of: ProwlSocket.cliOpenPathArgument),
      args.indices.contains(flagIndex + 1)
    else {
      return nil
    }
    let path = args[flagIndex + 1]
    return path.isEmpty ? nil : path
  }

  /// Reads a secret from Info.plist, returning nil when the value is empty or
  /// still contains an unsubstituted `$(VAR)` placeholder (the Makefile did not
  /// inject a value for that key).
  private static func infoPlistSecret(_ dictionary: [String: Any], key: String) -> String? {
    guard let value = dictionary[key] as? String else { return nil }
    guard !value.isEmpty, !value.hasPrefix("$(") else { return nil }
    return value
  }

  private static func bootstrapTelemetry(initialSettings: GlobalSettings) {
    #if !DEBUG
      let infoDictionary = Bundle.main.infoDictionary ?? [:]
      let releaseName = (infoDictionary["CFBundleShortVersionString"] as? String).map {
        "prowl@\($0)"
      }
      let environment = "production"

      if initialSettings.crashReportsEnabled,
        let dsn = infoPlistSecret(infoDictionary, key: "ProwlSentryDSN")
      {
        SentrySDK.start { options in
          options.dsn = dsn
          options.environment = environment
          if let releaseName { options.releaseName = releaseName }
          options.tracesSampleRate = 0.05
          options.enableAppHangTracking = false
          // Don't report failed HTTP requests. The SDK swizzles URLSession to
          // turn any 5xx response into an HTTPClientError, but every request we
          // make goes to servers we don't own (e.g. Sparkle fetching the
          // appcast from GitHub), so their 502s are noise, not our bugs.
          options.enableCaptureFailedRequests = false
        }
        // Match the Sentry user id to the PostHog distinct id so an event in
        // one system can be traced to the same install in the other.
        let sentryUser = Sentry.User(userId: InstallIdentifier.current)
        SentrySDK.setUser(sentryUser)
      }
      if initialSettings.analyticsEnabled,
        let apiKey = infoPlistSecret(infoDictionary, key: "ProwlPostHogAPIKey"),
        let host = infoPlistSecret(infoDictionary, key: "ProwlPostHogHost")
      {
        let config = PostHogConfig(apiKey: apiKey, host: host)
        config.enableSwizzling = false
        config.captureApplicationLifecycleEvents = false
        config.captureScreenViews = false
        PostHogSDK.shared.setup(config)
        PostHogSDK.shared.register(AnalyticsContext.superProperties)
        PostHogSDK.shared.identify(InstallIdentifier.current)
      }
    #endif
  }

  private static func makeGhosttyRuntime(initialSettings: GlobalSettings) -> GhosttyRuntime {
    GhosttyRuntime(
      initialColorScheme: initialSettings.appearanceMode.colorScheme,
      configSource: GhosttyConfigSource(dedicatedPath: initialSettings.ghosttyConfigPath)
    )
  }

  fileprivate static func initializeGhostty(resolvedKeybindings: ResolvedKeybindingMap) {
    // libghostty keeps the argv pointer and reads it again later
    // (`ghostty_config_load_cli_args`), so the array must live as long as the
    // process, like `CommandLine.unsafeArgv`. A Swift array's storage would be
    // freed when this function returns and leave libghostty with a dangling
    // `char**`; the leak here is intentional.
    let ghosttyArgv = GhosttyCLI.argv(resolvedKeybindings: resolvedKeybindings)
    let argv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: ghosttyArgv.count)
    argv.initialize(from: ghosttyArgv, count: ghosttyArgv.count)
    let argc = UInt(max(0, ghosttyArgv.count - 1))
    if ghostty_init(argc, argv) != GHOSTTY_SUCCESS {
      preconditionFailure("ghostty_init failed")
    }
  }

  @MainActor init() {
    NSWindow.allowsAutomaticWindowTabbing = false
    UserDefaults.standard.set(200, forKey: "NSInitialToolTipDelay")
    ProwlPaths.migrateUserWorkflows()
    @Shared(.settingsFile) var settingsFile
    let initialSettings = settingsFile.global
    let appLanguageClient = AppLanguageClient.liveValue

    let initialResolvedKeybindings = KeybindingResolver.resolve(
      schema: .appResolverSchema(),
      userOverrides: initialSettings.keybindingUserOverrides
    )
    Self.bootstrapTelemetry(initialSettings: initialSettings)
    GhosttyBundledResources.export()
    Self.initializeGhostty(resolvedKeybindings: initialResolvedKeybindings)
    let runtime = Self.makeGhosttyRuntime(initialSettings: initialSettings)
    _ghostty = State(initialValue: runtime)
    let shortcuts = GhosttyShortcutManager(runtime: runtime)
    _ghosttyShortcuts = State(initialValue: shortcuts)
    let dispatchStore = AgentDispatchStore.live(baseDirectory: ProwlPaths.baseDirectory)
    // The history views and the CLI coordinator read this outside of the app store.
    prepareDependencies { $0[WorkflowRunIndexClient.self] = .live(dispatchStore) }
    let terminalManager = WorktreeTerminalManager(
      runtime: runtime,
      preferredFontSize: initialSettings.terminalFontSize,
      agentDispatchStore: dispatchStore
    )
    terminalManager.startAgentHookRuntimeMaintenance()
    #if DEBUG
      MissionPausePlayback.start(in: terminalManager.missions)
    #endif
    _terminalManager = State(initialValue: terminalManager)
    let mirrors = Self.makeRemoteMirrorStore(manager: terminalManager, runtime: runtime)
    _remoteMirror = State(initialValue: mirrors)
    let worktreeInfoWatcher = WorktreeInfoWatcherManager()
    _worktreeInfoWatcher = State(initialValue: worktreeInfoWatcher)
    let storeBox = ProwlAppStoreBox()
    let workflowRuntime = Self.makeWorkflowRuntime(terminalManager: terminalManager, storeBox: storeBox)

    let coordinator = Self.makePullRequestRefreshCoordinator(storeBox: storeBox, manager: terminalManager)
    _pullRequestRefreshCoordinator = State(initialValue: coordinator)
    let keyObserver = CommandKeyObserver()
    _commandKeyObserver = State(initialValue: keyObserver)
    var initialAppState = AppFeature.State(
      settings: SettingsFeature.State(
        settings: initialSettings,
        appLanguage: appLanguageClient.current(),
        effectiveLanguageAtLaunch: ResolvedAppLanguage.effective(),
        systemPreferredLanguages: appLanguageClient.systemLanguages()
      )
    )
    initialAppState.showsCoordinationWarning = dispatchStore.coordination == nil
    if let cliOpenPath = Self.cliLaunchOpenPath() {
      initialAppState.launchRestoreMode = .cliOpenPath(cliOpenPath)
    }
    let appStore = Store(
      initialState: initialAppState
    ) {
      AppFeature()
        .logActions()
    } withDependencies: { values in
      values[MissionWorktreeGuard.self] = Self.makeMissionGuard(terminalManager, storeBox: storeBox)
      values.terminalClient = Self.makeTerminalClient(terminalManager: terminalManager).missions(terminalManager)
      values.worktreeInfoWatcher = WorktreeInfoWatcherClient(
        send: { worktreeInfoWatcher.handleCommand($0) },
        events: { worktreeInfoWatcher.eventStream() }
      )
      values[BranchNameSuggestionClient.self] = Self.makeBranchNameSuggestionClient(
        terminalManager: terminalManager
      )
      values.pullRequestRefreshCoordinator = Self.makePullRequestRefreshCoordinatorClient(
        coordinator: coordinator
      )
      workflowRuntime.install(into: &values)
      values.outgoingChangesClient = Self.makeOutgoingChangesClient(storeBox: storeBox)

    }

    _store = State(initialValue: appStore)
    storeBox.store = appStore

    let (cliServer, cliRouter) = Self.makeCLISocketServer(
      appStore: appStore,
      terminalManager: terminalManager,
      workflowCoordinatorBox: workflowRuntime.coordinatorBox,
      workflowReservations: workflowRuntime.reservations
    )
    mirrors.host.commandService = Self.makeMirrorCommandService(router: cliRouter, appStore: appStore)
    mirrors.openSettings = { appStore.send(.openRemoteMirrorSettings) }
    mirrors.showSelectedMirror = { _ = NSApplication.shared.surfaceMainWindow() }
    mirrors.startHostOnLaunchIfNeeded()

    _cliSocketServer = State(initialValue: cliServer)

    let watchdog = Self.makeMemoryWatchdog(appStore: appStore, terminalManager: terminalManager)
    #if !DEBUG
      watchdog.start()
    #endif
    _memoryWatchdog = State(initialValue: watchdog)

    runtime.onQuit = Self.quitHandler(for: appStore)
    appDelegate.appStore = appStore
    appDelegate.terminalManager = terminalManager
    appDelegate.remoteMirror = remoteMirror
    appDelegate.cliSocketServer = cliServer
    appDelegate.agentIslandWindowController = .init(
      store: appStore, terminalManager: terminalManager)
    #if DEBUG
      DebugWindowManager.shared.configure(store: appStore)
    #endif
  }

  @MainActor
  private static func makeMissionGuard(
    _ terminalManager: WorktreeTerminalManager, storeBox: ProwlAppStoreBox
  ) -> MissionWorktreeGuard {
    let store = terminalManager.agentDispatchStore.coordination
    store?.worktreeRefusal = { saved in
      guard let appStore = storeBox.store else { return .worktreeMissing }
      return appStore.state.repositories.missionWorktreeRefusal(saved)
    }
    let closer = makeMissionCloser(terminalManager) { storeBox.store }
    #if DEBUG
      GateClosePlayback.start(in: terminalManager.missions) { closer }
    #endif
    return MissionWorktreeGuard(closer: closer, missionsEnabled: FeatureFlags.liveValue.missions)
  }

  @MainActor
  static func makeMissionCloser(
    _ terminalManager: WorktreeTerminalManager, appStore: @escaping @MainActor () -> StoreOf<AppFeature>?
  ) -> MissionCloser {
    MissionCloser(
      tasks: terminalManager.agentDispatchStore,
      panes: {
        terminalManager.allWorktreeStates.flatMap { state in
          let protected = state.archiveCloseCheck().protectedPanes.map(cliProtectedPane)
          return state.surfaces.values.map { surface in
            MissionCloser.Pane(
              id: surface.id, title: state.paneTitle(surfaceID: surface.id, fallbackTabTitle: ""),
              maker: surface.maker,
              reasons: protected.first { $0.id == surface.id.uuidString }?.reasons ?? [])
          }
        }
          // Undo can keep a shell alive after the pane has left the layout.
          + terminalManager.closeUndoStack.retainedSurfaces.map { .init(id: $0.id, isOpen: false, maker: $0.maker) }
      },
      runs: { appStore().map { Array($0.state.workflowRuns.sessions.values) } ?? [] },
      cancelRun: { appStore()?.send(.workflowRuns(.userAction(runID: $0, .cancel))) },
      closePane: { pane in
        let owner = terminalManager.allWorktreeStates.first { $0.surfaceView(for: pane) != nil }
        owner?.closeSurface(id: pane, confirmation: .skip, retainForUndo: false)
        terminalManager.closeUndoStack.discardSurface(id: pane)
      })
  }

  /// Reads live store state so outgoing-changes resolvers pick up pull
  /// requests created or retargeted after the diff window was opened.
  @MainActor
  private static func makeOutgoingChangesClient(
    storeBox: ProwlAppStoreBox
  ) -> OutgoingChangesClient {
    .live(
      pullRequestInfo: { targetID in
        storeBox.store?.repositories.pullRequest(for: targetID) ?? nil
      }
    )
  }

  @MainActor
  private static func makePullRequestRefreshCoordinator(
    storeBox: ProwlAppStoreBox, manager: WorktreeTerminalManager
  ) -> PullRequestRefreshCoordinator {
    let coordination = manager.missions
    let reports = MissionReportLinks(store: coordination) { id in
      storeBox.store?.state.repositories.worktree(for: id)
    }
    reports.mergedResult = { [weak manager] link, activity in
      guard let manager, storeBox.store != nil else { throw MissionMergeReason.unavailable }
      let closer = makeMissionCloser(manager) { storeBox.store }
      try closer.closeAfterMerge(link, activity: activity)
    }
    coordination?.showsMergeReason = reports.showsReason
    coordination?.reportSubmitted = { reports.submitted($0) }
    return PullRequestRefreshCoordinator(
      githubCLI: .liveValue,
      clock: ContinuousClock()
    ) { outcome in
      if case .refreshed(let repository, let ids, let requests, _, _, _) = outcome {
        let forced = storeBox.store?.state.repositories.sentPullRequestRefreshMarks[repository] ?? []
        reports.refresh(ids, forced: forced, requests: requests)
      }
      storeBox.store?.send(
        .repositories(.githubIntegration(.pullRequestRefreshBatchOutcome(outcome)))
      )
    }
  }

  private static func makePullRequestRefreshCoordinatorClient(
    coordinator: PullRequestRefreshCoordinator
  ) -> PullRequestRefreshCoordinatorClient {
    PullRequestRefreshCoordinatorClient(
      enqueue: { request in
        Task { @MainActor in
          coordinator.enqueue(request)
        }
      },
      cancelHost: { host in
        Task { @MainActor in
          coordinator.cancelHost(host)
        }
      },
      reset: {
        Task { @MainActor in
          coordinator.reset()
        }
      }
    )
  }

  private static func makeMemoryWatchdog(
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager
  ) -> MemoryWatchdog {
    MemoryWatchdog(
      analyticsCapture: AnalyticsClient.liveValue.capture,
      contextProvider: { [appStore, terminalManager] in
        let repositoriesState = appStore.state.repositories
        let repositories = repositoriesState.repositories
        let repositoryCount = repositories.count
        let openedWorktreeCount = repositories.reduce(0) { $0 + $1.worktrees.count }
        let activeStates = terminalManager.activeWorktreeStates
        let terminalTabCount = activeStates.reduce(0) { $0 + $1.tabManager.tabs.count }
        return MemoryWatchdog.Context(
          repositoryCount: repositoryCount,
          openedWorktreeCount: openedWorktreeCount,
          terminalTabCount: terminalTabCount
        )
      }
    )
  }

  private static func makeTerminalClient(terminalManager: WorktreeTerminalManager) -> TerminalClient {
    TerminalClient(
      send: { command in
        terminalManager.handleCommand(command)
      },
      launchAgentProfile: { worktree, request in
        switch await terminalManager.prepareAgentProfileLaunch(request, in: worktree) {
        case .success(let preparation):
          terminalManager.launchPreparedAgentProfile(preparation, in: worktree)
        case .failure(let error):
          .failure(error)
        }
      },
      events: {
        terminalManager.eventStream()
      },
      observeAgentState: { surfaceID in
        terminalManager.observeAgentState(surfaceID: surfaceID)
      },
      hasProtectedPanes: terminalManager.hasProtectedPanes,
      canvasFocusedCard: {
        guard let worktreeID = terminalManager.canvasFocusedWorktreeID,
          let tabID = terminalManager.stateIfExists(for: worktreeID)?.tabManager.selectedTabId
        else { return nil }
        return CanvasCardRef(worktreeID: worktreeID, tabID: tabID)
      },
      canvasRestorableCard: { card in
        let states = terminalManager.activeWorktreeStates
        @MainActor func selectedCard(_ state: WorktreeTerminalState) -> CanvasCardRef? {
          guard let tabID = state.tabManager.selectedTabId, state.hasCanvasCard(tabID) else { return nil }
          return CanvasCardRef(worktreeID: state.worktreeID, tabID: tabID)
        }
        if let state = states.first(where: { $0.worktreeID == card.worktreeID }) {
          if state.hasCanvasCard(card.tabID) { return card }
          if let selected = selectedCard(state) { return selected }
        }
        return states.lazy.compactMap(selectedCard).first
      },
      canvasFocusedWorktreeID: {
        terminalManager.canvasFocusedWorktreeID
      },
      selectedSurfaceID: { worktreeID in
        guard let state = terminalManager.stateIfExists(for: worktreeID),
          let tabID = state.tabManager.selectedTabId
        else { return nil }
        return state.activeSurfaceID(for: tabID)
      },
      handoffSessionContextForSurface: { worktreeID, surfaceID in
        return makeHandoffSessionContext(
          worktreeID: worktreeID,
          paneID: surfaceID,
          paneTitle: nil,
          terminalManager: terminalManager
        )
      },
      latestUnreadNotification: {
        terminalManager.latestUnreadNotificationLocation()
      },
      focusSurface: { worktreeID, surfaceID in
        terminalManager.focusSurface(worktreeID: worktreeID, surfaceID: surfaceID)
      },
      markNotificationRead: { worktreeID, notificationID in
        terminalManager.markNotificationRead(worktreeID: worktreeID, notificationID: notificationID)
      },
      markNotificationsReadForSurface: { worktreeID, surfaceID in
        terminalManager.markNotificationsRead(worktreeID: worktreeID, surfaceID: surfaceID)
      },
      resumeAgent: { agentID in
        await terminalManager.agentRecords.resumeAgent(agentID)
      },
      answerNeedsYou: { decision in
        await terminalManager.needsYou.answer(decision)
      },
      agentPane: { agentID in
        terminalManager.pane(ofAgent: agentID)
      },
      openPane: { surfaceID in
        terminalManager.pane(at: surfaceID)
      },
      markMissionSeen: { terminalManager.missionList.markSeen($0) },
      keepMissionOpen: { terminalManager.missionList.keepOpen($0, notice: $1) },
      recoverMission: { missionID, recovery in
        await terminalManager.needsYou.recover(missionID, recovery)
      },
      missionAdoption: { missionID in
        MissionAdoptionDesk(tasks: terminalManager.agentDispatchStore).offer(for: missionID)
      },
      adoptMission: { offer, agentID in
        MissionAdoptionDesk(tasks: terminalManager.agentDispatchStore).adopt(offer, by: agentID)
      },
      setMissionPause: { command in
        guard let store = terminalManager.missions else { return false }
        do {
          try store.setPaused(command.paused, missionID: command.missionID)
          return true
        } catch {
          return false
        }
      }
    )
  }

  @MainActor
  private static func makeBranchNameSuggestionClient(
    terminalManager: WorktreeTerminalManager
  ) -> BranchNameSuggestionClient {
    var client = BranchNameSuggestionClient.liveValue
    client.gatherContext = { repositoryName, repository, existingBranchNames in
      let allStates = terminalManager.activeWorktreeStates
      let sameRepoStates = allStates.filter { $0.worktree.repositoryLocation.standardized == repository.standardized }

      let selectedID = terminalManager.selectedWorktreeID
      let sorted = sameRepoStates.sorted { lhs, rhs in
        if lhs.worktreeID == selectedID { return true }
        if rhs.worktreeID == selectedID { return false }
        let lhsTime = lhs.lastDefocusedAt ?? .distantPast
        let rhsTime = rhs.lastDefocusedAt ?? .distantPast
        return lhsTime > rhsTime
      }

      let hints: [BranchNameSuggestionContext.TerminalHint] = sorted.prefix(3).compactMap {
        (state) -> BranchNameSuggestionContext.TerminalHint? in
        guard let selectedTabID = state.tabManager.selectedTabId,
          let focusedSurfaceID = state.focusedSurfaceIdByTab[selectedTabID]
        else { return nil }

        let fallbackTitle =
          state.tabManager.tabs
          .first(where: { $0.id == selectedTabID })?.displayTitle ?? ""
        let paneTitle = state.paneTitle(
          surfaceID: focusedSurfaceID,
          fallbackTabTitle: fallbackTitle
        )

        let activeContent: String?
        if let surfaceView = state.surfaceView(for: focusedSurfaceID) {
          activeContent = surfaceView.readActiveContentsForCLI()
            .map { String($0.prefix(300)) }
        } else {
          activeContent = nil
        }

        return BranchNameSuggestionContext.TerminalHint(
          worktreeBranch: state.worktreeName,
          title: paneTitle,
          activeContent: activeContent
        )
      }

      return BranchNameSuggestionContext(
        repositoryName: repositoryName,
        existingBranchNames: existingBranchNames,
        terminalContexts: hints,
        llmAvailable: FoundationModelLLMService().isAvailable
      )
    }
    return client
  }

  private static func makeHandoffSessionContext(
    worktreeID: Worktree.ID,
    paneID: UUID,
    paneTitle: String?,
    terminalManager: WorktreeTerminalManager
  ) -> HandoffStore.SessionContext? {
    guard let state = terminalManager.stateIfExists(for: worktreeID),
      let surface = state.surfaceView(for: paneID)
    else {
      return nil
    }

    let agentState = state.surfaceAgentStates[paneID]
    let detectedAgent = agentState?.detectedAgent?.rawValue
    let nativeSession = agentState?.session
    let title = paneTitle ?? state.paneTitle(surfaceID: paneID, fallbackTabTitle: "")
    let screenText = surface.readScreenContentsForCLI() ?? surface.readViewportContentsForCLI()
    return HandoffStore.SessionContext(
      agent: detectedAgent,
      sessionID: nativeSession?.id,
      paneID: paneID.uuidString,
      paneTitle: title.isEmpty ? nil : title,
      source: nativeSession?.source.rawValue
        ?? (screenText == nil ? "terminal-unavailable" : "terminal-scrollback"),
      confidence: nativeSession?.confidence.rawValue ?? "fallback",
      transcriptPath: nativeSession?.transcriptPath?.path(percentEncoded: false),
      excerptText: screenText
    )
  }

  static func makeTargetResolver(
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager
  ) -> TargetResolver {
    TargetResolver {
      TargetResolutionSnapshotBuilder.makeSnapshot(
        repositoriesState: appStore.state.repositories,
        terminalManager: terminalManager
      )
    }
  }

  private static func makeReadCapture(
    request: ReadCaptureRequest,
    terminalManager: WorktreeTerminalManager
  ) -> ReadCaptureInput? {
    let target = request.target
    guard let state = terminalManager.stateIfExists(for: target.worktreeID),
      let surface = state.surfaceView(for: target.paneID)
    else {
      return nil
    }

    switch request.source {
    case .viewport:
      guard let viewportText = surface.readViewportContentsForCLI() else { return nil }
      return ReadCaptureInput(
        viewportText: viewportText,
        screenText: surface.readScreenContentsForCLI()
      )
    case .detection:
      guard let detectionText = surface.readActiveContentsForCLI() else { return nil }
      return ReadCaptureInput(detectionText: detectionText)
    }
  }

  private static func makeAgentReadRuntimeSnapshot(
    pane: String,
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager
  ) async -> Result<AgentReadRuntimeSnapshot, AgentReadSnapshotError> {
    let resolver = makeTargetResolver(appStore: appStore, terminalManager: terminalManager)
    let resolved: ResolvedTarget
    switch resolver.resolve(.pane(pane)) {
    case .success(let target):
      resolved = target
    case .failure(let error):
      let message =
        switch error {
        case .notFound(let message), .notUnique(let message): message
        }
      return .failure(.targetNotFound(message))
    }

    guard let state = terminalManager.stateIfExists(for: resolved.worktreeID),
      let surface = state.surfaceView(for: resolved.paneID),
      let tabID = state.tabId(containing: resolved.paneID)
    else {
      return .failure(.targetNotFound("Pane '\(pane)' is no longer available."))
    }

    _ = await state.detectAgentState(for: surface, tabId: tabID)
    guard let agentState = state.surfaceAgentStates[resolved.paneID],
      let detectedAgent = agentState.detectedAgent
    else {
      return .failure(.agentNotFound("Pane '\(pane)' does not host an active agent."))
    }
    guard detectedAgent == .codex || detectedAgent == .claude || detectedAgent == .trae else {
      return .failure(
        .unsupportedAgent("Agent '\(detectedAgent.rawValue)' is not supported by agents read."))
    }
    guard let activeText = surface.readActiveContentsForCLI() else {
      return .failure(.activeScreenUnreadable)
    }

    let detection = detectedAgent.detectScreen(in: activeText)
    let detectorScreen = detectedAgent.detectionSnapshot(from: activeText)
    let blockerText: String? =
      switch detectedAgent {
      case .codex: CodexScreenProfile.blockerText(in: detectorScreen)
      case .claude: ClaudeScreenProfile.blockerText(in: detectorScreen)
      case .trae: traeBlockerText(in: detectorScreen)
      default: nil
      }
    if detection.state == .blocked, blockerText == nil {
      return .failure(.blockerUnreadable)
    }

    let job = await AgentProcessProbe.shared.foregroundJob(
      processGroupID: surface.bridge.foregroundProcessGroupID(),
      childPID: surface.bridge.childPID()
    )
    guard let identified = job.flatMap(identifyAgentInJob)?.local, identified.agent == detectedAgent else {
      return .failure(.agentNotFound("Pane '\(pane)' no longer hosts the selected agent."))
    }

    let freshResolution = await AgentSessionResolver.shared.resolveFresh(
      identified: identified,
      workingDirectory: state.activeAgentWorkingDirectory(surfaceID: resolved.paneID),
      activeText: activeText,
      configRoot: state.launchProfilesBySurface[resolved.paneID]?.configRoot(
        forDetected: detectedAgent),
      surfaceID: resolved.paneID
    )
    let transcriptSession = freshResolution.session.flatMap { session -> AgentSession? in
      guard session.confidence == .exact || session.confidence == .high,
        session.transcriptPath != nil
      else {
        return nil
      }
      return session
    }

    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    let status = AgentsCommandStatus(rawValue: agentState.displayState.rawValue) ?? .idle
    return .success(
      AgentReadRuntimeSnapshot(
        target: agentReadTarget(from: resolved),
        agent: detectedAgent,
        status: status,
        rawState: detection.state.rawValue,
        detectionReason: agentState.decision?.reason.identifier ?? detection.reason.identifier,
        screenReason: detection.reason.identifier,
        lastChangedAt: formatter.string(from: agentState.lastChangedAt),
        blockerText: blockerText,
        transcriptSession: transcriptSession
      )
    )
  }

  private static func agentReadTarget(from target: ResolvedTarget) -> ReadTarget {
    ReadTarget(
      worktree: ReadTargetWorktree(
        id: target.worktreeID,
        name: target.worktreeName,
        path: target.worktreePath,
        rootPath: target.worktreeRootPath,
        kind: target.worktreeKind.rawValue
      ),
      tab: ReadTargetTab(
        id: target.tabID.uuidString, title: target.tabTitle, selected: target.tabSelected),
      pane: ReadTargetPane(
        id: target.paneID.uuidString,
        title: target.paneTitle,
        cwd: target.paneCWD,
        focused: target.paneFocused
      )
    )
  }

  private static func dispatchDateFormatter() -> ISO8601DateFormatter {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter
  }

  /// How Prowl opens the pane of an agent of a Mission, and of its coordinator.
  private static func makeMissionLaunch(
    appStore: StoreOf<AppFeature>, terminalManager: WorktreeTerminalManager
  ) -> MissionLauncher.Environment {
    .init(
      prepare: { await prepareCLIProfileLaunch($0, appStore: appStore, terminalManager: terminalManager) },
      launch: { launchCLIProfile($0, appStore: appStore, terminalManager: terminalManager) },
      cancelPreparation: { request in
        guard let preparation = request.preparedLaunch else { return }
        terminalManager.discardPreparedAgentProfileLaunch(preparation)
      },
      rollback: { target in
        terminalManager.stateIfExists(for: target.worktreeID)?
          .rollbackProfileLaunch(.tab, tabID: target.tabID, paneID: target.paneID)
      },
      bindTask: { try terminalManager.bindAgentDispatch(dispatchID: $0, target: $1) },
      agentID: { terminalManager.agentRecords.agentID(surfaceID: $0) },
      continueTasks: { terminalManager.continueDispatches(agentID: $0, target: $1) })
  }

  /// New Mission (docs-ai 103.045): the agents that split a request of the person into Missions.
  private static func makeCoordinatorLauncher(
    store: CoordinationStore, appStore: StoreOf<AppFeature>, terminalManager: WorktreeTerminalManager
  ) -> CoordinatorLauncher {
    CoordinatorLauncher(
      store: store, pendingWrites: terminalManager.agentDispatchStore.pendingWrites,
      environment: .init(
        profiles: {
          @Shared(.userGlobalSettings) var settings
          return settings.agentProfiles
        },
        folder: { try await coordinatorFolder(appStore: appStore) },
        launch: makeMissionLaunch(appStore: appStore, terminalManager: terminalManager),
        closePane: { terminalManager.closeReplacedPane($0) },
        isResuming: { terminalManager.agentRecords.isResuming($0) }))
  }

  private static func coordinatorFolder(appStore: StoreOf<AppFeature>) async throws -> TabResolvedTarget {
    let folder = ProwlPaths.coordinatorDirectory
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    } catch {
      throw CommandFailure(
        CLIErrorCode.createFailed, "Cannot create the coordinator folder. \(error.localizedDescription)")
    }
    func target() -> TabResolvedTarget? {
      let contexts = ListRuntimeSnapshotBuilder.orderedWorktreeContexts(from: appStore.state.repositories)
      return try? resolveCLITabCreationTarget(Repository.coordinatorFolder.id, worktrees: contexts).get()
    }
    if target() == nil { appStore.send(.repositories(.reloadRepositories(animated: false))) }
    // The restore of the layout closes a pane that opens earlier.
    let isReady = { @MainActor in appStore.state.isLaunchLayoutReady && target() != nil }
    guard await pollUntil(isReady, timeout: .seconds(15), clock: ContinuousClock()), let found = target()
    else { throw NewMissionRefusal.folderMissing }
    return found
  }

  // The team commands of `prowl mission` (docs-ai 103.029), on the Profile launch path of `create tab`.
  // swiftlint:disable:next function_parameter_count
  private static func makeMissionTeam(
    store: CoordinationStore, appStore: StoreOf<AppFeature>, terminalManager: WorktreeTerminalManager,
    tasks: TaskCommandHandler, dispatch: AgentDispatchCommandHandler, worktrees: WorktreeCommandHandler,
    missionGuard: MissionCommandGuard, resume: AgentResumeCommandHandler
  ) -> MissionTeamCommands {
    let launcher = MissionLauncher(
      store: store, tasks: terminalManager.agentDispatchStore, queue: terminalManager.heldMessages,
      environment: makeMissionLaunch(appStore: appStore, terminalManager: terminalManager))
    return MissionTeamCommands(
      store: store, tasks: terminalManager.agentDispatchStore, launcher: launcher,
      environment: .init(
        caller: { (try missionGuard.caller($0), missionGuard.resolveCaller($0)) },
        profiles: {
          @Shared(.userGlobalSettings) var settings
          return settings.agentProfiles
        },
        resolveWorktree: { reference in
          let contexts = ListRuntimeSnapshotBuilder.orderedWorktreeContexts(from: appStore.state.repositories)
          return resolveCLITabCreationTarget(reference, worktrees: contexts)
        },
        worktree: { resolveCLITerminalWorktree(id: $0, repositories: Array(appStore.state.repositories.repositories)) },
        createWorktree: { input, context, check in
          // The first tab is a shell. As with `worktree create`, it belongs to the caller. The panes of members do not.
          await PaneMaker.$current.withValue(missionGuard.paneMaker(context)) {
            await worktrees.create(input, check: check)
          }
        },
        resolvePane: { pane in
          let resolver = makeTargetResolver(appStore: appStore, terminalManager: terminalManager)
          guard case .success(let target) = resolver.resolve(.pane(pane.uuidString)) else { return nil }
          return TabResolvedTarget(from: target)
        },
        currentBinding: { try terminalManager.currentTaskBinding($0) },
        trustQuestion: { profile, worktree in
          let home = AgentProfileLaunchPlanner.dedicatedHomeDirectory(
            for: profile.id, base: ProwlPaths.agentProfileHomesDirectory)
          return FolderTrustCheck().question(
            for: profile, dedicatedHome: profile.bindsDedicatedHome ? home : nil,
            folder: URL(filePath: worktree.path), repositoryRoot: URL(filePath: worktree.root))
        },
        assign: { await dispatch.assign($0, issue: $1) },
        report: { try await tasks.report($0, pane: $1, isForced: $2) },
        reachesOnlyProwl: { pane in
          terminalManager.activeWorktreeStates.contains { $0.surfaceView(for: pane)?.reachesOnlyProwl == true }
        },
        headCommit: { worktree in
          guard worktree.isGitCheckout, let url = worktree.location.localURL else { return nil }
          return await MissionWorkReader().head(of: url)
        },
        closer: makeMissionCloser(terminalManager) { [weak appStore] in appStore }),
      sessions: .init(
        resume: { await resume.resume($0, member: $1, context: $2) },
        agentID: { terminalManager.agentRecords.agentID(surfaceID: $0) },
        resumeAgent: { await resume.resume($0, member: nil, context: $1) },
        canResume: { try terminalManager.agentRecords.checkResume($0) },
        isResuming: { terminalManager.agentRecords.isResuming($0) },
        isSettling: { terminalManager.agentDispatchStore.isSettlingLoss(agentID: $0) },
        closePane: { terminalManager.closeReplacedPane($0) }))
  }

  /// `prowl agents resume` (docs-ai 103 A6a): the Profile launch path of `create tab --profile`,
  /// in a background tab, with the resume form of the runtime and the record of the agent.
  static func makeAgentResumeHandler(
    coordination: CoordinationStore?,
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager
  ) -> AgentResumeCommandHandler {
    AgentResumeCommandHandler(
      records: terminalManager.agentRecords,
      paneHostsAgent: { terminalManager.paneHostsAgent($0) },
      profile: { id in
        @Shared(.userGlobalSettings) var settings
        return settings.agentProfiles.first { $0.id.uuidString == id }
      },
      worktree: { agentResumeWorktree($0, in: appStore.state.repositories) },
      launch: { profile, worktree, resume in
        let contexts = ListRuntimeSnapshotBuilder.orderedWorktreeContexts(from: appStore.state.repositories)
        guard case .success(let target) = resolveCLITabCreationTarget(worktree.id, worktrees: contexts) else {
          return .failure(.createFailed("The worktree of the agent is no longer available."))
        }
        var request = CLIProfileLaunchRequest(
          resource: .tab, target: target, profile: profile, prompt: nil, path: nil, direction: nil,
          background: true, dispatchID: nil, resume: resume)
        if (try? coordination?.coordinator(agentID: resume.agentID)) != nil {
          request.startsMember = true
          request.allowedCommands = CoordinatorLauncher.allowedCommands
        }
        let prepared: CLIProfileLaunchRequest
        switch await prepareCLIProfileLaunch(request, appStore: appStore, terminalManager: terminalManager) {
        case .success(let value): prepared = value
        case .failure(let failure): return .failure(failure)
        }
        return launchCLIProfile(prepared, appStore: appStore, terminalManager: terminalManager).flatMap { launched in
          UUID(uuidString: launched.paneID).map { .success($0) }
            ?? .failure(.createFailed("The launched Profile pane could not be resolved."))
        }
      },
      paneHandle: { surfaceID in
        terminalManager.allWorktreeStates.lazy.compactMap { $0.paneHandle(for: surfaceID) }.first
      },
      resumeDispatches: { agentID, pane, actor in
        let resolver = makeTargetResolver(appStore: appStore, terminalManager: terminalManager)
        guard case .success(let target) = resolver.resolve(.pane(pane.uuidString)) else {
          return AgentDispatchResumption(isListComplete: false)
        }
        return terminalManager.resumeAgentDispatches(
          agentID: agentID, target: TabResolvedTarget(from: target), actor: actor)
      },
      settleDispatches: { terminalManager.agentDispatchStore.agentEnded(agentID: $0) },
      dispatchesSettle: { terminalManager.agentDispatchStore.isSettlingLoss(agentID: $0) },
      agentProcessRuns: { terminalManager.agentRecords.agentProcessRuns(agentID: $0) },
      missionMember: { try coordination?.openMissionMember(agentID: $0) },
      layoutReady: { appStore.state.isLaunchLayoutReady }
    )
  }

  /// The worktree at the path of an agent record: `missing` when it is gone, archived, archiving,
  /// or deleting; `changed` when the path holds a worktree with another ID, root, or branch.
  static func agentResumeWorktree(
    _ recorded: AgentRecord.Worktree,
    in state: RepositoriesFeature.State
  ) -> AgentResumeCommandHandler.WorktreeCheck {
    for repository in state.repositories {
      let candidates = Array(repository.worktrees) + [repository.terminalWorktree].compactMap(\.self)
      guard let worktree = candidates.first(where: { $0.location.path == recorded.path }) else { continue }
      if state.removingRepositoryIDs.contains(repository.id) || state.archivingWorktreeIDs.contains(worktree.id)
        || state.deletingWorktreeIDs.contains(worktree.id) || state.isWorktreeArchived(worktree.id)
      {
        return .missing
      }
      guard worktree.id == recorded.id, worktree.repositoryLocation.path == recorded.root,
        worktree.name == recorded.branch
      else { return .changed }
      return .ready(worktree)
    }
    return .missing
  }

  /// `prowl message` (docs-ai 103 A2): the line goes in under the `agents.input` readiness rule
  /// and never over a draft.
  static func makeMessageHandler(
    senderLabel: @escaping MessageCommandHandler.SenderLabel,
    terminalManager: WorktreeTerminalManager,
    resolveCaller: @escaping MessageCommandHandler.ResolveCaller,
    resolveTarget: @escaping MessageCommandHandler.ResolveTarget,
    conditionSnapshot: @escaping @MainActor (TabResolvedTarget) -> AgentConditionSnapshot
  ) -> MessageCommandHandler {
    MessageCommandHandler(
      queue: terminalManager.heldMessages,
      resolveTarget: resolveTarget,
      resolveCaller: resolveCaller,
      senderLabel: senderLabel,
      senderAgentID: { terminalManager.agentRecords.agentID(surfaceID: $0) },
      readiness: { target, line in
        AgentInputReadiness.evaluate(conditionSnapshot(target)) {
          guard let surfaceID = UUID(uuidString: target.paneID),
            let state = terminalManager.stateIfExists(for: target.worktreeID)
          else {
            return AgentInputRefusal("The target terminal is no longer available.")
          }
          return state.dispatchInputProtection(surfaceID: surfaceID, delivering: line, policy: .refuse)
        }
      },
      deliver: { target, line, paste, isLive in
        guard let surfaceID = UUID(uuidString: target.paneID),
          let state = terminalManager.stateIfExists(for: target.worktreeID)
        else {
          return .notInserted
        }
        return await state.deliverAgentInput(
          line, surfaceID: surfaceID, policy: .refuse, origin: .automated, paste: paste, isLive: isLive)
      }
    )
  }

  // swiftlint:disable:next function_body_length cyclomatic_complexity
  static func makeCLICommandRouter(
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager,
    workflowCoordinatorBox: WorkflowCoordinatorBox = WorkflowCoordinatorBox(),
    workflowReservations: WorkflowPaneReservations = WorkflowPaneReservations(),
    agentSignalCallerResolver: AgentSignalCommandHandler.ResolveCaller? = nil,
    clock: any Clock<Duration> = ContinuousClock()
  ) -> CLICommandRouter {

    let listHandler = ListCommandHandler(
      resolveCaller: { context in
        terminalManager.callerPane(for: context)
      },
      snapshotProvider: {
        ListRuntimeSnapshotBuilder.makeSnapshot(
          repositoriesState: appStore.state.repositories,
          terminalManager: terminalManager
        )
      }
    )
    let profilesHandler = ProfilesCommandHandler {
      @Shared(.userGlobalSettings) var settings
      @Shared(.agentRuntimeAvailabilityProbeResults) var probeResults
      return ProfilesRuntimeSnapshot(
        profiles: settings.agentProfiles,
        probeResults: probeResults
      )
    }
    let projectsHandler = Self.makeProjectsHandler(appStore: appStore)
    let worktreeHandler = Self.makeWorktreeHandler(appStore: appStore, terminalManager: terminalManager)
    func profileNames() -> [String: String] {
      @Shared(.userGlobalSettings) var settings
      return Dictionary(
        settings.agentProfiles.map { ($0.id.uuidString, $0.name) }, uniquingKeysWith: { first, _ in first })
    }
    let agentsHandler = AgentsCommandHandler {
      var decisionsBySurfaceID: [UUID: AgentStateDecision] = [:]
      var screenDetectionsBySurfaceID: [UUID: AgentScreenDetection] = [:]
      var signalsBySurfaceID: [UUID: AgentSignalsPayload] = [:]
      for terminalState in terminalManager.activeWorktreeStates {
        for (surfaceID, scan) in terminalState.lastAgentScreenScanBySurface {
          screenDetectionsBySurfaceID[surfaceID] = scan.detection
        }
        for (surfaceID, state) in terminalState.surfaceAgentStates {
          decisionsBySurfaceID[surfaceID] = state.decision
          signalsBySurfaceID[surfaceID] = terminalManager.agentSignalsPayload(
            surfaceID: surfaceID,
            includeDiagnosticLast: false
          )
        }
      }
      return AgentsRuntimeSnapshot(
        repositoriesState: appStore.state.repositories,
        listSnapshot: ListRuntimeSnapshotBuilder.makeSnapshot(
          repositoriesState: appStore.state.repositories,
          terminalManager: terminalManager
        ),
        screenDetectionsBySurfaceID: screenDetectionsBySurfaceID,
        signalsBySurfaceID: signalsBySurfaceID,
        decisionsBySurfaceID: decisionsBySurfaceID,
        agentIDsBySurfaceID: terminalManager.agentRecords.agentIDsBySurfaceID,
        // A failed store read must not hide the live roster.
        suspended: try? AgentsCommandHandler.suspendedAgents(
          in: terminalManager.agentRecords, profileNames: profileNames)
      )
    } goneProvider: { caller in
      guard let records = try terminalManager.agentRecords.goneRecords(caller: caller) else { return nil }
      return AgentsGoneSnapshot(
        records: records, profileNamesByID: profileNames(),
        counts: records.isEmpty ? [:] : try terminalManager.agentRecords.recoveryTaskCounts())
    }
    let resolveAgentSignalCaller: AgentSignalCommandHandler.ResolveCaller =
      agentSignalCallerResolver ?? { context in
        terminalManager.callerPane(for: context)
      }
    let agentSignalHandler = AgentSignalCommandHandler(
      resolveCaller: resolveAgentSignalCaller,
      recordSignal: { caller, signal in
        terminalManager.recordAgentSignal(signal, caller: caller)
      }
    )
    let agentHookHandler = AgentNativeHookCommandHandler(
      resolveCaller: resolveAgentSignalCaller,
      recordHook: { caller, input in
        terminalManager.recordAgentNativeHook(input, caller: caller)
      }
    )
    let dispatchCompleteHandler = AgentDispatchCompleteCommandHandler(
      resolveCaller: resolveAgentSignalCaller,
      complete: { surfaceID, outcome, summary in
        do {
          return .success(
            try terminalManager.completeAgentDispatch(
              surfaceID: surfaceID,
              outcome: outcome,
              summary: summary
            ))
        } catch let error as AgentDispatchStoreError {
          return .failure(error)
        } catch {
          return .failure(.notFound)
        }
      },
      intercept: { surfaceID in
        Self.workflowDeliveryRefusal(
          surfaceID: surfaceID, appStore: appStore, terminalManager: terminalManager)
          ?? TaskCommandHandler.legacyRefusal(store: terminalManager.agentDispatchStore, caller: surfaceID)
      }
    )
    let dispatchAbandonHandler = AgentDispatchAbandonCommandHandler(
      abandon: { dispatchID, reason in
        do {
          return .success(
            try await terminalManager.abandonAgentDispatch(dispatchID: dispatchID, reason: reason))
        } catch let error as AgentDispatchStoreError {
          return .failure(error)
        } catch {
          return .failure(.notFound)
        }
      }
    )
    let agentReadHandler = AgentReadCommandHandler(
      snapshotProvider: { pane in
        await Self.makeAgentReadRuntimeSnapshot(
          pane: pane,
          appStore: appStore,
          terminalManager: terminalManager
        )
      },
      resultProvider: { agent, path, maxBytes in
        await Task.detached(priority: .userInitiated) {
          AgentTranscriptResultReader.read(agent: agent, at: path, maxBytes: maxBytes)
        }.value
      }
    )
    let sendHandler = SendCommandHandler(
      resolveProvider: { selector in
        let resolver = TargetResolver {
          TargetResolutionSnapshotBuilder.makeSnapshot(
            repositoriesState: appStore.state.repositories,
            terminalManager: terminalManager
          )
        }
        return resolver.resolve(selector).map { SendResolvedTarget(from: $0) }
      },
      textDelivery: { target, text, trailingEnter in
        guard let state = terminalManager.stateIfExists(for: target.worktreeID) else { return false }
        guard trailingEnter else { return state.insertCommittedText(text, in: target.paneID) }
        return await state.submitAgentLine(text, surfaceID: target.paneID, purpose: .send) == .submitted
      },
      waiterProvider: { worktreeID, surfaceID in
        terminalManager.stateIfExists(for: worktreeID)?
          .waitForCommandFinished(surfaceID: surfaceID)
      },
      captureProvider: { target in
        guard let state = terminalManager.stateIfExists(for: target.worktreeID),
          let surface = state.surfaceView(for: target.paneID),
          let viewportText = surface.readViewportContentsForCLI()
        else {
          return nil
        }
        return ReadCaptureInput(
          viewportText: viewportText,
          screenText: surface.readScreenContentsForCLI()
        )
      }
    )
    let focusHandler = FocusCommandHandler(
      resolveProvider: { selector in
        let resolver = TargetResolver {
          TargetResolutionSnapshotBuilder.makeSnapshot(
            repositoriesState: appStore.state.repositories,
            terminalManager: terminalManager
          )
        }
        return resolver.resolve(selector).map { FocusResolvedTarget(from: $0) }
      },
      focusPerformer: { target in
        terminalManager.commandFocus.commandShowedWindow()
        selectCLIWorktreeContext(
          worktreeID: target.worktreeID,
          appStore: appStore,
          terminalManager: terminalManager
        )
        guard let state = terminalManager.stateIfExists(for: target.worktreeID) else {
          return false
        }
        return state.focusSurface(id: target.paneID)
      },
      bringToFront: {
        bringMainWindowToFront()
      }
    )
    let openHandler = Self.makeOpenHandler(appStore: appStore, terminalManager: terminalManager)
    let readHandler = ReadCommandHandler(
      resolveProvider: { selector in
        let resolver = TargetResolver {
          TargetResolutionSnapshotBuilder.makeSnapshot(
            repositoriesState: appStore.state.repositories,
            terminalManager: terminalManager
          )
        }
        return resolver.resolve(selector).map { ReadResolvedTarget(from: $0) }
      },
      captureProvider: { request in
        Self.makeReadCapture(request: request, terminalManager: terminalManager)
      }
    )
    let keyHandler = KeyCommandHandler(
      resolveProvider: { selector in
        let resolver = TargetResolver {
          TargetResolutionSnapshotBuilder.makeSnapshot(
            repositoriesState: appStore.state.repositories,
            terminalManager: terminalManager
          )
        }
        return resolver.resolve(selector).map { KeyResolvedTarget(from: $0) }
      },
      keyDelivery: { target, token, repeatCount in
        guard let state = terminalManager.stateIfExists(for: target.worktreeID) else {
          return KeyDeliveryResult(attempted: repeatCount, delivered: 0)
        }
        let delivered = (0..<repeatCount).count { _ in
          state.sendKeyToken(token, in: target.paneID, origin: .targeted)
        }
        return KeyDeliveryResult(attempted: repeatCount, delivered: delivered)
      }
    )
    let resolveTabTarget: TabCommandHandler.ResolveProvider = { selector in
      let resolver = TargetResolver {
        TargetResolutionSnapshotBuilder.makeSnapshot(
          repositoriesState: appStore.state.repositories,
          terminalManager: terminalManager
        )
      }
      return resolver.resolve(selector).map { TabResolvedTarget(from: $0) }
    }
    let resolveLifecycleTarget: LifecycleCommandHandler.ResolveCloseTargetProvider = { selector in
      let resolver = TargetResolver {
        TargetResolutionSnapshotBuilder.makeSnapshot(
          repositoriesState: appStore.state.repositories,
          terminalManager: terminalManager
        )
      }
      return resolver.resolveLifecycleTarget(selector)
    }
    let agentConditionSnapshot: @MainActor (TabResolvedTarget) -> AgentConditionSnapshot = {
      target in
      guard let surfaceID = UUID(uuidString: target.paneID) else {
        return .init(agent: nil, signal: nil, revision: 0, isLive: false, signals: .empty)
      }
      let agent = appStore.state.repositories.activeAgents.entries.first {
        $0.surfaceID == surfaceID
      }
      return terminalManager.agentConditionSnapshot(surfaceID: surfaceID, agent: agent)
    }
    // An empty screen during a delayed echo is not proof that the composer is clear.
    terminalManager.heldMessages.hasUnconfirmedInput = { [weak terminalManager] target in
      guard let id = UUID(uuidString: target.pane.id),
        let state = terminalManager?.stateIfExists(for: target.worktree.id),
        let surface = state.surfaceView(for: id)
      else { return false }
      return state.unsentAgentLines[id]?.inputGeneration == surface.inputGeneration
    }
    let agentWaitHandler = AgentWaitCommandHandler(
      observeDispatch: { dispatchID in
        do {
          return .success(try terminalManager.observeAgentDispatch(dispatchID: dispatchID))
        } catch let error as AgentDispatchStoreError {
          return .failure(error)
        } catch {
          return .failure(.notFound)
        }
      },
      revalidateDispatch: { terminalManager.revalidateAgentDispatch($0) },
      queueReason: { terminalManager.heldMessages.reason(forDispatch: $0, target: $1) },
      observeCondition: { surfaceID in
        terminalManager.observeAgentState(surfaceID: surfaceID)
      },
      resolveConditionTarget: { pane in
        resolveTabTarget(.pane(pane))
      },
      conditionSnapshot: agentConditionSnapshot,
      signalsProvider: { target in
        guard let surfaceID = UUID(uuidString: target.pane.id) else { return .empty }
        return terminalManager.agentSignalsPayload(surfaceID: surfaceID)
      },
      screenProvider: { target in
        guard let surfaceID = UUID(uuidString: target.pane.id),
          let state = terminalManager.stateIfExists(for: target.worktree.id),
          let surface = state.surfaceView(for: surfaceID)
        else {
          return nil
        }
        return surface.readActiveContentsForCLI()
      }
    )
    terminalManager.resolvePane = { pane in
      guard case .success(let target) = resolveTabTarget(.pane(pane.uuidString)) else { return nil }
      return target
    }
    #if DEBUG
      UndoClosePlayback.start(terminalManager)
    #endif
    let factReader = TaskFactReader()
    terminalManager.agentDispatchStore.liveAgentID = { [weak terminalManager] id in
      terminalManager?.agentRecords.agentID(surfaceID: id)
    }
    let senderLabel: MessageCommandHandler.SenderLabel = { caller in
      let handle = terminalManager.stateIfExists(for: caller.worktreeID)?.paneHandle(for: caller.surfaceID)
      let name = appStore.state.repositories.activeAgents.entries.first { $0.surfaceID == caller.surfaceID }?
        .displayName
      let pane = handle.map { "p\($0)" } ?? caller.surfaceID.uuidString
      return name.map { "\($0) (\(pane))" } ?? pane
    }
    let missionGuard = makeMissionCommandGuard(
      appStore: appStore, terminalManager: terminalManager, resolveCaller: resolveAgentSignalCaller)
    let taskHandler = TaskCommandHandler(
      store: terminalManager.agentDispatchStore, resolveCaller: resolveAgentSignalCaller,
      senderLabel: senderLabel, queue: terminalManager.heldMessages,
      moveTarget: { pane in
        guard case .success(let target) = resolveTabTarget(.pane(pane)),
          let binding = try? terminalManager.currentTaskBinding(target)
        else { throw TaskReviewFailure.invalidTarget }
        return binding
      },
      available: { binding in
        guard terminalManager.canReturnTask(to: binding),
          case .success(let target) = resolveTabTarget(.pane(binding.surfaceID.uuidString))
        else { return false }
        let current = agentConditionSnapshot(target)
        return current.isLive && current.agent != nil && current.agent?.remote == nil
      },
      facts: { target, canExtend in
        guard
          let tree = resolveCLITerminalWorktree(
            id: target.worktree.id, repositories: Array(appStore.state.repositories.repositories)),
          tree.isGitCheckout, case .local(let url) = tree.location
        else {
          TaskFactReader.log(.noCheckout, elapsed: .zero)
          return .init()
        }
        let original = try? CoordinationStore.currentWorktree(tree)
        var reading = await factReader.reading(url, canExtend: canExtend)
        if let current = try? CoordinationStore.currentWorktree(tree), original?.isSame(as: current) == true {
          reading.worktree = current
        }
        return reading
      },
      work: { await MissionWorkReader().read($0, isOpen: $1) },
      flags: FeatureFlags.liveValue,
      missionCaller: { try? missionGuard.caller($0) },
      personText: { [weak terminalManager] in terminalManager?.personTextTime(in: $0) })
    terminalManager.heldMessages.reminder = { [weak terminalManager] target in
      guard let pane = UUID(uuidString: target),
        case .member = try? terminalManager?.agentDispatchStore.coordination?.missionPane(at: pane)
      else { return "" }
      return MissionCard.reminder
    }
    let dispatchHandler = AgentDispatchCommandHandler(
      resolveTarget: { pane in
        resolveTabTarget(.pane(pane))
      },
      inputProtection: { target, text, policy in
        guard let surfaceID = UUID(uuidString: target.paneID),
          let state = terminalManager.stateIfExists(for: target.worktreeID)
        else {
          return AgentInputRefusal("The target terminal is no longer available.")
        }
        return state.dispatchInputProtection(surfaceID: surfaceID, delivering: text, policy: policy)
      },
      queue: terminalManager.heldMessages,
      conditionSnapshot: agentConditionSnapshot,
      issueDispatch: { target, request in
        do {
          return .success(
            try terminalManager.issueAgentDispatch(
              boundTo: target, taskBody: request.prompt, serves: request.serves, notify: request.notify))
        } catch let error as AgentDispatchStoreError {
          return .failure(error)
        } catch {
          return .failure(.bindingMissing)
        }
      },
      deliverPrompt: { target, text, policy, origin in
        guard let surfaceID = UUID(uuidString: target.paneID),
          let state = terminalManager.stateIfExists(for: target.worktreeID)
        else {
          return .notInserted
        }
        // A prepared pointer can include silent notices from several Missions. If the holds
        // changed while clearing, let the queue rebuild the whole line before it goes in.
        let store = terminalManager.heldMessages.store
        let pauses = store?.pauses
        return await state.deliverAgentInput(
          text, surfaceID: surfaceID, policy: policy, origin: origin,
          canInsertAfterClearing: { store?.pauses == pauses })
      },
      cancelDispatch: { dispatchID in
        terminalManager.cancelAgentDispatchIssuance(dispatchID: dispatchID)
      }
    )
    let createTabWithFocus: @MainActor (TabResolvedTarget, String?, Bool) -> TabResolvedTarget? = {
      target, path, focus in
      let repositories = Array(appStore.state.repositories.repositories)
      guard
        let worktree = resolveCLITerminalWorktree(
          id: target.worktreeID, repositories: repositories, terminalManager: terminalManager)
      else {
        return nil
      }
      if focus {
        selectCLIWorktreeContextForNewTab(
          worktreeID: target.worktreeID,
          appStore: appStore,
          terminalManager: terminalManager
        )
      }
      let state = terminalManager.state(for: worktree)
      let directory = path.map { URL(fileURLWithPath: $0, isDirectory: true) }
      guard
        let tabID = state.createTab(
          focusing: focus, selecting: focus, workingDirectoryOverride: directory)
      else {
        return nil
      }
      let resolver = makeTargetResolver(appStore: appStore, terminalManager: terminalManager)
      switch resolver.resolve(.tab(tabID.rawValue.uuidString)) {
      case .success(let resolved):
        return TabResolvedTarget(from: resolved)
      case .failure:
        return nil
      }
    }
    let createTab: TabCommandHandler.CreateTabProvider = { createTabWithFocus($0, $1, true) }
    let createPane: LifecycleCommandHandler.CreatePaneProvider = { anchor, direction in
      createCLIPane(
        anchor: anchor,
        direction: direction,
        appStore: appStore,
        terminalManager: terminalManager
      )
    }
    let closeTab: TabCommandHandler.CloseTabProvider = { target, force in
      guard let tabUUID = UUID(uuidString: target.tabID),
        let state = terminalManager.stateIfExists(for: target.worktreeID)
      else {
        return false
      }
      return await state.closeTabSuspendingForConfirmation(
        TerminalTabID(rawValue: tabUUID),
        confirmation: force ? .skip : .prompt(.tab)
      )
    }
    let closePane: PaneCommandHandler.ClosePaneProvider = { target, force in
      guard let paneID = UUID(uuidString: target.paneID),
        let state = terminalManager.stateIfExists(for: target.worktreeID)
      else {
        return false
      }
      return await state.closeSurfaceSuspendingForConfirmation(
        id: paneID,
        confirmation: force ? .skip : .prompt(.pane)
      )
    }
    let closeRules = CLICloseRules(
      isAgent: { if case .agent = try? missionGuard.caller($0) { true } else { false } },
      work: { target in
        guard let state = terminalManager.stateIfExists(for: target.target.worktreeID),
          let tabID = UUID(uuidString: target.target.tabID)
        else { return .init() }
        let pane = target.resource == .pane ? UUID(uuidString: target.target.paneID) : nil
        return cliTerminalWork(state.unattendedCloseCheck(of: [TerminalTabID(rawValue: tabID)], pane: pane))
      },
      waitingSteps: { target in
        let tabID = UUID(uuidString: target.target.tabID).map(TerminalTabID.init(rawValue:))
        let tree = tabID.flatMap { terminalManager.stateIfExists(for: target.target.worktreeID)?.trees[$0] }
        let panes =
          target.resource == .pane
          ? [target.target.paneID].compactMap(UUID.init(uuidString:)) : tree?.leaves().map(\.id) ?? []
        return appStore.state.workflowRuns.waitingSteps(in: Set(panes))
      },
      isPromptOpen: { TerminalCloseConfirmationGate.isPresenting })
    let lifecycleHandler = LifecycleCommandHandler(
      resolveCreateTarget: resolveTabTarget,
      resolveCloseTarget: resolveLifecycleTarget,
      createTab: createTab,
      createPane: createPane,
      createBackgroundTab: { createTabWithFocus($0, $1, false) },
      resolveTabCreationTarget: { selector in
        guard case .worktree(let value) = selector else { return resolveTabTarget(selector) }
        let contexts = ListRuntimeSnapshotBuilder.orderedWorktreeContexts(
          from: appStore.state.repositories)
        return resolveCLITabCreationTarget(value, worktrees: contexts)
      },
      profiles: {
        @Shared(.userGlobalSettings) var settings
        return settings.agentProfiles
      },
      resolveCaller: { context in
        terminalManager.callerPane(for: context)
      },
      prepareAgentProfile: { request in
        await prepareCLIProfileLaunch(
          request,
          appStore: appStore,
          terminalManager: terminalManager
        )
      },
      launchAgentProfile: { request in
        launchCLIProfile(
          request,
          appStore: appStore,
          terminalManager: terminalManager
        )
      },
      cancelProfilePreparation: { request in
        guard let preparation = request.preparedLaunch else { return }
        terminalManager.discardPreparedAgentProfileLaunch(preparation)
      },
      issueDispatch: { request in
        do {
          let snapshot = try terminalManager.agentDispatchStore.issue(
            taskBody: request.prompt, serves: request.serves, notify: request.notify)
          guard case .pending(let record) = snapshot.payload(using: Self.dispatchDateFormatter())
          else {
            return .failure(.capacityExceeded)
          }
          return .success(record)
        } catch let error as AgentDispatchStoreError {
          return .failure(error)
        } catch {
          return .failure(.capacityExceeded)
        }
      },
      bindDispatch: { dispatchID, target in
        do {
          try terminalManager.bindAgentDispatch(dispatchID: dispatchID, target: target)
          return .success(())
        } catch let error as AgentDispatchStoreError {
          return .failure(error)
        } catch {
          return .failure(.notFound)
        }
      },
      cancelDispatch: { dispatchID in
        terminalManager.cancelAgentDispatchIssuance(dispatchID: dispatchID)
      },
      rollbackProfileLaunch: { resource, target in
        // A forced close never asks, so it needs no suspending variant.
        guard let state = terminalManager.stateIfExists(for: target.worktreeID) else { return }
        state.rollbackProfileLaunch(resource, tabID: target.tabID, paneID: target.paneID)
      },
      closeTab: closeTab,
      closePane: closePane,
      closeRules: closeRules
    )
    let tabHandler = TabCommandHandler(
      resolveProvider: resolveTabTarget,
      createTab: createTab,
      closeTab: closeTab,
      closeRules: closeRules
    )
    let paneHandler = PaneCommandHandler(
      resolveProvider: resolveTabTarget,
      closePane: closePane,
      closeRules: closeRules
    )
    let workflowCoordinator = Self.makeWorkflowCoordinator(
      appStore: appStore,
      terminalManager: terminalManager,
      rendezvous: WorkflowCLIRendezvous(),
      reservations: workflowReservations
    )
    workflowCoordinatorBox.coordinator = workflowCoordinator
    let workflowHandler = WorkflowCommandHandler(
      snapshotProvider: {
        Self.makeWorkflowRuntimeSnapshot(appStore: appStore, terminalManager: terminalManager)
      },
      runtime: workflowCoordinator
    )
    let coordination = terminalManager.agentDispatchStore.coordination
    #if DEBUG
      let recorder = CommandRecorder.privateInstance(store: coordination)
      let eventsHandler = EventsCommandHandler(store: coordination) { try recorder?.commands() }
    #else
      let eventsHandler = EventsCommandHandler(store: coordination)
    #endif
    let agentResumeHandler = makeAgentResumeHandler(
      coordination: coordination, appStore: appStore, terminalManager: terminalManager)
    terminalManager.agentRecords.resumeAgent = { [weak agentResumeHandler] agentID in
      guard let agentResumeHandler else { return .other }
      return await agentResumeHandler.resume(agentID)
    }
    if FeatureFlags.liveValue.missions {
      terminalManager.needsYou.decide = { [weak taskHandler] input, subject in
        guard let taskHandler else { return .other }
        return await taskHandler.decideInApp(input, about: subject)
      }
      #if DEBUG
        ResultReminderPlayback.start(terminalManager.needsYou)
        AnswerPlayback.start(terminalManager.needsYou)
      #endif
      terminalManager.needsYou.start()
      terminalManager.missionList.idleClose = MissionIdleClose(
        inspect: { try await GitClient.local.idleCloseHold(in: $0) },
        closer: { [weak terminalManager, weak appStore] in
          guard let terminalManager, let appStore else { return nil }
          return makeMissionCloser(terminalManager) { appStore }
        })
      #if DEBUG
        MissionTimerPlayback.start(terminalManager.missionList)
      #endif
      terminalManager.missionList.start(offersCloseNotices: appStore.state.settings.showSidebarMissions)
    }
    if FeatureFlags.liveValue.missions, let coordination {
      let coordinators = makeCoordinatorLauncher(
        store: coordination, appStore: appStore, terminalManager: terminalManager)
      terminalManager.coordinators = coordinators
      #if DEBUG
        NewMissionPlayback.start(
          coordinators, profiles: coordinators.profiles, isReady: { appStore.state.isLaunchLayoutReady })
      #endif
    }
    let missionTeam = coordination.map { coordination in
      makeMissionTeam(
        store: coordination, appStore: appStore, terminalManager: terminalManager, tasks: taskHandler,
        dispatch: dispatchHandler, worktrees: worktreeHandler, missionGuard: missionGuard, resume: agentResumeHandler)
    }
    if FeatureFlags.liveValue.missions, let missionTeam {
      terminalManager.startMission = { [weak missionTeam] input in
        guard let missionTeam else { throw MissionRefusal.launchEnded }
        return try await missionTeam.start(input, context: .app)
      }
      terminalManager.closedMissions = { [weak missionTeam] limit in
        guard let missionTeam else { throw MissionRefusal.launchEnded }
        return try missionTeam.closedMissions(limit: limit)
      }
      terminalManager.reopenMission = { [weak missionTeam] mission in
        // The restore of the layout closes a pane that opens earlier.
        guard let missionTeam, await pollUntil({ appStore.state.isLaunchLayoutReady }, clock: ContinuousClock()) else {
          return .failed(String(localized: "Prowl is not ready yet. Try again in a moment."))
        }
        return await missionTeam.reopenInApp(mission)
      }
    }
    terminalManager.needsYou.recover = { [weak missionTeam] missionID, recovery in
      // The restore of the layout closes a pane that opens earlier.
      guard let missionTeam, await pollUntil({ appStore.state.isLaunchLayoutReady }, clock: ContinuousClock()) else {
        return String(localized: "Prowl is not ready yet. Try again in a moment.")
      }
      return await missionTeam.recover(missionID, recovery)
    }
    coordination?.profileNameOfAgent = { [weak coordination] id in
      guard let profile = try? coordination?.agent(id: id)?.profileID else { return nil }
      return profileNames()[profile]
    }
    let router = CLICommandRouter(
      resolveDispatchCaller: resolveAgentSignalCaller,
      eventIdentity: { [weak coordination] in coordination?.eventIdentity($0) },
      missionGuard: missionGuard,
      layoutReady: { appStore.state.isLaunchLayoutReady },
      clock: clock,
      openHandler: openHandler,
      listHandler: listHandler,
      agentsHandler: agentsHandler,
      agentsReadHandler: agentReadHandler,
      agentsSignalHandler: agentSignalHandler,
      agentsHookHandler: agentHookHandler,
      agentsDispatchHandler: dispatchHandler,
      agentsDispatchCompleteHandler: dispatchCompleteHandler,
      agentsDispatchAbandonHandler: dispatchAbandonHandler,
      agentsWaitHandler: agentWaitHandler,
      agentsResumeHandler: agentResumeHandler,
      taskHandler: taskHandler,
      inboxHandler: InboxCommandHandler(store: coordination, resolveCaller: resolveAgentSignalCaller),
      eventsHandler: eventsHandler,
      missionHandler: MissionCommandHandler(
        store: coordination, flags: FeatureFlags.liveValue, team: missionTeam,
        resolveCaller: resolveAgentSignalCaller, senderLabel: senderLabel,
        personText: { [weak terminalManager] in terminalManager?.personTextTime(in: $0) },
        canPassOnAnswer: { [weak terminalManager] in terminalManager?.canPassOnAnswer(to: $0, in: $1) == true }),
      messageHandler: makeMessageHandler(
        senderLabel: senderLabel, terminalManager: terminalManager, resolveCaller: resolveAgentSignalCaller,
        resolveTarget: { resolveTabTarget(.pane($0)) }, conditionSnapshot: agentConditionSnapshot),
      profilesHandler: profilesHandler,
      projectsHandler: projectsHandler,
      worktreeHandler: worktreeHandler,
      focusHandler: focusHandler,
      sendHandler: sendHandler,
      keyHandler: keyHandler,
      readHandler: readHandler,
      createHandler: lifecycleHandler,
      closeHandler: lifecycleHandler,
      tabHandler: tabHandler,
      paneHandler: paneHandler,
      workflowHandler: workflowHandler,
      canvasHandler: makeCanvasHandler(appStore: appStore, terminalManager: terminalManager)
    )
    #if DEBUG
      router.recorder = recorder
    #endif
    return router
  }

  /// Poll `condition` until it holds or `timeout` passes. Canvas takes a
  /// request on its next render; a few seconds covers a view switch on a busy
  /// app. Returns false at once when the task is cancelled (the CLI hung up),
  /// so a cancelled wait never spins the main actor.
  @MainActor
  static func pollUntil<C: Clock<Duration>>(
    _ condition: @MainActor () -> Bool,
    timeout: Duration = .seconds(3),
    interval: Duration = .milliseconds(50),
    clock: C
  ) async -> Bool {
    let deadline = clock.now.advanced(by: timeout)
    while !condition() {
      guard clock.now < deadline else { return false }
      do {
        try await clock.sleep(for: interval)
      } catch {
        return false
      }
    }
    return true
  }

  @MainActor
  static func makeCanvasHandler(
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager
  ) -> CanvasCommandHandler {
    CanvasCommandHandler(
      snapshot: {
        let repositories = appStore.state.repositories
        let cardCount = terminalManager.activeWorktreeStates.reduce(0) { count, state in
          count + state.tabManager.tabs.count { state.hasCanvasCard($0.id) }
        }
        return CanvasCLISnapshot(
          isShowing: repositories.isShowingCanvas,
          layoutMode: CanvasLayoutStore.storedMode(),
          cardCount: cardCount,
          pendingCommandRequestID: repositories.pendingCanvasCommandRequest?.id,
          lastPerformedCommandRequestID: repositories.lastPerformedCanvasCommandRequestID
        )
      },
      perform: { operation in
        switch operation {
        case .show, .hide:
          appStore.send(.repositories(.toggleCanvas))
          return nil
        case .command(let command):
          appStore.send(.repositories(.requestCanvasCommand(command)))
          return appStore.state.repositories.pendingCanvasCommandRequest?.id
        }
      },
      waitUntil: { condition in
        await pollUntil(condition, clock: ContinuousClock())
      }
    )
  }

  @MainActor
  static func makeWorkflowRuntimeSnapshot(
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager
  ) -> WorkflowRuntimeSnapshot {
    @Shared(.userGlobalSettings) var settings
    @Shared(.agentRuntimeAvailabilityProbeResults) var probeResults
    let bundledSkills = Bundle.main.resourceURL.flatMap {
      try? ProwlSkills.bundled(resourcesURL: $0)
    }
    let installedAgents =
      probeResults.isEmpty
      ? nil
      : Set(probeResults.filter { $0.value.isAvailable }.keys.map { $0.agent.rawValue })
    return WorkflowRuntimeSnapshot(
      resolution: TargetResolutionSnapshotBuilder.makeSnapshot(
        repositoriesState: appStore.state.repositories,
        terminalManager: terminalManager
      ),
      callerPane: terminalManager.callerPane(for:),
      bundleWorkflowsURL: ProwlPaths.bundledWorkflowsURL,
      userWorkflowsURL: ProwlPaths.userWorkflowsDirectory,
      disabledWorkflowIDs: Set(settings.disabledWorkflowIDs),
      bundledSkillIDs: bundledSkills.map { Set($0.map(\.id)) },
      knownAgents: Set(DetectedAgent.allCases.map(\.rawValue)),
      installedAgents: installedAgents,
      enabledProfiles: settings.agentProfiles.filter(\.isEnabled).map { profile in
        WorkflowProfileSuggestion(
          agent: profile.runtime.agent.rawValue,
          model: profile.model,
          reasoningEffort: profile.reasoningEffort,
          executionMode: profile.executionMode.rawValue
        )
      }
    )

  }

  private static func quitHandler(for appStore: StoreOf<AppFeature>) -> () -> Void {
    { [weak appStore] in appStore?.send(.requestQuit) }
  }

  private static func makeRemoteMirrorStore(
    manager: WorktreeTerminalManager, runtime: GhosttyRuntime
  ) -> RemoteMirrorStore {
    return RemoteMirrorStore(manager: manager, runtime: runtime)
  }

  private static func makeMirrorCommandService(
    router: CLICommandRouter,
    appStore: StoreOf<AppFeature>
  ) -> MirrorCommandService {
    let service = MirrorCommandService(router: router) {
      // A remote folder cannot launch until C3 (docs-ai 084), so the picker lists none.
      ListRuntimeSnapshotBuilder.orderedWorktreeContexts(from: appStore.state.repositories)
        .filter { $0.host == nil }.map(\.listWorktree)
    }
    // A change from a paired device is visible on the Mac (docs-ai 099): a toast, and one
    // log line. The log line has no name in it, only the kind of change and the device ID.
    service.onRemoteChange = { change, device in
      ProwlLogger("RemoteMirror").info(
        "Remote setup change: \(change.logLabel), device \(device?.id.uuidString ?? "unknown")")
      appStore.send(.repositories(.showToast(.success(change.message(deviceName: device?.name)))))
    }
    return service
  }

  static func makeMissionCommandGuard(
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager,
    resolveCaller: @escaping AgentSignalCommandHandler.ResolveCaller
  ) -> MissionCommandGuard {
    func panes(of target: TabResolvedTarget) -> (pane: UUID, tab: [UUID])? {
      guard let pane = UUID(uuidString: target.paneID), let tab = UUID(uuidString: target.tabID) else { return nil }
      let tree = terminalManager.stateIfExists(for: target.worktreeID)?.trees[TerminalTabID(rawValue: tab)]
      return (pane, tree?.leaves().map(\.id) ?? [pane])
    }
    let missions = terminalManager.missions
    return MissionCommandGuard(
      resolveCaller: resolveCaller,
      tokenPane: terminalManager.paneOfMemberToken(for:),
      place: { try missions?.missionPlace(at: $0) },
      memberWithID: { try missions?.missionParty(agentID: $0) },
      missionTask: { try missions?.missionTask(id: $0) },
      questionAsker: { try missions?.missionQuestionAsker(id: $0) },
      parentChange: { try missions?.parentChange(of: $0, for: $1) },
      agentID: { terminalManager.agentRecords.agentID(surfaceID: $0) },
      hasAgent: { pane in
        // An agent can run a command before Prowl detects it.
        terminalManager.agentRecords.agentID(surfaceID: pane) != nil
          || appStore.state.repositories.activeAgents.entries.contains { $0.surfaceID == pane }
      },
      maker: { pane in
        terminalManager.activeWorktreeStates.lazy.compactMap { $0.surfaceView(for: pane) }.first?.maker
      },
      resolve: { selector in
        let resolver = makeTargetResolver(appStore: appStore, terminalManager: terminalManager)
        guard case .success(let target) = resolver.resolve(selector) else { return nil }
        return panes(of: TabResolvedTarget(from: target))
      },
      resolveClose: { selector in
        let resolver = makeTargetResolver(appStore: appStore, terminalManager: terminalManager)
        guard case .success(let resolved) = resolver.resolveLifecycleTarget(selector),
          let panes = panes(of: resolved.target)
        else { return [] }
        return resolved.resource == .tab ? panes.tab : [panes.pane]
      })
  }

  private static func makeCLISocketServer(
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager,
    workflowCoordinatorBox: WorkflowCoordinatorBox,
    workflowReservations: WorkflowPaneReservations
  ) -> (server: CLISocketServer, router: CLICommandRouter) {

    let cliRouter = makeCLICommandRouter(
      appStore: appStore,
      terminalManager: terminalManager,
      workflowCoordinatorBox: workflowCoordinatorBox,
      workflowReservations: workflowReservations
    )
    let cliServer = CLISocketServer(
      router: cliRouter,
      onStatusChanged: { CLIServiceStatusPublisher.shared.publish($0) }
    )
    let logger = ProwlLogger("CLIService")
    Task.detached(priority: .utility) { CodexTUISessionLog.prepareDirectory() }
    do {
      try cliServer.start()
      logger.info("CLI socket server started at \(ProwlSocket.defaultPath)")
    } catch {
      logger.warning("Failed to start CLI socket server: \(String(describing: error))")
    }
    return (cliServer, cliRouter)
  }

  // MARK: - Projects handler factory

  private static func makeProjectsHandler(appStore: StoreOf<AppFeature>) -> ProjectsCommandHandler {
    ProjectsCommandHandler(
      environment: ProjectsCommandHandler.Environment(
        projectRoots: {
          appStore.state.repositories.repositoryRoots.compactMap { $0.localURL?.path(percentEncoded: false) }
        },
        projectKind: { root in
          appStore.state.repositories.repositories[id: root]?.kind
        },
        isReady: {
          appStore.state.repositories.snapshotPersistencePhase.hasLoadedLiveRepositories
        },
        resolveAdd: { url in
          await RepositoriesFeature().resolveRepositoryAdd(url)
        },
        startBackgroundAdd: { requestID, entry in
          appStore.send(
            .repositories(.repositoryManagement(.addRepositoryEntriesInBackground(requestID: requestID, [entry]))))
        },
        backgroundAddOutcomes: { requestID in
          appStore.state.repositories.backgroundRepositoryAddOutcomes[requestID]
        },
        consumeBackgroundAddOutcomes: { requestID in
          appStore.send(.repositories(.repositoryManagement(.backgroundRepositoryAddOutcomesConsumed(requestID))))
        },
        worktreeID: { root in
          guard let repository = appStore.state.repositories.repositories[id: root] else { return nil }
          if let worktree = repository.terminalWorktree { return worktree.id }
          return repository.worktrees.first { $0.localURL?.path(percentEncoded: false) == root }?.id
            ?? repository.worktrees.first?.id
        },
        loadFailure: { root in
          appStore.state.repositories.loadFailuresByID[root]
        }
      )
    )
  }

  private static func makeWorktreeHandler(
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager
  ) -> WorktreeCommandHandler {
    var environment = WorktreeCommandHandler.Environment(
      isReady: {
        appStore.state.repositories.snapshotPersistencePhase.hasLoadedLiveRepositories
      },
      repositories: {
        WorktreeCommandHandler.repositoryReferences(in: appStore.state.repositories)
      },
      fetchesBeforeCreation: {
        @Shared(.settingsFile) var settingsFile
        return settingsFile.global.fetchOriginBeforeWorktreeCreation
      },
      startCreation: { requestID, request in
        appStore.send(
          .repositories(
            .worktreeCreation(
              .createWorktreeInRepository(
                repositoryID: request.repositoryID,
                nameSource: request.nameSource,
                baseRefSource: request.baseRefSource,
                fetchRemote: request.fetchRemote,
                origin: .background(requestID)
              ))))
      },
      outcome: { requestID in
        appStore.state.repositories.backgroundWorktreeCreationOutcomes[requestID]
      },
      consumeOutcome: { requestID in
        appStore.send(.repositories(.worktreeCreation(.backgroundCreationOutcomeConsumed(requestID))))
      },
      hasTab: { worktreeID in
        terminalManager.stateIfExists(for: worktreeID)?.tabManager.tabs.isEmpty == false
      }
    )
    environment.archiveReadiness = { worktreeID, repositoryID in
      let result = appStore.state.repositories.worktreeArchiveReadiness(
        worktreeID: worktreeID, repositoryID: repositoryID)
      let guardClient = MissionWorktreeGuard(
        closer: MissionCloser(tasks: terminalManager.agentDispatchStore),
        missionsEnabled: FeatureFlags.liveValue.missions)
      if result == .ready, let failure = guardClient.archiveFailure(for: worktreeID) { return .refused(failure) }
      return result
    }
    environment.archiveTerminalWork = { worktreeID in
      terminalManager.stateIfExists(for: worktreeID).map { cliTerminalWork($0.archiveCloseCheck()) } ?? .init()
    }
    environment.startArchive = { requestID, worktreeID, repositoryID in
      appStore.send(
        .repositories(
          .worktreeLifecycle(.archiveWorktreeInBackground(requestID: requestID, worktreeID, repositoryID))))
    }
    environment.archiveOutcome = { requestID in
      appStore.state.repositories.backgroundWorktreeArchiveOutcomes[requestID]
    }
    environment.consumeArchiveOutcome = { requestID in
      appStore.send(.repositories(.worktreeLifecycle(.backgroundArchiveOutcomeConsumed(requestID))))
    }
    environment.hasTerminalState = { worktreeID in
      terminalManager.stateIfExists(for: worktreeID) != nil
    }
    environment.isArchiveSaved = { worktreeID in
      RepositoryPersistenceClient.savedArchivedListContains(worktreeID)
    }
    return WorktreeCommandHandler(environment: environment)
  }

  /// A protected pane for the CLI, with the reasons in a fixed order.
  private static func cliTerminalWork(
    _ check: TerminalUnattendedCloseCheck
  ) -> WorktreeCommandHandler.ArchiveTerminalWork {
    .init(
      protectedPanes: check.protectedPanes.map(cliProtectedPane),
      unseenResultPaneIDs: check.unseenResultPanes.map(\.surfaceID.uuidString))
  }

  static func cliProtectedPane(_ pane: TerminalCloseProtectedPane) -> WorktreeProtectedPane {
    let order: [(TerminalCloseProtectionReason, WorktreeProtectedPane.Reason)] = [
      (.recentInput, .recentInput), (.agentActive, .agentActive), (.longRunningCommand, .longRunningCommand),
    ]
    return WorktreeProtectedPane(
      id: pane.surfaceID.uuidString,
      tabID: pane.tabID.rawValue.uuidString,
      reasons: order.filter { pane.reasons.contains($0.0) }.map(\.1)
    )
  }

  // MARK: - Open handler factory

  private static func makeOpenHandler(
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager
  ) -> OpenCommandHandler {
    OpenCommandHandler(
      resolver: { path in
        resolveOpenPath(path, repositories: appStore.state.repositories)
      },
      selectWorktree: { worktreeID in
        selectCLIWorktreeContext(
          worktreeID: worktreeID,
          appStore: appStore,
          terminalManager: terminalManager
        )
      },
      addAndOpen: { url in
        appStore.send(.repositories(.repositoryManagement(.openRepositories([url]))))
      },
      createTabAtPath: { worktreeID, path in
        let repositories = Array(appStore.state.repositories.repositories)
        guard
          let worktree = resolveCLITerminalWorktree(
            id: worktreeID, repositories: repositories, terminalManager: terminalManager)
        else {
          return
        }
        terminalManager.handleCommand(
          .createTabInDirectory(worktree, directory: URL(fileURLWithPath: path, isDirectory: true))
        )
      },
      resolveTarget: { selector in
        let resolver = makeTargetResolver(appStore: appStore, terminalManager: terminalManager)
        switch resolver.resolve(selector) {
        case .success(let target):
          return OpenResolvedTarget(
            worktreeID: target.worktreeID,
            worktreeName: target.worktreeName,
            worktreePath: target.worktreePath,
            worktreeRootPath: target.worktreeRootPath,
            worktreeKind: target.worktreeKind.rawValue,
            tabID: target.tabID.uuidString,
            tabTitle: target.tabTitle,
            tabCWD: target.paneCWD,
            paneID: target.paneID.uuidString,
            paneTitle: target.paneTitle,
            paneCWD: target.paneCWD
          )
        case .failure:
          return nil
        }
      },
      isRepositoriesReady: {
        appStore.state.isLaunchLayoutReady
      },
      willShowWindow: { terminalManager.commandFocus.commandShowedWindow() }
    )
  }

  // MARK: - Open path resolution

  private static func resolveOpenPath(
    _ path: String?,
    repositories: RepositoriesFeature.State
  ) -> OpenResolverResult {
    guard let path else {
      return OpenResolverResult(
        resolution: .noArgument, worktreeID: nil, worktreeName: nil,
        worktreePath: nil, rootPath: nil, worktreeKind: nil, resolvedPath: nil
      )
    }
    let normalized = URL(fileURLWithPath: path, isDirectory: true)
      .standardizedFileURL.path(percentEncoded: false)
    // Exact match: worktree working directory or repository root
    // A local path never resolves to a worktree on another host.
    for repository in repositories.repositories {
      guard let repositoryRootURL = repository.localURL else { continue }
      let kind = repository.kind.rawValue
      for worktree in repository.worktrees {
        guard let worktreeURL = worktree.localURL else { continue }
        let wtPath = worktreeURL
          .standardizedFileURL.path(percentEncoded: false)
        if wtPath == normalized {
          return OpenResolverResult(
            resolution: .exactRoot, worktreeID: worktree.id,
            worktreeName: worktree.name, worktreePath: wtPath,
            rootPath: repositoryRootURL.standardizedFileURL.path(percentEncoded: false),
            worktreeKind: kind, resolvedPath: normalized
          )
        }
      }
      if let terminalWorktree = repository.terminalWorktree, let terminalURL = terminalWorktree.localURL {
        let repoRoot = terminalURL
          .standardizedFileURL.path(percentEncoded: false)
        if repoRoot == normalized {
          return OpenResolverResult(
            resolution: .exactRoot, worktreeID: terminalWorktree.id,
            worktreeName: terminalWorktree.name, worktreePath: repoRoot,
            rootPath: repoRoot, worktreeKind: kind, resolvedPath: normalized
          )
        }
      }
    }
    // Inside-root: path is inside an existing worktree/repo root
    let normalizedSlash = normalized.hasSuffix("/") ? normalized : normalized + "/"
    // A local path never resolves to a worktree on another host.
    for repository in repositories.repositories {
      guard let repositoryRootURL = repository.localURL else { continue }
      let kind = repository.kind.rawValue
      for worktree in repository.worktrees {
        guard let worktreeURL = worktree.localURL else { continue }
        let wtPath = worktreeURL
          .standardizedFileURL.path(percentEncoded: false)
        let wtSlash = wtPath.hasSuffix("/") ? wtPath : wtPath + "/"
        if normalizedSlash.hasPrefix(wtSlash) {
          return OpenResolverResult(
            resolution: .insideRoot, worktreeID: worktree.id,
            worktreeName: worktree.name, worktreePath: wtPath,
            rootPath: repositoryRootURL.standardizedFileURL.path(percentEncoded: false),
            worktreeKind: kind, resolvedPath: normalized
          )
        }
      }
      if let terminalWorktree = repository.terminalWorktree, let terminalURL = terminalWorktree.localURL {
        let repoRoot = terminalURL
          .standardizedFileURL.path(percentEncoded: false)
        let repoSlash = repoRoot.hasSuffix("/") ? repoRoot : repoRoot + "/"
        if normalizedSlash.hasPrefix(repoSlash) {
          return OpenResolverResult(
            resolution: .insideRoot, worktreeID: terminalWorktree.id,
            worktreeName: terminalWorktree.name, worktreePath: repoRoot,
            rootPath: repoRoot, worktreeKind: kind, resolvedPath: normalized
          )
        }
      }
    }
    // New root: unknown path
    return OpenResolverResult(
      resolution: .newRoot, worktreeID: nil, worktreeName: nil,
      worktreePath: nil, rootPath: nil, worktreeKind: nil, resolvedPath: normalized
    )
  }

  static func resolveCLITabCreationTarget(
    _ value: String, worktrees: [ListRuntimeSnapshotBuilder.WorktreeContext]
  ) -> Result<TabResolvedTarget, TargetResolverError> {
    let references = WorktreePathSpelling.known(value, in: worktrees.filter { $0.host == nil }.map(\.path))
    // A name shared with a remote folder means the local worktree, which can open a tab.
    let candidates = worktrees.filter { references.contains(where: $0.matches) }
    let local = candidates.filter { $0.host == nil }
    let matches = local.isEmpty ? candidates : local
    guard let worktree = matches.first else {
      return .failure(.notFound("Worktree '\(value)' not found."))
    }
    guard matches.count == 1 else {
      return .failure(.notUnique("Worktree '\(value)' matches \(matches.count) worktrees."))
    }
    // A new tab needs only its worktree. The creation result supplies the real tab and pane IDs.
    return .success(
      TabResolvedTarget(
        worktreeID: worktree.id, worktreeName: worktree.name, worktreePath: worktree.path,
        worktreeRootPath: worktree.rootPath, worktreeKind: worktree.kind.rawValue,
        tabID: "", tabTitle: "", tabSelected: false,
        paneID: "", paneTitle: "", paneCWD: nil, paneFocused: false))
  }

  static func resolveCLITerminalWorktree(
    id: Worktree.ID,
    repositories: [Repository],
    terminalManager: WorktreeTerminalManager? = nil
  ) -> Worktree? {
    for repository in repositories {
      if let worktree = repository.worktrees[id: id] {
        return worktree
      }
      if repository.id == id, let terminalWorktree = repository.terminalWorktree {
        return terminalWorktree
      }
    }
    return nil
  }

  private static func prepareCLIProfileLaunch(
    _ request: CLIProfileLaunchRequest,
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager
  ) async -> Result<CLIProfileLaunchRequest, CLIProfileLaunchFailure> {
    let repositories = Array(appStore.state.repositories.repositories)
    guard
      let worktree = resolveCLITerminalWorktree(
        id: request.target.worktreeID,
        repositories: repositories, terminalManager: terminalManager
      )
    else {
      return .failure(.createFailed("The resolved worktree is no longer available."))
    }
    let intent =
      request.resume.map { AgentStartIntent.resume(sessionID: $0.sessionID) }
      ?? request.prompt.map(AgentStartIntent.prompt) ?? .interactive
    let plan: AgentProfileLaunchPlan
    do {
      let planned = try AgentProfileLaunchPlanner.plan(
        for: request.profile,
        intent: intent,
        homeBaseDirectory: ProwlPaths.agentProfileHomesDirectory,
        systemPromptFile: request.systemPromptFile,
        allowedCommands: request.allowedCommands
      )
      plan = request.startsMember ? planned.attachingMember() : planned
    } catch {
      return .failure(.planning(error, profile: request.profile))
    }
    let placement: AgentProfileLaunchRequest.Placement
    switch request.resource {
    case .tab:
      placement = .tab(background: request.background)
    case .pane:
      guard let anchor = UUID(uuidString: request.target.paneID),
        let direction = request.direction
      else {
        return .failure(.createFailed("The resolved split anchor is invalid."))
      }
      placement = .split(
        anchor: anchor,
        direction: direction.terminalSplitDirection,
        background: request.background
      )
    }
    let launchRequest = AgentProfileLaunchRequest(
      plan: plan,
      placement: placement,
      workingDirectoryOverride: request.path.map { URL(fileURLWithPath: $0, isDirectory: true) },
      title: request.profile.name,
      gitWorktree: request.gitWorktreePath.map { URL(fileURLWithPath: $0, isDirectory: true) }
    )
    switch await terminalManager.prepareAgentProfileLaunch(launchRequest, in: worktree) {
    case .failure(let error):
      return .failure(.creation(error, profile: request.profile))
    case .success(let preparation):
      var prepared = CLIProfileLaunchRequest(
        resource: request.resource,
        target: request.target,
        profile: request.profile,
        prompt: request.prompt,
        path: request.path,
        direction: request.direction,
        background: request.background,
        dispatchID: nil,
        preparedLaunch: preparation,
        resume: request.resume
      )
      prepared.restartedAgentID = request.restartedAgentID
      return .success(prepared)
    }
  }

  private static func launchCLIProfile(
    _ request: CLIProfileLaunchRequest,
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager
  ) -> Result<TabResolvedTarget, CLIProfileLaunchFailure> {
    let repositories = Array(appStore.state.repositories.repositories)
    guard
      let worktree = resolveCLITerminalWorktree(
        id: request.target.worktreeID,
        repositories: repositories, terminalManager: terminalManager
      ),
      var preparation = request.preparedLaunch
    else {
      return .failure(.createFailed("The prepared Agent Profile launch is no longer available."))
    }
    if let dispatchID = request.dispatchID, let prompt = request.prompt {
      do {
        let pairedPlan = try preparation.context.request.plan.attachingDispatch(
          id: dispatchID,
          userPrompt: prompt
        )
        preparation = PreparedAgentProfileLaunch(
          context: FrozenAgentProfileLaunchContext(
            request: AgentProfileLaunchRequest(
              plan: pairedPlan,
              placement: preparation.context.request.placement,
              workingDirectoryOverride: preparation.context.request.workingDirectoryOverride,
              inheritanceAnchor: preparation.context.request.inheritanceAnchor,
              title: preparation.context.request.title
            ),
            inheritedCWD: preparation.context.inheritedCWD,
            anchorSurfaceID: preparation.context.anchorSurfaceID,
            tracksFocusedAnchor: preparation.context.tracksFocusedAnchor,
            tracksInheritedCWD: preparation.context.tracksInheritedCWD
          ),
          warnings: preparation.warnings
        )
      } catch {
        return .failure(.planning(error, profile: request.profile))
      }
    }
    if let text = request.firstText {
      do {
        let plan = try preparation.context.request.plan.attachingWorkflow(prompt: text, environment: [:])
        preparation = PreparedAgentProfileLaunch(
          context: preparation.context.replacingPlan(plan), warnings: preparation.warnings)
      } catch {
        return .failure(.planning(error, profile: request.profile))
      }
    }
    let launched: LaunchedSurface
    let result = terminalManager.launchPreparedAgentProfile(
      preparation, in: worktree, resuming: request.resume?.agentID, restarting: request.restartedAgentID)
    switch result {
    case .success(let surface):
      launched = surface
    case .failure(let error):
      return .failure(.creation(error, profile: request.profile))
    }

    if !request.background {
      if case .tab = preparation.context.request.placement {
        selectCLIWorktreeContextForNewTab(
          worktreeID: request.target.worktreeID,
          appStore: appStore,
          terminalManager: terminalManager
        )
      } else {
        selectCLIWorktreeContext(
          worktreeID: request.target.worktreeID,
          appStore: appStore,
          terminalManager: terminalManager
        )
      }
      terminalManager.state(for: worktree).selectTab(launched.tabID)
    }
    let resolver = makeTargetResolver(appStore: appStore, terminalManager: terminalManager)
    switch resolver.resolve(.pane(launched.surfaceID.uuidString)) {
    case .success(let resolved):
      return .success(TabResolvedTarget(from: resolved))
    case .failure:
      let state = terminalManager.state(for: worktree)
      switch request.resource {
      case .tab:
        _ = state.closeTab(launched.tabID, confirmation: .skip)
      case .pane:
        _ = state.closeSurface(id: launched.surfaceID, confirmation: .skip)
      }
      return .failure(.createFailed("The launched Profile pane could not be resolved."))
    }
  }

  private static func createCLIPane(
    anchor: TabResolvedTarget,
    direction: CreatePaneDirection,
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager
  ) -> TabResolvedTarget? {
    guard let anchorPaneID = UUID(uuidString: anchor.paneID),
      let state = terminalManager.stateIfExists(for: anchor.worktreeID)
    else {
      return nil
    }
    let createdPaneID: UUID
    switch state.createSplit(
      of: anchorPaneID,
      direction: direction.terminalSplitDirection,
      initialInput: nil,
      additionalEnvironment: [:],
      focusing: true
    ) {
    case .success(let paneID):
      createdPaneID = paneID
    case .failure:
      return nil
    }

    // Resolve and split the explicit anchor before changing any UI focus.
    // Selection happens only after creation so mutable focus can never retarget the split.
    selectCLIWorktreeContext(
      worktreeID: anchor.worktreeID,
      appStore: appStore,
      terminalManager: terminalManager
    )
    if let tabID = state.tabId(containing: createdPaneID) {
      state.selectTab(tabID)
    }
    let resolver = makeTargetResolver(appStore: appStore, terminalManager: terminalManager)
    switch resolver.resolve(.pane(createdPaneID.uuidString)) {
    case .success(let resolved):
      return TabResolvedTarget(from: resolved)
    case .failure:
      return nil
    }
  }

  static func selectCLIWorktreeContext(
    worktreeID: Worktree.ID,
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager
  ) {
    let repositories = appStore.state.repositories
    if repositories.worktree(for: worktreeID) != nil {
      appStore.send(.repositories(.selectWorktree(worktreeID)))
    } else if let repository = repositories.repositories[id: worktreeID],
      repository.capabilities.supportsRunnableFolderActions
    {
      appStore.send(.repositories(.selectRepository(worktreeID)))
    }
    terminalManager.handleCommand(.setSelectedWorktreeID(worktreeID))
  }

  /// Context for a tab the CLI creates in the foreground. Outside Canvas the
  /// worktree is selected so the tab shows. In Canvas the new card takes focus
  /// and is revealed on its own (`CanvasView.followNewCard`); selecting the
  /// worktree would leave Canvas.
  static func selectCLIWorktreeContextForNewTab(
    worktreeID: Worktree.ID,
    appStore: StoreOf<AppFeature>,
    terminalManager: WorktreeTerminalManager
  ) {
    guard !appStore.state.repositories.isShowingCanvas else { return }
    selectCLIWorktreeContext(worktreeID: worktreeID, appStore: appStore, terminalManager: terminalManager)
  }

  private static func bringMainWindowToFront() -> Bool {
    NSApplication.shared.surfaceMainWindow()
  }

  var body: some Scene {
    Window("Prowl", id: WindowID.main) {
      GhosttyColorSchemeSyncView(
        ghostty: ghostty,
        preferredColorScheme: store.settings.appearanceMode.colorScheme
      ) {
        ContentView(store: store, terminalManager: terminalManager)
          .environment(remoteMirror)
          .environment(ghosttyShortcuts)
          .environment(commandKeyObserver)
          .environment(\.resolvedKeybindings, store.resolvedKeybindings)
          .environment(askAgentHelp)
          .sheet(
            isPresented: Binding(
              get: { askAgentHelp.isPresented },
              set: { askAgentHelp.isPresented = $0 }
            )
          ) {
            AskAgentHelpView(
              appLocale: Locale(identifier: store.settings.effectiveLanguageAtLaunch.rawValue),
              systemLocale: AskAgentHelpPrompt.systemPreferredLocale()
            ) { askAgentHelp.dismiss() }
          }
      }
      .registersMainWindowOpener()
      .registersSettingsWindowOpener()
      .onAppear {
        WindowLifecycleDiagnostics.logWithWindows("mainWindow content onAppear")
        WindowLifecycleDiagnostics.noteMainWindowAppeared()
        #if DEBUG
          CoordinationWindowExport.captureOnLaunch { [store] in
            store.state.isLaunchLayoutReady
          }
        #endif
        syncGhosttyManagedShortcuts(with: store.resolvedKeybindings)
        ghostty.setConfigSource(GhosttyConfigSource(dedicatedPath: store.settings.ghosttyConfigPath))
      }
      .onDisappear {
        WindowLifecycleDiagnostics.logWithWindows("mainWindow content onDisappear")
      }
      .onChange(of: store.resolvedKeybindings) { _, newValue in
        syncGhosttyManagedShortcuts(with: newValue)
      }
      .onChange(of: store.settings.ghosttyConfigPath) { _, newValue in
        ghostty.setConfigSource(GhosttyConfigSource(dedicatedPath: newValue))
      }
      .preferredColorScheme(store.settings.appearanceMode.colorScheme)
    }
    .environment(ghosttyShortcuts)
    .environment(commandKeyObserver)
    .commands {
      // Grouped to keep `commands` under SwiftUI's CommandsBuilder
      // tuple-arity limit when `#if DEBUG` adds the Debug menu below.
      Group {
        WorktreeCommands(store: store, terminalManager: terminalManager)
        SidebarCommands(store: store)
        TerminalCommands(
          ghosttyShortcuts: ghosttyShortcuts,
          resolvedKeybindings: store.resolvedKeybindings
        )
        WindowCommands(
          store: store,
          terminalManager: terminalManager,
          ghosttyShortcuts: ghosttyShortcuts,
          resolvedKeybindings: store.resolvedKeybindings
        )
      }
      CommandGroup(after: .textEditing) {
        Button("Command Palette") {
          store.send(.commandPalette(.togglePresented))
        }
        .modifier(
          KeyboardShortcutModifier(
            shortcut: store.resolvedKeybindings.keyboardShortcut(
              for: AppShortcuts.CommandID.commandPalette
            )
          )
        )
        .help(helpText(title: "Command Palette", commandID: AppShortcuts.CommandID.commandPalette))
      }
      UpdateCommands(
        store: store.scope(state: \.updates, action: \.updates),
        resolvedKeybindings: store.resolvedKeybindings
      )
      CommandGroup(after: .appSettings) {
        Button("Install Command Line Tool") {
          store.send(.settings(.installCLIButtonTapped(showAlert: false)))
        }
        .help("Install the prowl command line tool to /usr/local/bin")
      }
      #if DEBUG
        CommandMenu("Debug") {
          Button("Icon Catalog") {
            DebugWindowManager.shared.show()
          }
        }
      #endif
      CommandGroup(replacing: .help) {
        Button("Ask Agent About Prowl…", systemImage: "sparkles") {
          askAgentHelp.present()
        }
        .help("Copy a prompt that points your AI agent at Prowl's bundled docs")
        Divider()
        Button("Homepage", systemImage: "house") {
          if let url = URL(string: "https://prowl.onev.cat/") {
            NSWorkspace.shared.open(url)
          }
        }
        Button("Release Notes", systemImage: "note.text") {
          if let url = URL(string: "https://prowl.onev.cat/releases/") {
            NSWorkspace.shared.open(url)
          }
        }
      }
      CommandGroup(replacing: .appTermination) {
        Button("Quit Prowl") {
          store.send(.requestQuit)
        }
        .modifier(
          KeyboardShortcutModifier(
            shortcut: store.resolvedKeybindings.keyboardShortcut(
              for: AppShortcuts.CommandID.quitApplication
            )
          )
        )
        .help(helpText(title: "Quit Prowl", commandID: AppShortcuts.CommandID.quitApplication))
      }
    }
    Window("Settings", id: WindowID.settings) {
      SettingsView(store: store)
        .environment(remoteMirror)
        .environment(ghosttyShortcuts)
        .environment(commandKeyObserver)
        .environment(\.resolvedKeybindings, store.resolvedKeybindings)
        .preferredColorScheme(store.settings.appearanceMode.colorScheme)
    }
    .defaultSize(width: 840, height: 680)
    .windowToolbarStyle(.automatic)
  }

  private func syncGhosttyManagedShortcuts(with resolvedKeybindings: ResolvedKeybindingMap) {
    ghostty.applyAppKeybindArguments(
      AppShortcuts.ghosttyCLIKeybindArguments(from: resolvedKeybindings)
    )
  }

  private func helpText(title: String.LocalizationValue, commandID: String) -> String {
    let localizedTitle = String(localized: title)
    if let shortcut = store.resolvedKeybindings.display(for: commandID) {
      return "\(localizedTitle) (\(shortcut))"
    }
    return localizedTitle
  }
}
