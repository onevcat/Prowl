import ConcurrencyExtras
import DependenciesTestSupport
import Foundation
import GhosttyKit
import IdentifiedCollections
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct WorktreeTerminalManagerTests {
  @Test func prunePreservesOnlyFailedRepositorySessionsUntilRecovery() {
    let manager = makeManager()
    let failed = makeWorktree()
    let original = manager.state(for: failed)
    let otherRoot = URL(fileURLWithPath: "/tmp/removed-repo")
    let removed = Worktree(
      id: otherRoot.path, name: "removed", detail: "", workingDirectory: otherRoot, repositoryRootURL: otherRoot)
    _ = manager.state(for: removed)

    manager.prune(keeping: [], preservingRepositoryIDs: [failed.repositoryLocalURL!.path])
    #expect(manager.stateIfExists(for: failed.id) === original)
    #expect(manager.stateIfExists(for: removed.id) == nil)

    manager.prune(keeping: [failed.id])
    #expect(manager.stateIfExists(for: failed.id) === original)
    manager.prune(keeping: [])
    #expect(manager.stateIfExists(for: failed.id) == nil)
  }

  @Test func prunePreservesFailedRepositorySessionsWhenOnlyATrailingSlashDiffers() {
    // A failed repository's ID comes from its entry path, without the slash that
    // path URLs add while the directory exists.
    let manager = makeManager()
    let root = URL(fileURLWithPath: "/tmp/prowl-prune-\(UUID().uuidString)/", isDirectory: true)
    let worktree = Worktree(
      id: root.path(percentEncoded: false), name: "main", detail: "", workingDirectory: root, repositoryRootURL: root)
    let original = manager.state(for: worktree)

    manager.prune(keeping: [], preservingRepositoryIDs: [PathPolicy.trimmingTrailingSlashes(root.path)])

    #expect(manager.stateIfExists(for: worktree.id) === original)
    manager.prune(keeping: [])
  }

  @Test func profileLaunchInARemoteWorktreeIsRefusedBeforeAStateExists() async {
    let manager = makeManager()
    let worktree = RemoteRepositoryFixtures.gitRepository().worktrees[0]
    let plan = AgentProfileLaunchPlan(
      profileID: UUID(),
      profileName: "Codex",
      runtime: .codex,
      invocation: AgentInvocation(executable: "codex", arguments: []),
      commandEnvironment: [],
      placement: .tab,
      splitDirection: .right,
      surfaceEnvironment: [:],
      dedicatedHome: nil
    )
    let request = AgentProfileLaunchRequest(plan: plan, placement: .tab(background: false))
    let expected = AgentProfileLaunchError.unavailable(.remoteFolder(.profileLaunch))

    let prepared = await manager.prepareAgentProfileLaunch(request, in: worktree)
    let launched = manager.launchAgentProfile(request, in: worktree)

    #expect(prepared.failure == expected)
    #expect(launched.failure == expected)
    #expect(manager.stateIfExists(for: worktree.id) == nil)
  }

  /// A remote folder gets no plain local shell from any entry point: every tab passes the
  /// remote branch (docs-ai 084 C3b), which needs the host profile; a script never reaches a
  /// local shell (C3c).
  @Test func aRemoteWorktreeGetsNoLocalTab() {
    let manager = makeManager()
    let worktree = RemoteRepositoryFixtures.gitRepository().worktrees[0]
    let state = manager.state(for: worktree)
    state.remoteTerminalStagerForTesting = RemoteTerminalStager(
      profile: { _ in nil },
      stage: { _, _ in
        Issue.record("nothing may be staged")
        return ""
      })

    #expect(state.createTab(setupScript: "echo setup") == nil)
    #expect(state.runScript("echo run") == nil)
    #expect(state.tabManager.tabs.isEmpty)
  }

  @Test func buffersEventsUntilStreamCreated() async {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    state.onSetupScriptConsumed?()

    let stream = manager.eventStream()
    let event = await nextEvent(stream) { event in
      if case .setupScriptConsumed = event {
        return true
      }
      return false
    }

    #expect(event == .setupScriptConsumed(worktreeID: worktree.id))
  }

  @Test func emitsEventsAfterStreamCreated() async {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    let stream = manager.eventStream()
    let eventTask = Task {
      await nextEvent(stream) { event in
        if case .setupScriptConsumed = event {
          return true
        }
        return false
      }
    }

    state.onSetupScriptConsumed?()

    let event = await eventTask.value
    #expect(event == .setupScriptConsumed(worktreeID: worktree.id))
  }

  @Test func syncPreferredFontSizeNoOpForMissingState() async {
    let manager = makeManager()
    let stream = manager.eventStream()
    var iterator = stream.makeAsyncIterator()

    manager.syncPreferredFontSize(from: "/nonexistent")

    // Should not emit font event; only the notification indicator event
    let first = await iterator.next()
    #expect(first == .notificationIndicatorChanged(count: 0, dockCount: 0))
  }

  @Test func onFontSizeAdjustedCallbackIsWired() {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    #expect(state.onFontSizeAdjusted != nil)
  }

  @Test func closeTargetAvailabilityFollowsTerminalModelState() {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    #expect(state.canCloseFocusedTab == false)
    #expect(state.canCloseFocusedSurface == false)

    let tabId = state.createTab()

    #expect(tabId != nil)
    #expect(state.canCloseFocusedTab == true)
    #expect(state.canCloseFocusedSurface == true)

    if let tabId {
      state.closeTab(tabId)
    }

    #expect(state.canCloseFocusedTab == false)
    #expect(state.canCloseFocusedSurface == false)
  }

  @Test func newEmptyTabStartsColdAgentDetection() throws {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    let tabId = try #require(state.createTab())
    let surfaceId = try #require(state.focusedSurfaceId(in: tabId))

    #expect(state.agentDetectionSchedules[surfaceId] == nil)
    #expect(state.agentDetectionTasks[surfaceId] == nil)
  }

  @Test func wakingSurfaceStartsWarmAgentDetection() throws {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    let tabId = try #require(state.createTab())
    let surfaceId = try #require(state.focusedSurfaceId(in: tabId))

    state.wakeAgentDetection(forSurfaceID: surfaceId)

    let schedule = try #require(state.agentDetectionSchedules[surfaceId])
    #expect(schedule.nextInterval(now: Date()) != nil)
    #expect(state.agentDetectionTasks[surfaceId] != nil)

    state.cleanupAllAgentDetectionState()
  }

  @Test func initialInputStartsWarmAgentDetection() throws {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    let tabId = try #require(state.createTab(initialInput: "codex\n"))
    let surfaceId = try #require(state.focusedSurfaceId(in: tabId))

    let schedule = try #require(state.agentDetectionSchedules[surfaceId])
    #expect(schedule.nextInterval(now: Date()) != nil)
    #expect(state.agentDetectionTasks[surfaceId] != nil)

    state.cleanupAllAgentDetectionState()
  }

  @Test func backgroundProfileSplitInHiddenWorktreePreservesVisibleSelection() throws {
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      skipsSurfaceCreationForTesting: true
    )
    let visibleWorktree = makeWorktree(id: "/tmp/repo/visible", name: "visible")
    let hiddenWorktree = makeWorktree(id: "/tmp/repo/hidden", name: "hidden")
    let visibleState = manager.state(for: visibleWorktree)
    let hiddenState = manager.state(for: hiddenWorktree)
    defer {
      visibleState.cleanupAllAgentDetectionState()
      hiddenState.cleanupAllAgentDetectionState()
    }

    let visibleTab = try #require(visibleState.createTab())
    let visiblePane = try #require(visibleState.focusedSurfaceId(in: visibleTab))
    let hiddenTab = try #require(hiddenState.createTab())
    let hiddenAnchor = try #require(hiddenState.focusedSurfaceId(in: hiddenTab))
    manager.selectedWorktreeID = visibleWorktree.id
    let profileID = UUID()
    let plan = AgentProfileLaunchPlan(
      profileID: profileID,
      profileName: "Reviewer",
      runtime: .claude,
      invocation: AgentInvocation(executable: ":", arguments: []),
      commandEnvironment: [],
      placement: .split,
      splitDirection: .right,
      surfaceEnvironment: [:],
      dedicatedHome: nil
    )

    let launched = try manager.launchAgentProfile(
      AgentProfileLaunchRequest(
        plan: plan,
        placement: .split(anchor: hiddenAnchor, direction: .right, background: true)
      ),
      in: hiddenWorktree
    ).get()

    #expect(manager.selectedWorktreeID == visibleWorktree.id)
    #expect(visibleState.tabManager.selectedTabId == visibleTab)
    #expect(visibleState.currentFocusedSurfaceId() == visiblePane)
    #expect(hiddenState.tabManager.selectedTabId == hiddenTab)
    #expect(hiddenState.focusedSurfaceId(in: hiddenTab) == hiddenAnchor)
    #expect(launched.tabID == hiddenTab)
  }

  @Test func startupHookMaintenanceSweepsAgedCrashForwardingRecords() throws {
    let base = FileManager.default.temporaryDirectory.appending(
      path: "prowl-tests-forward-startup-\(UUID().uuidString)",
      directoryHint: .isDirectory
    )
    defer { try? FileManager.default.removeItem(at: base) }
    var oldStore: CodexForwardingRecordStore? = try CodexForwardingRecordStore(
      baseDirectory: base,
      orphanMaximumAge: 60,
      now: { Date(timeIntervalSince1970: 100) }
    )
    let oldRecord = try #require(oldStore).create(argv: ["/tmp/notifier"])
    oldStore = nil
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      forwardingRecordBaseDirectory: base
    )

    manager.startAgentHookRuntimeMaintenance()

    #expect(!FileManager.default.fileExists(atPath: oldRecord.locator.path(percentEncoded: false)))
  }

  @Test func menuSplitProfileFallsBackToATabWhenNoAnchorExists() async throws {
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      hookResourcesProvider: { nil },
      skipsSurfaceCreationForTesting: true
    )
    let worktree = makeWorktree()
    let profileID = UUID()
    let plan = AgentProfileLaunchPlan(
      profileID: profileID,
      profileName: "Codex",
      runtime: .codex,
      invocation: AgentInvocation(executable: "codex", arguments: []),
      commandEnvironment: [],
      placement: .split,
      splitDirection: .right,
      surfaceEnvironment: [:],
      dedicatedHome: nil
    )
    let stream = manager.eventStream()

    manager.handleCommand(.launchAgentProfile(worktree, plan: plan))
    let event = await nextEvent(stream) {
      switch $0 {
      case .agentProfileLaunched, .agentProfileLaunchFailed: true
      default: false
      }
    }

    #expect(event == .agentProfileLaunched(worktreeID: worktree.id, profileID: profileID))
    #expect(manager.state(for: worktree).tabManager.tabs.count == 1)
  }

  @Test func unavailableHookResourcesWarnOnceAndLaunchTheOriginalInvocation() async throws {
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      hookResourcesProvider: { nil },
      skipsSurfaceCreationForTesting: true
    )
    let worktree = makeWorktree()
    let original = AgentProfileLaunchPlan(
      profileID: UUID(),
      profileName: "Codex",
      runtime: .codex,
      invocation: AgentInvocation(executable: "codex", arguments: ["Prompt"]),
      commandEnvironment: [],
      placement: .tab,
      splitDirection: .right,
      surfaceEnvironment: [AgentProfileLaunchPlanner.promptCarrierName: "Prompt"],
      dedicatedHome: nil
    )
    let request = AgentProfileLaunchRequest(plan: original, placement: .tab(background: false))

    let preparation = try await manager.prepareAgentProfileLaunch(request, in: worktree).get()

    #expect(preparation.warnings.count == 1)
    #expect(preparation.warnings[0].code == .managedHookDegraded)
    #expect(preparation.context.request.plan.invocation == original.invocation)
    #expect(preparation.context.request.plan.hookRegistration == nil)
    let launched = try manager.launchPreparedAgentProfile(preparation, in: worktree).get()
    #expect(manager.state(for: worktree).surfaceView(for: launched.surfaceID) != nil)
    manager.state(for: worktree).cleanupAllAgentDetectionState()
  }

  @Test func degradedCodexLaunchKeepsTheDaemonOptOut() async throws {
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      codexShellEnvironmentResolver: { _, _ in
        CodexShellLaunchEnvironment(
          executableURL: URL(filePath: "/nonexistent/prowl-test/codex"), processEnvironment: ["HOME": "/tmp"])
      },
      codexVersionQuery: { _, _ in "codex-cli 0.162.1" },
      hookResourcesProvider: {
        AgentHookResources(bundledCLIPath: "/usr/bin/true", socketPath: "/tmp/prowl-test.sock")
      },
      skipsSurfaceCreationForTesting: true
    )
    let worktree = makeWorktree()
    let original = AgentProfileLaunchPlan(
      profileID: UUID(),
      profileName: "Codex",
      runtime: .codex,
      invocation: AgentInvocation(executable: "codex", arguments: ["Prompt"]),
      commandEnvironment: [],
      placement: .tab,
      splitDirection: .right,
      surfaceEnvironment: [AgentProfileLaunchPlanner.promptCarrierName: "Prompt"],
      dedicatedHome: nil
    )
    let request = AgentProfileLaunchRequest(plan: original, placement: .tab(background: false))

    let preparation = try await manager.prepareAgentProfileLaunch(request, in: worktree).get()

    #expect(preparation.warnings.map(\.code) == [.managedHookDegraded])
    #expect(preparation.context.request.plan.invocation.arguments == ["--no-daemon", "Prompt"])
    #expect(preparation.context.request.plan.hookRegistration == nil)
    #expect(preparation.context.request.plan.terminalInput.contains("'codex' '--no-daemon' "))
  }

  @Test(arguments: ["codex-cli 0.162.1", "codex-cli 0.155.0", nil], [false, true])
  func aCodexMemberStartsOnlyWithTheDaemonOptOut(version: String?, optsOutItself: Bool) async throws {
    let arguments = optsOutItself ? ["--no-daemon", "Prompt"] : ["Prompt"]
    let starts = optsOutItself || version == "codex-cli 0.162.1"
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      codexShellEnvironmentResolver: { _, _ in
        CodexShellLaunchEnvironment(
          executableURL: URL(filePath: "/nonexistent/prowl-test/codex"), processEnvironment: ["HOME": "/tmp"])
      },
      codexVersionQuery: { _, timeout in timeout > 1 ? version : nil },
      hookResourcesProvider: {
        AgentHookResources(bundledCLIPath: "/usr/bin/true", socketPath: "/tmp/prowl-test.sock")
      },
      skipsSurfaceCreationForTesting: true
    )
    let worktree = makeWorktree()
    let plan = AgentProfileLaunchPlan(
      profileID: UUID(), profileName: "Codex", runtime: .codex,
      invocation: AgentInvocation(executable: "codex", arguments: arguments), commandEnvironment: [],
      placement: .tab, splitDirection: .right,
      surfaceEnvironment: [AgentProfileLaunchPlanner.promptCarrierName: "Prompt"], dedicatedHome: nil
    )
    func prepare(_ plan: AgentProfileLaunchPlan) async -> Result<PreparedAgentProfileLaunch, AgentProfileLaunchError> {
      await manager.prepareAgentProfileLaunch(.init(plan: plan, placement: .tab(background: false)), in: worktree)
    }

    // An ordinary launch keeps its short wait and starts anyway.
    _ = try await prepare(plan).get()
    let member = await prepare(plan.attachingMember(token: "token"))
    guard starts else {
      #expect(throws: AgentProfileLaunchError.memberNeedsCodexOptOut) { try member.get() }
      return
    }
    let prepared = try member.get()
    #expect(prepared.context.request.plan.invocation.arguments == ["--no-daemon", "Prompt"])

    let launched = try manager.launchPreparedAgentProfile(prepared, in: worktree).get()
    #expect(manager.pane(memberToken: "token") == launched.surfaceID)
    #expect(manager.pane(memberToken: "other") == nil)
    manager.state(for: worktree).cleanupAllAgentDetectionState()
  }

  @Test func onlyTheAgentOfAMemberLaunchGetsTheToken() {
    let plan = AgentProfileLaunchPlan(
      profileID: UUID(), profileName: "Claude", runtime: .claude,
      invocation: AgentInvocation(executable: "claude", arguments: []), commandEnvironment: [],
      placement: .tab, splitDirection: .right, surfaceEnvironment: [:], dedicatedHome: nil
    ).attachingMember(token: "token")
    #expect(plan.isMemberLaunch)
    #expect(!plan.terminalInput.contains("token"))
    #expect(plan.terminalInput.contains("-u PROWL_LAUNCH_MEMBER"))
    #expect(plan.terminalInput.contains("PROWL_MEMBER_TOKEN=\"$PROWL_LAUNCH_MEMBER\""))
  }

  /// Review R1-002: the second attempt that sees the launch target change fails open without
  /// the managed hook, and must still keep the daemon opt-out.
  @Test func launchTargetChangeDuringPreparationKeepsTheDaemonOptOut() async throws {
    let focusChanger = FocusChanger()
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      codexShellEnvironmentResolver: { _, _ in
        CodexShellLaunchEnvironment(
          executableURL: URL(filePath: "/nonexistent/prowl-test/codex"), processEnvironment: ["HOME": "/tmp"])
      },
      codexVersionQuery: { _, _ in
        await focusChanger.change()
        return "codex-cli 0.162.1"
      },
      hookResourcesProvider: {
        AgentHookResources(bundledCLIPath: "/usr/bin/true", socketPath: "/tmp/prowl-test.sock")
      },
      skipsSurfaceCreationForTesting: true
    )
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)
    focusChanger.action = { _ = state.createTab() }
    let original = AgentProfileLaunchPlan(
      profileID: UUID(),
      profileName: "Codex",
      runtime: .codex,
      invocation: AgentInvocation(executable: "codex", arguments: ["Prompt"]),
      commandEnvironment: [],
      placement: .tab,
      splitDirection: .right,
      surfaceEnvironment: [AgentProfileLaunchPlanner.promptCarrierName: "Prompt"],
      dedicatedHome: nil
    )
    let request = AgentProfileLaunchRequest(plan: original, placement: .tab(background: false))

    let preparation = try await manager.prepareAgentProfileLaunch(request, in: worktree).get()

    #expect(focusChanger.calls == 2)
    #expect(preparation.warnings.map(\.message) == ["The launch target changed during managed hook preparation."])
    #expect(preparation.context.request.plan.hookRegistration == nil)
    #expect(preparation.context.request.plan.invocation.arguments == ["--no-daemon", "Prompt"])
  }

  @Test func promptedManagedHookLaunchBindsDispatchToTheRegistrationEpoch() throws {
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      skipsSurfaceCreationForTesting: true
    )
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)
    let base = AgentProfileLaunchPlan(
      profileID: UUID(),
      profileName: "Codex",
      runtime: .codex,
      invocation: AgentInvocation(executable: "codex", arguments: ["Prompt"]),
      commandEnvironment: [],
      placement: .tab,
      splitDirection: .right,
      surfaceEnvironment: [AgentProfileLaunchPlanner.promptCarrierName: "Prompt"],
      dedicatedHome: nil
    )
    let plan = base.applyingManagedHook(
      AgentHookPreparedInvocation(
        invocation: AgentInvocation(executable: "codex", arguments: ["-c", "notify=[]", "Prompt"]),
        argumentValues: [1: "notify=[]"]
      ),
      resources: AgentHookResources(bundledCLIPath: "/bundle/prowl", socketPath: "/tmp/prowl.sock"),
      launchCWD: worktree.localURL!,
      token: "token",
      nativeEvents: ["agent-turn-complete": .turnEnded],
      coveredEvents: [.turnEnded]
    )
    let launched = try manager.launchAgentProfile(
      AgentProfileLaunchRequest(plan: plan, placement: .tab(background: false)),
      in: worktree
    ).get()
    let registrationEpoch = try #require(manager.agentEvidenceEpochForTesting(surfaceID: launched.surfaceID))
    let dispatch = try manager.issueAgentDispatch()
    let dispatchID = dispatch.record.id
    let target = TabResolvedTarget(
      worktreeID: worktree.id,
      worktreeName: worktree.name,
      worktreePath: worktree.localURL!.path,
      worktreeRootPath: worktree.repositoryLocalURL!.path,
      worktreeKind: "git",
      tabID: launched.tabID.rawValue.uuidString,
      tabTitle: "Codex",
      tabSelected: true,
      paneID: launched.surfaceID.uuidString,
      paneTitle: "codex",
      paneCWD: worktree.localURL!.path,
      paneFocused: true
    )

    try manager.bindAgentDispatch(dispatchID: dispatchID, target: target)

    #expect(manager.agentDispatchSnapshot(dispatchID: dispatchID)?.binding?.evidenceEpoch == registrationEpoch)
    state.cleanupAllAgentDetectionState()
  }

  @Test func firstTabUsesTabSurfaceContext() throws {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    let tabId = try #require(state.createTab())
    let surfaceId = try #require(state.focusedSurfaceId(in: tabId))
    let surface = try #require(state.surfaceView(for: surfaceId))

    #expect(surface.surfaceContextForTesting == GHOSTTY_SURFACE_CONTEXT_TAB)
    #expect(surface.surface == nil)
  }

  @Test func splitTreeDoesNotRecreateSurfaceForClosedTab() throws {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    let tabId = try #require(state.createTab())
    let surfaceId = try #require(state.focusedSurfaceId(in: tabId))

    state.closeTab(tabId)
    let staleTree = state.splitTree(for: tabId)

    #expect(staleTree.isEmpty)
    #expect(state.surfaceView(for: surfaceId) == nil)
    #expect(state.surfaceView(for: tabId) == nil)
  }

  @Test func ghosttyCloseRequestDoesNotRecreateSurfaceForClosedTab() throws {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    let tabId = try #require(state.createTab())
    let surfaceId = try #require(state.focusedSurfaceId(in: tabId))
    let surface = try #require(state.surfaceView(for: surfaceId))

    surface.bridge.closeSurface(processAlive: false)
    let staleTree = state.splitTree(for: tabId)

    #expect(staleTree.isEmpty)
    #expect(state.tabManager.tabs.isEmpty)
    #expect(state.surfaceView(for: surfaceId) == nil)
    #expect(state.surfaceView(for: tabId) == nil)
  }

  @Test func closeSurfaceReturnsActualRemovalResult() throws {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    let tabId = try #require(state.createTab())
    let surfaceId = try #require(state.focusedSurfaceId(in: tabId))

    #expect(state.closeSurface(id: surfaceId, confirmation: .skip) == true)
    #expect(state.surfaceView(for: surfaceId) == nil)
    #expect(state.tabManager.tabs.isEmpty)
    #expect(state.closeSurface(id: surfaceId, confirmation: .skip) == false)
  }

  @Test func targetHandlesAreGlobalAndReassignedAfterClose() throws {
    let manager = makeManager()
    let firstWorktree = makeWorktree()
    let secondWorktree = makeWorktree(id: "/tmp/repo/wt-2", name: "wt-2")
    let firstState = manager.state(for: firstWorktree)
    let secondState = manager.state(for: secondWorktree)

    let firstTabID = try #require(firstState.createTab())
    let firstPaneID = try #require(firstState.focusedSurfaceId(in: firstTabID))
    let secondTabID = try #require(secondState.createTab())
    let secondPaneID = try #require(secondState.focusedSurfaceId(in: secondTabID))

    #expect(firstState.tabHandle(for: firstTabID) == 1)
    #expect(firstState.paneHandle(for: firstPaneID) == 2)
    #expect(secondState.tabHandle(for: secondTabID) == 3)
    #expect(secondState.paneHandle(for: secondPaneID) == 4)

    #expect(firstState.closeTab(firstTabID, confirmation: .skip))
    #expect(firstState.tabHandle(for: firstTabID) == nil)
    #expect(firstState.paneHandle(for: firstPaneID) == nil)

    let replacementTabID = try #require(firstState.createTab())
    let replacementPaneID = try #require(firstState.focusedSurfaceId(in: replacementTabID))

    #expect(firstState.tabHandle(for: replacementTabID) == 5)
    #expect(firstState.paneHandle(for: replacementPaneID) == 6)
  }

  @Test func layoutRestoreReassignsHandlesForRestoredTabIDs() throws {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)
    let tabID = try #require(state.createTab())
    let originalPaneID = try #require(state.focusedSurfaceId(in: tabID))
    let originalTabHandle = try #require(state.tabHandle(for: tabID))
    let originalPaneHandle = try #require(state.paneHandle(for: originalPaneID))
    let snapshot = try #require(state.makeLayoutSnapshotWorktree())

    #expect(state.applyLayoutSnapshot(snapshot))

    let restoredTabID = try #require(state.tabManager.tabs.first?.id)
    let restoredPaneID = try #require(state.focusedSurfaceId(in: restoredTabID))
    let restoredTabHandle = try #require(state.tabHandle(for: restoredTabID))
    let restoredPaneHandle = try #require(state.paneHandle(for: restoredPaneID))

    #expect(restoredTabID == tabID)
    #expect(restoredTabHandle > originalTabHandle)
    #expect(restoredPaneHandle > originalPaneHandle)
    #expect(state.paneHandle(for: originalPaneID) == nil)
  }

  @Test func notificationIndicatorUsesCurrentCountOnStreamStart() async {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    state.notifications = [
      WorktreeTerminalNotification(
        surfaceId: UUID(),
        title: "Unread",
        body: "body",
        isRead: false
      )
    ]
    state.onNotificationIndicatorChanged?()
    state.notifications = [
      WorktreeTerminalNotification(
        surfaceId: UUID(),
        title: "Read",
        body: "body",
        isRead: true
      )
    ]

    let stream = manager.eventStream()
    var iterator = stream.makeAsyncIterator()

    let first = await iterator.next()
    state.onSetupScriptConsumed?()
    let second = await iterator.next()

    #expect(first == .notificationIndicatorChanged(count: 0, dockCount: 0))
    #expect(second == .setupScriptConsumed(worktreeID: worktree.id))
  }

  @Test func taskStatusReflectsAnyRunningTab() {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    #expect(manager.taskStatus(for: worktree.id) == .idle)

    let tab1 = TerminalTabID()
    let tab2 = TerminalTabID()
    state.tabIsRunningById[tab1] = false
    state.tabIsRunningById[tab2] = false
    #expect(manager.taskStatus(for: worktree.id) == .idle)

    state.tabIsRunningById[tab2] = true
    #expect(manager.taskStatus(for: worktree.id) == .running)

    state.tabIsRunningById[tab1] = true
    #expect(manager.taskStatus(for: worktree.id) == .running)

    state.tabIsRunningById[tab2] = false
    #expect(manager.taskStatus(for: worktree.id) == .running)

    state.tabIsRunningById[tab1] = false
    #expect(manager.taskStatus(for: worktree.id) == .idle)
  }

  @Test func hasUnseenNotificationsReflectsUnreadEntries() {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    state.notifications = [
      makeNotification(isRead: true),
      makeNotification(isRead: true),
    ]

    #expect(manager.hasUnseenNotifications(for: worktree.id) == false)

    state.notifications.append(makeNotification(isRead: false))

    #expect(manager.hasUnseenNotifications(for: worktree.id) == true)
  }

  @Test func markAllNotificationsReadEmitsUpdatedIndicatorCount() async {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    state.notifications = [
      makeNotification(isRead: false),
      makeNotification(isRead: true),
    ]

    let stream = manager.eventStream()
    var iterator = stream.makeAsyncIterator()

    let first = await iterator.next()
    state.markAllNotificationsRead()
    let second = await iterator.next()

    #expect(first == .notificationIndicatorChanged(count: 1, dockCount: 1))
    #expect(second == .notificationIndicatorChanged(count: 0, dockCount: 0))
    #expect(state.notifications.map(\.isRead) == [true, true])
  }

  @Test func markNotificationsReadOnlyAffectsMatchingSurface() {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)
    let surfaceA = UUID()
    let surfaceB = UUID()

    state.notifications = [
      makeNotification(surfaceId: surfaceA, isRead: false),
      makeNotification(surfaceId: surfaceB, isRead: false),
      makeNotification(surfaceId: surfaceB, isRead: true),
    ]

    state.markNotificationsRead(forSurfaceID: surfaceB)

    let aNotifications = state.notifications.filter { $0.surfaceId == surfaceA }
    let bNotifications = state.notifications.filter { $0.surfaceId == surfaceB }

    #expect(aNotifications.map(\.isRead) == [false])
    #expect(bNotifications.map(\.isRead) == [true, true])
    #expect(manager.hasUnseenNotifications(for: worktree.id) == true)

    state.markNotificationsRead(forSurfaceID: surfaceA)

    #expect(manager.hasUnseenNotifications(for: worktree.id) == false)
  }

  @Test func markNotificationReadOnlyAffectsMatchingID() {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)
    let notificationA = UUID()
    let notificationB = UUID()
    let surfaceID = UUID()

    state.notifications = [
      makeNotification(id: notificationA, surfaceId: surfaceID, isRead: false),
      makeNotification(id: notificationB, surfaceId: surfaceID, isRead: false),
    ]

    state.markNotificationRead(id: notificationB)

    #expect(state.notifications.map(\.isRead) == [false, true])
    #expect(manager.hasUnseenNotifications(for: worktree.id) == true)
  }

  @Test func latestUnreadNotificationLocationChoosesNewestFocusableAcrossWorktrees() {
    let manager = makeManager()
    let worktreeA = makeWorktree(id: "/tmp/repo/wt-a", name: "wt-a")
    let worktreeB = makeWorktree(id: "/tmp/repo/wt-b", name: "wt-b")
    let stateA = manager.state(for: worktreeA)
    let stateB = manager.state(for: worktreeB)
    let tabA = stateA.createTab()!
    let tabB = stateB.createTab()!
    let surfaceA = stateA.focusedSurfaceId(in: tabA)!
    let surfaceB = stateB.focusedSurfaceId(in: tabB)!
    let notificationA = UUID()
    let notificationB = UUID()

    stateA.notifications = [
      makeNotification(
        id: notificationA,
        surfaceId: surfaceA,
        createdAt: Date(timeIntervalSince1970: 10),
        isRead: false
      )
    ]
    stateB.notifications = [
      makeNotification(
        id: notificationB,
        surfaceId: surfaceB,
        createdAt: Date(timeIntervalSince1970: 20),
        isRead: false
      )
    ]

    #expect(
      manager.latestUnreadNotificationLocation()
        == NotificationLocation(
          worktreeID: worktreeB.id,
          tabID: tabB,
          surfaceID: surfaceB,
          notificationID: notificationB
        )
    )
  }

  @Test func latestUnreadNotificationLocationSkipsClosedSurfaces() {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)
    let tabID = state.createTab()!
    let surfaceID = state.focusedSurfaceId(in: tabID)!
    let focusableNotification = UUID()

    state.notifications = [
      makeNotification(
        surfaceId: UUID(),
        createdAt: Date(timeIntervalSince1970: 20),
        isRead: false
      ),
      makeNotification(
        id: focusableNotification,
        surfaceId: surfaceID,
        createdAt: Date(timeIntervalSince1970: 10),
        isRead: false
      ),
    ]

    #expect(
      manager.latestUnreadNotificationLocation()
        == NotificationLocation(
          worktreeID: worktree.id,
          tabID: tabID,
          surfaceID: surfaceID,
          notificationID: focusableNotification
        )
    )
  }

  @Test func setNotificationsDisabledMarksAllRead() {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    state.notifications = [
      makeNotification(isRead: false),
      makeNotification(isRead: false),
    ]

    state.setNotificationsEnabled(false)

    #expect(state.notifications.map(\.isRead) == [true, true])
    #expect(manager.hasUnseenNotifications(for: worktree.id) == false)
  }

  @Test func dismissAllNotificationsClearsState() {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    state.notifications = [
      makeNotification(isRead: false),
      makeNotification(isRead: true),
    ]

    state.dismissAllNotifications()

    #expect(state.notifications.isEmpty)
    #expect(manager.hasUnseenNotifications(for: worktree.id) == false)
  }

  @Test func aTemporarySplitIsLeftOutOfTheSavedLayoutOnly() throws {
    let manager = makeManager()
    let state = manager.state(for: makeWorktree())
    let tab = try #require(state.createTab())
    let source = try #require(state.focusedSurfaceId(in: tab))
    let reviewer = try state.createSplit(of: source, direction: .right, initialInput: nil).get()
    let extra = try state.createSplit(of: reviewer, direction: .right, initialInput: nil).get()
    let other = try #require(state.createTab())
    let dedicated = try #require(state.focusedSurfaceId(in: other))

    let snapshot = try #require(state.makeLayoutSnapshotWorktree(excludingSplits: [reviewer, dedicated]))
    let children = try #require(snapshot.tabs.first?.splitRoot.children)
    #expect(children.compactMap(\.surfaceID) == [source.uuidString, extra.uuidString])
    #expect(snapshot.tabs.last?.splitRoot.surfaceID == dedicated.uuidString)
    #expect(snapshot.selectedTabID == other.rawValue.uuidString)
    #expect(state.surfaceView(for: reviewer) != nil)
  }

  @Test func makeLayoutSnapshotPersistsCustomTabTitle() throws {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)
    let tabID = try #require(state.createTab())

    state.tabManager.updateTitle(tabID, title: "npm test")
    state.tabManager.setCustomTitle(tabID, title: "Build")

    let snapshot = try #require(state.makeLayoutSnapshotWorktree())

    #expect(snapshot.tabs.first?.title == "npm test")
    #expect(snapshot.tabs.first?.customTitle == "Build")
  }

  @Test func applyLayoutSnapshotRestoresCustomTabTitle() throws {
    let tabID = UUID()
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)
    let snapshot = TerminalLayoutSnapshotPayload.SnapshotWorktree(
      worktreeID: worktree.id,
      selectedTabID: tabID.uuidString,
      tabs: [
        TerminalLayoutSnapshotPayload.SnapshotTab(
          tabID: tabID.uuidString,
          title: "npm test",
          customTitle: "Build",
          icon: nil,
          splitRoot: .leaf(surfaceID: UUID().uuidString)
        )
      ]
    )

    #expect(state.applyLayoutSnapshot(snapshot))
    let restored = try #require(state.tabManager.tabs.first)

    #expect(restored.title == "npm test")
    #expect(restored.customTitle == "Build")
    #expect(restored.displayTitle == "Build")
    #expect(restored.isTitleLocked == false)
  }

  @Test func restoreLayoutSnapshotFailClosedClearsSnapshotWhenSnapshotIsInvalid() async {
    let clearCount = LockIsolated(0)
    let worktree = makeWorktree()
    let snapshot = TerminalLayoutSnapshotPayload(
      worktrees: [
        TerminalLayoutSnapshotPayload.SnapshotWorktree(
          worktreeID: worktree.id,
          selectedTabID: nil,
          tabs: [
            TerminalLayoutSnapshotPayload.SnapshotTab(
              tabID: "not-a-uuid",
              title: nil,
              icon: nil,
              splitRoot: .leaf(surfaceID: "9B2F6D8C-44A4-42C5-8F9E-962108301901")
            )
          ]
        )
      ]
    )
    let manager = makeManager(
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: { snapshot },
        saveSnapshot: { _ in true },
        clearSnapshot: {
          clearCount.withValue { $0 += 1 }
          return true
        }
      )
    )
    let stream = manager.eventStream()

    await manager.restoreLayoutSnapshot(from: [worktree])

    let event = await nextEvent(stream) { event in
      if case .layoutRestoreFailed = event {
        return true
      }
      return false
    }

    #expect(clearCount.value == 1)
    #expect(event == .layoutRestoreFailed(message: "Saved terminal layout was invalid and has been reset"))
  }

  /// The folder of the coordinators is there, but a coordinator continues in a new tab.
  @Test(arguments: [false, true])
  func restoreLayoutSnapshotSkipsMissingWorktrees(isCoordinatorFolder: Bool) async throws {
    let clearCount = LockIsolated(0)
    let available = makeWorktree()
    let coordinators = try #require(Repository.coordinatorFolder.terminalWorktree)
    let missingID = isCoordinatorFolder ? coordinators.id : "/tmp/missing/main"
    func snapshotWorktree(_ worktreeID: String) -> TerminalLayoutSnapshotPayload.SnapshotWorktree {
      let tabID = UUID().uuidString
      return TerminalLayoutSnapshotPayload.SnapshotWorktree(
        worktreeID: worktreeID,
        selectedTabID: tabID,
        tabs: [
          TerminalLayoutSnapshotPayload.SnapshotTab(
            tabID: tabID,
            title: nil,
            icon: nil,
            splitRoot: .leaf(surfaceID: UUID().uuidString)
          )
        ]
      )
    }
    let snapshot = TerminalLayoutSnapshotPayload(
      selectedWorktreeID: missingID,
      worktrees: [snapshotWorktree(missingID), snapshotWorktree(available.id)]
    )
    let manager = makeManager(
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: { snapshot },
        saveSnapshot: { _ in true },
        clearSnapshot: {
          clearCount.withValue { $0 += 1 }
          return true
        }
      )
    )
    let stream = manager.eventStream()

    await manager.restoreLayoutSnapshot(from: isCoordinatorFolder ? [coordinators, available] : [available])

    let event = await nextEvent(stream) { event in
      switch event {
      case .layoutRestored, .layoutRestoreFailed: true
      default: false
      }
    }

    #expect(manager.stateIfExists(for: missingID) == nil)
    // The selected worktree was skipped, so the selection falls back to the default.
    #expect(event == .layoutRestored(selectedWorktreeID: nil))
    #expect(clearCount.value == 0)
    let restored = try #require(manager.stateIfExists(for: available.id))
    #expect(restored.tabManager.tabs.count == 1)
  }

  @Test func restoreLayoutSnapshotEmitsRestoredNilWhenSnapshotMissing() async {
    let manager = makeManager(
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: { nil },
        saveSnapshot: { _ in true },
        clearSnapshot: { true }
      )
    )
    let stream = manager.eventStream()

    await manager.restoreLayoutSnapshot(from: [makeWorktree()])

    let event = await nextEvent(stream) { event in
      event == .layoutRestored(selectedWorktreeID: nil)
    }

    #expect(event == .layoutRestored(selectedWorktreeID: nil))
  }

  @Test func provisionalRestoreWaitsWhenCachedListLacksASavedWorktree() async throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let listed = makeWorktree(id: directory.path(percentEncoded: false))
    let created = makeWorktree(id: "/tmp/repo/created-after-cache")
    let snapshot = TerminalLayoutSnapshotPayload(
      selectedWorktreeID: created.id,
      worktrees: [singleTabSnapshot(listed.id), singleTabSnapshot(created.id)]
    )
    let loadCount = LockIsolated(0)
    let manager = makeManager(
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: {
          loadCount.withValue { $0 += 1 }
          return snapshot
        },
        saveSnapshot: { _ in true },
        clearSnapshot: { true }
      )
    )
    let stream = manager.eventStream()

    await manager.restoreLayoutSnapshot(from: [listed], isProvisional: true)

    // Restoring now would drop the tabs of the worktree that the cache does not list.
    #expect(manager.stateIfExists(for: listed.id) == nil)

    await manager.restoreLayoutSnapshot(from: [listed, created])

    let event = await nextEvent(stream) { event in
      switch event {
      case .layoutRestored, .layoutRestoreFailed: true
      default: false
      }
    }
    #expect(event == .layoutRestored(selectedWorktreeID: created.id))
    #expect(manager.stateIfExists(for: listed.id)?.tabManager.tabs.count == 1)
    #expect(manager.stateIfExists(for: created.id)?.tabManager.tabs.count == 1)
    #expect(loadCount.value == 1)
  }

  @Test func provisionalRestoreWaitsWhenSavedDirectoryIsGone() async {
    let gone = makeWorktree(id: "/tmp/prowl-missing-\(UUID().uuidString)")
    let snapshot = TerminalLayoutSnapshotPayload(worktrees: [singleTabSnapshot(gone.id)])
    let manager = makeManager(
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: { snapshot },
        saveSnapshot: { _ in true },
        clearSnapshot: { true }
      )
    )

    await manager.restoreLayoutSnapshot(from: [gone], isProvisional: true)

    #expect(manager.stateIfExists(for: gone.id) == nil)
  }

  @Test func provisionalRestoreSettlesAndIgnoresTheFinalRequest() async throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let listed = makeWorktree(id: directory.path(percentEncoded: false))
    let snapshot = TerminalLayoutSnapshotPayload(
      selectedWorktreeID: listed.id,
      worktrees: [singleTabSnapshot(listed.id)]
    )
    let manager = makeManager(
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: { snapshot },
        saveSnapshot: { _ in true },
        clearSnapshot: { true }
      )
    )
    let stream = manager.eventStream()

    await manager.restoreLayoutSnapshot(from: [listed], isProvisional: true)

    let event = await nextEvent(stream) { event in
      switch event {
      case .layoutRestored, .layoutRestoreFailed: true
      default: false
      }
    }
    #expect(event == .layoutRestored(selectedWorktreeID: listed.id))
    let restored = try #require(manager.stateIfExists(for: listed.id))
    let tabIDs = restored.tabManager.tabs.map(\.id)
    #expect(tabIDs.count == 1)

    // The live load asks again; the restored layout must stay as it is.
    await manager.restoreLayoutSnapshot(from: [listed])

    #expect(manager.stateIfExists(for: listed.id) === restored)
    #expect(restored.tabManager.tabs.map(\.id) == tabIDs)
  }

  @Test func firstUnrestorableWorktreeIDAcceptsListedExistingDirectories() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let listed = makeWorktree(id: directory.path(percentEncoded: false))
    let payload = TerminalLayoutSnapshotPayload(worktrees: [singleTabSnapshot(listed.id)])

    #expect(WorktreeTerminalManager.firstUnrestorableWorktreeID(in: payload, availableWorktrees: [listed]) == nil)
    #expect(
      WorktreeTerminalManager.firstUnrestorableWorktreeID(in: payload, availableWorktrees: []) == listed.id)
  }

  @Test func persistLayoutSnapshotWithoutTabsClearsSnapshot() async {
    let clearCount = LockIsolated(0)
    let saveCount = LockIsolated(0)
    let manager = makeManager(
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: { nil },
        saveSnapshot: { _ in
          saveCount.withValue { $0 += 1 }
          return true
        },
        clearSnapshot: {
          clearCount.withValue { $0 += 1 }
          return true
        }
      )
    )

    await manager.persistLayoutSnapshot()

    #expect(saveCount.value == 0)
    #expect(clearCount.value == 1)
  }

  /// A remote folder's tabs are saved with their host (docs-ai 084 C5), and a selected remote
  /// folder is the payload's selection.
  @Test func aRemoteFolderIsSavedWithItsHost() async throws {
    let saved = LockIsolated<[TerminalLayoutSnapshotPayload]>([])
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: { nil },
        saveSnapshot: { payload in
          saved.withValue { $0.append(payload) }
          return true
        },
        clearSnapshot: { true }
      ),
      skipsSurfaceCreationForTesting: true
    )
    let local = makeWorktree()
    _ = try #require(manager.state(for: local).createTab())
    let remote = RemoteRepositoryFixtures.gitRepository().worktrees[0]
    let remoteState = manager.state(for: remote)
    remoteState.remoteTerminalStagerForTesting = RemoteTerminalStager(
      profile: { _ in
        HostProfile(
          id: RemoteRepositoryFixtures.hostProfileID, alias: "mini", recipe: SSHConnectionRecipe(destination: "mini"),
          connectionKey: ConnectionKey(user: "dev", hostname: "mini"))
      },
      stage: { _, launch in "/home/dev/.cache/prowl/launch/\(launch.nonce)/launch.sh" })
    _ = try #require(remoteState.createTab())
    manager.handleCommand(.setSelectedWorktreeID(remote.id))

    await manager.persistLayoutSnapshot()

    let payload = try #require(saved.value.last)
    #expect(Set(payload.worktrees.map(\.worktreeID)) == [local.id, remote.id])
    #expect(payload.selectedWorktreeID == remote.id)
    #expect(payload.isValid)
    let remoteLeaf = try #require(payload.worktrees.first { $0.worktreeID == remote.id }?.tabs.first?.splitRoot)
    #expect(remoteLeaf.remote?.hostProfileID == RemoteRepositoryFixtures.hostProfileID.uuidString.lowercased())
    #expect(remoteLeaf.cwdPath == nil)
    let localLeaf = try #require(payload.worktrees.first { $0.worktreeID == local.id }?.tabs.first?.splitRoot)
    #expect(localLeaf.remote == nil)
  }

  /// A remote folder's saved layout waits until its terminals open (docs-ai 084 C5): a folder
  /// that does not load (its host is unreachable) or cannot restore yet never drops the local
  /// layout, and its saved layout stays in the next save.
  @Test(.timeLimit(.minutes(1))) func aRemoteFolderThatCannotRestoreIsSkipped() async throws {
    let local = makeWorktree()
    let remote = RemoteRepositoryFixtures.gitRepository().worktrees[0]
    let missing = RemoteRepositoryFixtures.gitRepository(path: "/home/dev/gone").worktrees[0]
    func snapshot(_ worktree: Worktree, remote: Bool) -> TerminalLayoutSnapshotPayload.SnapshotWorktree {
      let tabID = UUID().uuidString
      return .init(
        worktreeID: worktree.id, selectedTabID: tabID,
        tabs: [
          .init(
            tabID: tabID, title: nil, customTitle: nil, icon: nil,
            splitRoot: .leaf(
              surfaceID: UUID().uuidString,
              remote: remote
                ? .init(hostProfileID: RemoteRepositoryFixtures.hostProfileID.uuidString, cwdPath: nil) : nil))
        ])
    }
    let payload = TerminalLayoutSnapshotPayload(
      selectedWorktreeID: local.id,
      worktrees: [snapshot(local, remote: false), snapshot(remote, remote: true), snapshot(missing, remote: true)])
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: { payload }, saveSnapshot: { _ in true }, clearSnapshot: { true }),
      skipsSurfaceCreationForTesting: true
    )
    manager.state(for: remote).remoteTerminalStagerForTesting = RemoteTerminalStager(
      profile: { _ in nil }, stage: { _, _ in "" })
    let stream = manager.eventStream()

    await manager.restoreLayoutSnapshot(from: [local, remote])

    let event = await nextEvent(stream) { if case .layoutRestored = $0 { true } else { false } }
    #expect(event == .layoutRestored(selectedWorktreeID: local.id))
    #expect(manager.state(for: local).tabManager.tabs.count == 1)
    #expect(manager.state(for: remote).tabManager.tabs.isEmpty)
    #expect(manager.state(for: remote).pendingLayoutSnapshot == payload.worktrees[1])
    // Opening it fails without its host profile; its layout is still kept.
    manager.state(for: remote).ensureInitialTab(focusing: false)
    #expect(manager.state(for: remote).pendingLayoutSnapshot == nil)
    let saved = LockIsolated<TerminalLayoutSnapshotPayload?>(nil)
    let saving = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: { payload },
        saveSnapshot: {
          saved.setValue($0)
          return true
        }, clearSnapshot: { true }),
      skipsSurfaceCreationForTesting: true)
    await saving.restoreLayoutSnapshot(from: [local])
    await saving.persistLayoutSnapshot()
    #expect(saved.value.map { Set($0.worktrees.map(\.worktreeID)) } == [local.id, remote.id, missing.id])
  }

  private static let remoteProfile = HostProfile(
    id: RemoteRepositoryFixtures.hostProfileID, alias: "mini", recipe: SSHConnectionRecipe(destination: "mini"),
    connectionKey: ConnectionKey(user: "dev", hostname: "mini"))

  private func remoteLayout(
    _ worktree: Worktree, cwd: String, repositoryID: String? = nil
  ) -> TerminalLayoutSnapshotPayload.SnapshotWorktree {
    let tabID = UUID().uuidString
    return .init(
      worktreeID: worktree.id, selectedTabID: tabID,
      tabs: [
        .init(
          tabID: tabID, title: "app 1", customTitle: nil, icon: nil,
          splitRoot: .leaf(
            surfaceID: UUID().uuidString,
            remote: .init(hostProfileID: RemoteRepositoryFixtures.hostProfileID.uuidString, cwdPath: cwd)))
      ],
      repositoryID: repositoryID)
  }

  /// A restored remote layout whose panes still stage is saved as it was, not as its
  /// unstarted tabs, and its directories on the host stay (docs-ai 084 C5).
  @Test(.timeLimit(.minutes(1))) func aRemoteLayoutStagingAtQuitIsSavedAsItWas() async throws {
    let remote = RemoteRepositoryFixtures.gitRepository().worktrees[0]
    let layout = remoteLayout(remote, cwd: "/home/dev/app/api")
    let saved = LockIsolated<TerminalLayoutSnapshotPayload?>(nil)
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: { TerminalLayoutSnapshotPayload(worktrees: [layout]) },
        saveSnapshot: {
          saved.setValue($0)
          return true
        }, clearSnapshot: { true }),
      skipsSurfaceCreationForTesting: true)
    let (gate, _) = AsyncStream<Void>.makeStream()
    let state = manager.state(for: remote)
    state.remoteTerminalStagerForTesting = RemoteTerminalStager(
      profile: { _ in Self.remoteProfile },
      stage: { _, _ in
        for await _ in gate {}
        return ""
      })
    await manager.restoreLayoutSnapshot(from: [remote])
    state.ensureInitialTab(focusing: false)
    #expect(state.tabManager.tabs.count == 1)

    await manager.persistLayoutSnapshot()

    #expect(saved.value?.worktrees == [layout])
  }

  /// A remote pane that starts replaces the folder's saved layout, also for the folder's next
  /// empty open (docs-ai 084 C5).
  @Test(.timeLimit(.minutes(1))) func aStartedRemotePaneReplacesTheSavedLayout() async throws {
    let remote = RemoteRepositoryFixtures.gitRepository().worktrees[0]
    let layout = remoteLayout(remote, cwd: "/home/dev/app")
    let saved = LockIsolated<TerminalLayoutSnapshotPayload?>(nil)
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: { TerminalLayoutSnapshotPayload(worktrees: [layout]) },
        saveSnapshot: {
          saved.setValue($0)
          return true
        }, clearSnapshot: { true }),
      skipsSurfaceCreationForTesting: true)
    let state = manager.state(for: remote)
    state.remoteTerminalStagerForTesting = RemoteTerminalStager(
      profile: { _ in Self.remoteProfile },
      stage: { _, launch in "/home/dev/.cache/prowl/launch/\(launch.nonce)/launch.sh" })
    await manager.restoreLayoutSnapshot(from: [remote])

    let tabID = try #require(state.createTab())
    let surface = try #require(state.trees[tabID]?.root?.leftmostLeaf())
    await waitUntil { surface.surfaceCreationArmed }

    #expect(state.pendingLayoutSnapshot == nil)
    await manager.persistLayoutSnapshot()
    #expect(saved.value?.worktrees.first?.tabs.map(\.tabID) == [tabID.rawValue.uuidString])
  }

  /// A remote folder that never loaded and that the user removes from its failed row loses
  /// its saved layout; another one that never loaded keeps it (docs-ai 084 C5).
  @Test func aRemovedUnloadedRemoteFolderDropsItsSavedLayout() async throws {
    let gone = RemoteRepositoryFixtures.gitRepository(path: "/home/dev/gone").worktrees[0]
    let later = RemoteRepositoryFixtures.gitRepository(path: "/home/dev/later").worktrees[0]
    let payload = TerminalLayoutSnapshotPayload(
      worktrees: [remoteLayout(gone, cwd: "/home/dev/gone"), remoteLayout(later, cwd: "/home/dev/later")])
    let saved = LockIsolated<TerminalLayoutSnapshotPayload?>(nil)
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: { payload },
        saveSnapshot: {
          saved.setValue($0)
          return true
        }, clearSnapshot: { true }),
      skipsSurfaceCreationForTesting: true)
    await manager.restoreLayoutSnapshot(from: [])

    manager.handleCommand(.discardSavedLayout(repositoryID: gone.id))
    await manager.persistLayoutSnapshot()

    #expect(saved.value?.worktrees.map(\.worktreeID) == [later.id])
  }

  /// Removing a remote git repository that never loaded also drops the saved layouts of its
  /// linked worktrees, found by the repository each layout names (docs-ai 084 C5).
  @Test func aRemovedUnloadedRepositoryDropsItsLinkedWorktreeLayouts() async throws {
    let repository = RemoteRepositoryFixtures.gitRepository(path: "/home/dev/app")
    let main = repository.worktrees[0]
    let linkedID = RepositoryLocation.remote(
      hostProfileID: RemoteRepositoryFixtures.hostProfileID, path: "/home/dev/.prowl/repos/app/feature"
    ).id
    let other = RemoteRepositoryFixtures.gitRepository(path: "/home/dev/other").worktrees[0]
    let linked = TerminalLayoutSnapshotPayload.SnapshotWorktree(
      worktreeID: linkedID, selectedTabID: nil,
      tabs: remoteLayout(main, cwd: "/home/dev/.prowl/repos/app/feature").tabs, repositoryID: repository.id)
    let payload = TerminalLayoutSnapshotPayload(
      worktrees: [
        remoteLayout(main, cwd: "/home/dev/app", repositoryID: repository.id), linked,
        remoteLayout(other, cwd: "/home/dev/other", repositoryID: other.repositoryLocation.id),
      ])
    let saved = LockIsolated<TerminalLayoutSnapshotPayload?>(nil)
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: { payload },
        saveSnapshot: {
          saved.setValue($0)
          return true
        }, clearSnapshot: { true }),
      skipsSurfaceCreationForTesting: true)
    await manager.restoreLayoutSnapshot(from: [])

    manager.handleCommand(.discardSavedLayout(repositoryID: repository.id))
    await manager.persistLayoutSnapshot()

    #expect(saved.value?.worktrees.map(\.worktreeID) == [other.id])
  }

  /// A remote worktree's saved layout names its repository; a local one names none.
  @Test func aRemoteLayoutNamesItsRepository() {
    let repository = RemoteRepositoryFixtures.gitRepository(path: "/home/dev/app")
    let state = WorktreeTerminalState(
      runtime: GhosttyRuntime(), worktree: repository.worktrees[0], skipsSurfaceCreationForTesting: true)
    state.remoteTerminalStagerForTesting = RemoteTerminalStager(
      profile: { _ in Self.remoteProfile }, stage: { _, _ in "" })
    _ = state.createTab()
    let local = WorktreeTerminalState(
      runtime: GhosttyRuntime(), worktree: makeWorktree(), skipsSurfaceCreationForTesting: true)
    _ = local.createTab()

    #expect(state.makeLayoutSnapshotWorktree()?.repositoryID == repository.id)
    #expect(local.makeLayoutSnapshotWorktree()?.repositoryID == nil)
  }

  /// A removed remote folder's saved layout goes with it; one that never loaded stays
  /// (docs-ai 084 C5).
  @Test func aRemovedRemoteFolderDropsItsSavedLayout() async throws {
    let local = makeWorktree()
    let remote = RemoteRepositoryFixtures.gitRepository().worktrees[0]
    let unloaded = RemoteRepositoryFixtures.gitRepository(path: "/home/dev/later").worktrees[0]
    let payload = TerminalLayoutSnapshotPayload(
      worktrees: [remoteLayout(remote, cwd: "/home/dev/app"), remoteLayout(unloaded, cwd: "/home/dev/later")])
    let saved = LockIsolated<TerminalLayoutSnapshotPayload?>(nil)
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      layoutPersistence: TerminalLayoutPersistenceClient(
        loadSnapshot: { payload },
        saveSnapshot: {
          saved.setValue($0)
          return true
        }, clearSnapshot: { true }),
      skipsSurfaceCreationForTesting: true)
    await manager.restoreLayoutSnapshot(from: [local, remote])

    manager.prune(keeping: [local.id])
    await manager.persistLayoutSnapshot()

    #expect(saved.value?.worktrees.map(\.worktreeID) == [unloaded.id])
  }

  private func singleTabSnapshot(_ worktreeID: Worktree.ID) -> TerminalLayoutSnapshotPayload.SnapshotWorktree {
    let tabID = UUID().uuidString
    return TerminalLayoutSnapshotPayload.SnapshotWorktree(
      worktreeID: worktreeID,
      selectedTabID: tabID,
      tabs: [
        TerminalLayoutSnapshotPayload.SnapshotTab(
          tabID: tabID,
          title: nil,
          icon: nil,
          splitRoot: .leaf(surfaceID: UUID().uuidString)
        )
      ]
    )
  }

  // The model tests need pane IDs and bridge state. A native surface also
  // starts a login shell that can outlive the test host.
  private func makeManager(
    layoutPersistence: TerminalLayoutPersistenceClient = .liveValue
  ) -> WorktreeTerminalManager {
    WorktreeTerminalManager(
      runtime: GhosttyRuntime(), layoutPersistence: layoutPersistence, skipsSurfaceCreationForTesting: true)
  }

  private func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(
      path: "prowl-restore-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  private func makeWorktree(
    id: Worktree.ID = "/tmp/repo/wt-1",
    name: String = "wt-1"
  ) -> Worktree {
    Worktree(
      id: id,
      name: name,
      detail: "detail",
      workingDirectory: URL(fileURLWithPath: id),
      repositoryRootURL: URL(fileURLWithPath: "/tmp/repo")
    )
  }

  @Test func busyAgentFoldsIntoTaskStatusAndEmits() throws {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    let tabId = try #require(state.createTab())
    let surfaceId = try #require(state.focusedSurfaceId(in: tabId))

    #expect(state.taskStatus == .idle)

    var emissions: [WorktreeTaskStatus] = []
    state.onTaskStatusChanged = { emissions.append($0) }

    // A working agent on the tab makes the worktree run, with one emission.
    state.surfaceAgentStates[surfaceId] = PaneAgentState(detectedAgent: .claude, state: .working)
    state.updateTabAgentBusyState(for: tabId)
    #expect(state.taskStatus == .running)
    #expect(emissions == [.running])

    // Idempotent while it stays busy — no duplicate emission.
    state.updateTabAgentBusyState(for: tabId)
    #expect(emissions == [.running])

    // Returning to idle clears the indicator and emits once more.
    state.surfaceAgentStates[surfaceId] = PaneAgentState(detectedAgent: .claude, state: .idle)
    state.updateTabAgentBusyState(for: tabId)
    #expect(state.taskStatus == .idle)
    #expect(emissions == [.running, .idle])

    state.cleanupAllAgentDetectionState()
  }

  @Test func tabTeardownClearsAgentBusyTaskStatus() throws {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    let tabId = try #require(state.createTab())
    let surfaceId = try #require(state.focusedSurfaceId(in: tabId))

    state.surfaceAgentStates[surfaceId] = PaneAgentState(detectedAgent: .claude, state: .working)
    state.updateTabAgentBusyState(for: tabId)
    #expect(state.taskStatus == .running)

    state.closeAllSurfaces()
    #expect(state.tabAgentBusyById.isEmpty)
    #expect(state.taskStatus == .idle)
  }

  @MainActor
  @Test func blockedAgentIsTrackedSeparatelyFromBusy() throws {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    let tabId = try #require(state.createTab())
    let surfaceId = try #require(state.focusedSurfaceId(in: tabId))

    // Working: busy, but nothing is waiting on the user.
    state.surfaceAgentStates[surfaceId] = PaneAgentState(detectedAgent: .claude, state: .working)
    state.updateTabAgentBusyState(for: tabId)
    #expect(state.taskStatus == .running)
    #expect(state.hasBlockedAgent == false)

    // working → blocked leaves the busy aggregate unchanged, so the blocked
    // flag is the only thing that can tell the sidebar to stop spinning.
    state.surfaceAgentStates[surfaceId] = PaneAgentState(detectedAgent: .claude, state: .blocked)
    state.updateTabAgentBusyState(for: tabId)
    #expect(state.taskStatus == .running)
    #expect(state.hasBlockedAgent)
    #expect(manager.hasBlockedAgent(for: worktree.id))

    // Answered: back to working, attention affordance clears.
    state.surfaceAgentStates[surfaceId] = PaneAgentState(detectedAgent: .claude, state: .working)
    state.updateTabAgentBusyState(for: tabId)
    #expect(state.hasBlockedAgent == false)

    state.closeAllSurfaces()
    #expect(state.tabAgentBlockedById.isEmpty)
    #expect(state.hasBlockedAgent == false)
  }

  @MainActor
  @Test func blockedFlagIgnoresPanesWithoutADetectedAgent() throws {
    let manager = makeManager()
    let worktree = makeWorktree()
    let state = manager.state(for: worktree)

    let tabId = try #require(state.createTab())
    let surfaceId = try #require(state.focusedSurfaceId(in: tabId))

    // A bare shell can carry a stale raw state; without a detected agent it
    // must not light up the sidebar.
    state.surfaceAgentStates[surfaceId] = PaneAgentState(detectedAgent: nil, state: .blocked)
    state.updateTabAgentBusyState(for: tabId)
    #expect(state.hasBlockedAgent == false)
    #expect(state.taskStatus == .idle)
  }

  private func nextEvent(
    _ stream: AsyncStream<TerminalClient.Event>,
    matching predicate: (TerminalClient.Event) -> Bool
  ) async -> TerminalClient.Event? {
    for await event in stream where predicate(event) {
      return event
    }
    return nil
  }

  private func makeNotification(
    id: UUID = UUID(),
    surfaceId: UUID = UUID(),
    createdAt: Date = .distantPast,
    isRead: Bool
  ) -> WorktreeTerminalNotification {
    WorktreeTerminalNotification(
      id: id,
      surfaceId: surfaceId,
      title: "Title",
      body: "Body",
      createdAt: createdAt,
      isRead: isRead
    )
  }

}

/// Moves terminal focus from inside an asynchronous preparation probe.
@MainActor
private final class FocusChanger {
  var action: () -> Void = {}
  private(set) var calls = 0

  func change() {
    calls += 1
    action()
  }
}

extension Result {
  fileprivate var failure: Failure? {
    guard case .failure(let error) = self else { return nil }
    return error
  }
}
