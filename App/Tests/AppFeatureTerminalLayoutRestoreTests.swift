import Clocks
import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import IdentifiedCollections
import ProwlCLIShared
import SwiftUI
import Testing

@testable import Prowl

// `repositoriesChanged` kicks off workflow history maintenance, which reads the
// date dependency. Isolate history per test so recovery cannot interrupt another test's runs.
@Suite(
  .dependency(\.continuousClock, ImmediateClock()),
  .dependency(\.date.now, Date(timeIntervalSince1970: 1_700_000_000)),
  .dependencies {
    $0[WorkflowHistoryStorageKey.self] = WorkflowHistoryStorage(
      baseURL: FileManager.default.temporaryDirectory.appending(path: "workflow-history-\(UUID().uuidString)"))
  }
)
@MainActor
struct AppFeatureTerminalLayoutRestoreTests {
  /// A save before the launch restore settles has no tabs to write, so it would delete the
  /// layout that the next launch must restore.
  @Test func theLayoutIsNotSavedBeforeTheLaunchRestoreSettles() {
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = true
    var state = AppFeature.State(settings: settings)
    #expect(!state.savesTerminalLayout)
    state.isRestoringLaunchLayout = true
    state.launchRestoreMode = .lastFocusedWorktree
    #expect(!state.savesTerminalLayout)
    state.isRestoringLaunchLayout = false
    #expect(state.savesTerminalLayout)
    state.suppressLayoutSaveUntilRelaunch = true
    #expect(!state.savesTerminalLayout)
    state.suppressLayoutSaveUntilRelaunch = false
    state.settings.restoreTerminalLayoutOnLaunch = false
    #expect(!state.savesTerminalLayout)
  }

  @Test(.dependencies) func repositoriesChangedRestoresLayoutOnceWhenEnabled() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.snapshotPersistencePhase = .active
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = true
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState, settings: settings)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.worktreeInfoWatcher.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.repositories(.delegate(.repositoriesChanged([repository])))) {
      $0.launchRestoreMode = .lastFocusedWorktree
      $0.repositories.selection = nil
    }
    await store.finish()

    #expect(
      sentCommands.value.contains(
        .restoreLayoutSnapshot(worktrees: [worktree])
      )
    )
  }

  @Test(.dependencies) func repositoriesChangedDuringRestoringPhaseSendsProvisionalRestore() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.snapshotPersistencePhase = .restoring
    repositoriesState.selection = .worktree(worktree.id)
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = true
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState, settings: settings)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.worktreeInfoWatcher.send = { _ in }
    }
    store.exhaustivity = .off

    // The cached repository list restores at once instead of waiting for the live load.
    await store.send(.repositories(.delegate(.repositoriesChanged([repository])))) {
      $0.repositories.selection = nil
    }
    await store.finish()

    #expect(
      sentCommands.value.contains(
        .restoreLayoutSnapshot(worktrees: [worktree], isProvisional: true)
      )
    )
    // The terminal can decline a provisional restore, so the live load must still be able to restore.
    #expect(store.state.launchRestoreMode == .restoreLayout)
  }

  @Test(.dependencies) func liveLoadRestoresWhenProvisionalRestoreDidNotSettle() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.snapshotPersistencePhase = .restoring
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = true
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState, settings: settings)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.worktreeInfoWatcher.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.repositories(.delegate(.repositoriesChanged([repository]))))
    await store.finish()
    await store.send(liveLoad(of: repository))
    await store.finish()
    await store.skipReceivedActions()
    #expect(store.state.launchRestoreMode == .lastFocusedWorktree)

    let restores = sentCommands.value.filter {
      if case .restoreLayoutSnapshot = $0 { return true }
      return false
    }
    #expect(
      restores == [
        .restoreLayoutSnapshot(worktrees: [worktree], isProvisional: true),
        .restoreLayoutSnapshot(worktrees: [worktree], isProvisional: false),
      ])
  }

  @Test(.dependencies) func settledProvisionalRestoreIsNotRequestedAgainByLiveLoad() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.snapshotPersistencePhase = .restoring
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = true
    var appState = AppFeature.State(repositories: repositoriesState, settings: settings)
    appState.isRestoringLaunchLayout = true
    appState.repositories.isLaunchLayoutRestorePending = true
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])

    let store = TestStore(initialState: appState) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.worktreeInfoWatcher.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.repositories(.delegate(.repositoriesChanged([repository]))))
    await store.send(.terminalEvent(.layoutRestored(selectedWorktreeID: worktree.id))) {
      $0.isRestoringLaunchLayout = false
      $0.repositories.isLaunchLayoutRestorePending = false
      $0.launchRestoreMode = .lastFocusedWorktree
    }
    await store.receive(\.repositories.selectWorktree)
    await store.finish()
    sentCommands.withValue { $0.removeAll() }

    await store.send(liveLoad(of: repository))
    await store.finish()
    await store.skipReceivedActions()

    #expect(
      sentCommands.value.contains {
        if case .restoreLayoutSnapshot = $0 { return true }
        return false
      } == false
    )
    #expect(store.state.repositories.selection == .worktree(worktree.id))
  }

  /// A command that opens a pane waits for `isLaunchLayoutReady`, so each launch must reach it.
  @Test(
    .dependencies,
    arguments: [
      TerminalClient.Event.layoutRestored(selectedWorktreeID: nil), .layoutRestoreFailed(message: "reset"),
    ])
  func theLayoutIsReadyAfterEachResultOfTheRestore(event: TerminalClient.Event) async {
    var appState = AppFeature.State()
    appState.repositories.isInitialLoadComplete = true
    appState.isRestoringLaunchLayout = true
    let store = TestStore(initialState: appState) {
      AppFeature()
    }
    store.exhaustivity = .off
    #expect(!store.state.isLaunchLayoutReady)

    await store.send(.terminalEvent(event))
    #expect(store.state.isLaunchLayoutReady)
  }

  @Test(.dependencies, arguments: [LaunchRestoreMode.lastFocusedWorktree, .cliOpenPath("/tmp/repo")])
  func theLayoutIsReadyWithTheRepositoriesWhenNothingIsRestored(mode: LaunchRestoreMode) async {
    var appState = AppFeature.State()
    appState.launchRestoreMode = mode
    let store = launchStore(appState, commands: LockIsolated([]))

    await store.send(.appLaunched)
    #expect(!store.state.isLaunchLayoutReady)
    await store.send(loadedNoRepositories)
    #expect(store.state.isLaunchLayoutReady)
    await store.skipInFlightEffects(strict: false)
  }

  /// An empty list equals the initial state, but the first live load must still start the restore.
  @Test(.dependencies) func aLaunchWithoutRepositoriesStartsTheRestore() async {
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = true
    let commands = LockIsolated<[TerminalClient.Command]>([])
    let store = launchStore(AppFeature.State(settings: settings), commands: commands)

    await store.send(.appLaunched)
    await store.send(loadedNoRepositories)
    await store.skipReceivedActions(strict: false)
    await store.skipInFlightEffects(strict: false)
    #expect(commands.value.contains(.restoreLayoutSnapshot(worktrees: [])))
  }

  @Test(.dependencies) func layoutRestoreFailedEndsLaunchRestore() async {
    var appState = AppFeature.State()
    appState.isRestoringLaunchLayout = true
    appState.repositories.isLaunchLayoutRestorePending = true
    let store = TestStore(initialState: appState) {
      AppFeature()
    }
    store.exhaustivity = .off

    await store.send(.terminalEvent(.layoutRestoreFailed(message: "reset"))) {
      $0.isRestoringLaunchLayout = false
      $0.repositories.isLaunchLayoutRestorePending = false
    }
  }

  @Test(.dependencies) func repositoriesChangedRestoresLayoutWhenSomeRepositoriesFailed() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.snapshotPersistencePhase = .withheld
    repositoriesState.loadFailuresByID = ["/tmp/missing": "boom"]
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = true
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState, settings: settings)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.worktreeInfoWatcher.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.repositories(.delegate(.repositoriesChanged([repository])))) {
      $0.launchRestoreMode = .lastFocusedWorktree
      $0.repositories.selection = nil
    }
    await store.finish()

    #expect(
      sentCommands.value.contains(
        .restoreLayoutSnapshot(worktrees: [worktree])
      )
    )
  }

  @Test(.dependencies) func repositoriesChangedSkipsRestoreWhenDisabled() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.snapshotPersistencePhase = .active
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = false
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState, settings: settings)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.worktreeInfoWatcher.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.repositories(.delegate(.repositoriesChanged([repository]))))
    await store.finish()

    #expect(
      sentCommands.value.contains {
        if case .restoreLayoutSnapshot = $0 {
          return true
        }
        return false
      } == false
    )
  }

  @Test(.dependencies) func restoreOnlyTriggersOnce() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.snapshotPersistencePhase = .active
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = true
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState, settings: settings)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.worktreeInfoWatcher.send = { _ in }
    }
    store.exhaustivity = .off

    // First repositoriesChanged triggers restore and flips mode
    await store.send(.repositories(.delegate(.repositoriesChanged([repository])))) {
      $0.launchRestoreMode = .lastFocusedWorktree
      $0.repositories.selection = nil
    }
    await store.finish()

    sentCommands.withValue { $0.removeAll() }

    // Second repositoriesChanged should NOT trigger restore
    await store.send(.repositories(.delegate(.repositoriesChanged([repository]))))
    await store.finish()

    #expect(
      sentCommands.value.contains {
        if case .restoreLayoutSnapshot = $0 {
          return true
        }
        return false
      } == false
    )
  }

  @Test(.dependencies) func repositoriesChangedSkipsLayoutRestoreForCliOpenMode() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.snapshotPersistencePhase = .active
    var appState = AppFeature.State(repositories: repositoriesState, settings: SettingsFeature.State())
    appState.launchRestoreMode = .cliOpenPath(worktree.localURL!.path(percentEncoded: false))
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])

    let store = TestStore(initialState: appState) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.worktreeInfoWatcher.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.repositories(.delegate(.repositoriesChanged([repository]))))
    await store.finish()

    #expect(
      sentCommands.value.contains {
        if case .restoreLayoutSnapshot = $0 {
          return true
        }
        return false
      } == false
    )
  }

  @Test(.dependencies) func layoutRestoredEventSelectsWorktree() async {
    let store = TestStore(initialState: AppFeature.State()) {
      AppFeature()
    }
    store.exhaustivity = .off

    await store.send(.terminalEvent(.layoutRestored(selectedWorktreeID: "/tmp/repo/wt-1")))
    await store.receive(\.repositories.selectWorktree)
  }

  @Test(.dependencies) func layoutRestoredEventSelectsRepositoryForPlainFolder() async {
    let plainRepo = makePlainRepository()
    let repositoriesState = RepositoriesFeature.State(repositories: [plainRepo])
    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState)
    ) {
      AppFeature()
    }
    store.exhaustivity = .off

    await store.send(.terminalEvent(.layoutRestored(selectedWorktreeID: plainRepo.id)))
    await store.receive(\.repositories.selectRepository)
  }

  @Test(.dependencies) func layoutRestoreFailedEventShowsWarningToast() async {
    let store = TestStore(initialState: AppFeature.State()) {
      AppFeature()
    }
    store.exhaustivity = .off

    await store.send(
      .terminalEvent(.layoutRestoreFailed(message: "Saved terminal layout was invalid and has been reset"))
    )
    await store.receive(\.repositories.showToast) {
      $0.repositories.statusToast = .warning("Saved terminal layout was invalid and has been reset")
    }
  }

  @Test(.dependencies) func repositoriesChangedAppliesDefaultShelfWhenNotRestoringLayout() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.selection = .worktree(worktree.id)
    setDefaultViewMode(.shelf)
    defer { setDefaultViewMode(.normal) }
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = false

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState, settings: settings)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { _ in }
      $0.worktreeInfoWatcher.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.repositories(.delegate(.repositoriesChanged([repository])))) {
      $0.hasAppliedInitialViewMode = true
    }
    await store.receive(\.repositories.toggleShelf) {
      $0.repositories.isShelfActive = true
      $0.repositories.openedWorktreeIDs = [worktree.id]
      $0.repositories.pendingTerminalFocusWorktreeIDs = [worktree.id]
    }
    await store.finish()
  }

  @Test(.dependencies) func repositoriesChangedAppliesDefaultCanvasWhenNotRestoringLayout() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.selection = .worktree(worktree.id)
    setDefaultViewMode(.canvas)
    defer { setDefaultViewMode(.normal) }
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = false
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState, settings: settings)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.worktreeInfoWatcher.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.repositories(.delegate(.repositoriesChanged([repository])))) {
      $0.hasAppliedInitialViewMode = true
    }
    await store.receive(\.repositories.enterCanvasAtLaunch)
    await store.receive(\.repositories.selectCanvas) {
      $0.repositories.preCanvasWorktreeID = worktree.id
      $0.repositories.preCanvasTerminalTargetID = worktree.id
      $0.repositories.selection = .canvas
    }
    await store.finish()

    #expect(
      sentCommands.value.contains(
        .ensureInitialTab(worktree, runSetupScriptIfNew: false, focusing: false)
      )
    )
  }

  @Test(.dependencies) func layoutRestoredNilAppliesDefaultCanvasWithLastFocusedAnchor() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.lastFocusedWorktreeID = worktree.id
    repositoriesState.selection = nil
    setDefaultViewMode(.canvas)
    defer { setDefaultViewMode(.normal) }
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off

    await store.send(.terminalEvent(.layoutRestored(selectedWorktreeID: nil))) {
      $0.hasAppliedInitialViewMode = true
    }
    await store.receive(\.repositories.selectWorktree) {
      $0.repositories.selection = .worktree(worktree.id)
      $0.repositories.openedWorktreeIDs = [worktree.id]
    }
    await store.receive(\.repositories.enterCanvasAtLaunch)
    await store.receive(\.repositories.selectCanvas) {
      $0.repositories.preCanvasWorktreeID = worktree.id
      $0.repositories.preCanvasTerminalTargetID = worktree.id
      $0.repositories.selection = .canvas
    }
    await store.finish()

    #expect(
      sentCommands.value.contains(
        .ensureInitialTab(worktree, runSetupScriptIfNew: false, focusing: false)
      )
    )
  }

  @Test(.dependencies) func layoutRestoredNilSelectsLastFocusedWorktree() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.lastFocusedWorktreeID = worktree.id
    repositoriesState.selection = nil
    setDefaultViewMode(.normal)

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.terminalEvent(.layoutRestored(selectedWorktreeID: nil)))
    await store.receive(\.repositories.selectWorktree) {
      $0.repositories.selection = .worktree(worktree.id)
    }
  }

  @Test(.dependencies) func layoutRestoredNilSelectsAvailableWorktreeWhenLastFocusedIsGone() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.lastFocusedWorktreeID = "/tmp/removed/worktree"
    repositoriesState.selection = nil
    setDefaultViewMode(.normal)

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.terminalEvent(.layoutRestored(selectedWorktreeID: nil)))
    await store.receive(\.repositories.selectWorktree) {
      $0.repositories.selection = .worktree(worktree.id)
    }
  }

  @Test(.dependencies) func layoutRestoreFailedSelectsLastFocusedWorktree() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.lastFocusedWorktreeID = worktree.id
    repositoriesState.selection = nil
    setDefaultViewMode(.normal)

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.terminalEvent(.layoutRestoreFailed(message: "reset")))
    await store.receive(\.repositories.selectWorktree) {
      $0.repositories.selection = .worktree(worktree.id)
    }
  }

  @Test(.dependencies) func layoutRestoredNilSelectsPlainFolderWhenNoWorktreeIsAvailable() async {
    let plainRepository = makePlainRepository()
    var repositoriesState = RepositoriesFeature.State(repositories: [plainRepository])
    repositoriesState.lastFocusedWorktreeID = "/tmp/removed/worktree"
    repositoriesState.selection = nil
    setDefaultViewMode(.normal)

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.terminalEvent(.layoutRestored(selectedWorktreeID: nil)))
    await store.receive(\.repositories.selectRepository)
  }

  @Test(.dependencies) func layoutRestoreFailedSelectsPlainFolderWhenNoWorktreeIsAvailable() async {
    let plainRepository = makePlainRepository()
    var repositoriesState = RepositoriesFeature.State(repositories: [plainRepository])
    repositoriesState.selection = nil
    setDefaultViewMode(.normal)

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.terminalEvent(.layoutRestoreFailed(message: "reset")))
    await store.receive(\.repositories.selectRepository)
  }

  @Test(.dependencies) func layoutRestoredNilPrefersWorktreeOverPlainFolder() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [makePlainRepository(), repository])
    repositoriesState.selection = nil
    setDefaultViewMode(.normal)

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.terminalEvent(.layoutRestored(selectedWorktreeID: nil)))
    await store.receive(\.repositories.selectWorktree) {
      $0.repositories.selection = .worktree(worktree.id)
    }
  }

  @Test(.dependencies) func layoutRestoredDefaultCanvasFocusesSelectedWorktree() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.selection = nil
    setDefaultViewMode(.canvas)
    defer { setDefaultViewMode(.normal) }

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.terminalEvent(.layoutRestored(selectedWorktreeID: worktree.id)))
    await store.finish()
    await store.skipReceivedActions()

    #expect(store.state.repositories.selection == .canvas)
    let request = store.state.repositories.pendingCanvasFocusRequest
    #expect(request?.target == .selectedTabInWorktree(worktree.id))
    #expect(request?.viewport == .reveal)
  }

  @Test(.dependencies) func repositoriesChangedDefaultCanvasFocusesAnchorWithoutRestore() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.selection = .worktree(worktree.id)
    setDefaultViewMode(.canvas)
    defer { setDefaultViewMode(.normal) }
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = false

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState, settings: settings)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { _ in }
      $0.worktreeInfoWatcher.send = { _ in }
    }
    store.exhaustivity = .off

    await store.send(.repositories(.delegate(.repositoriesChanged([repository]))))
    await store.finish()
    await store.skipReceivedActions()

    #expect(store.state.repositories.pendingCanvasFocusRequest?.target == .selectedTabInWorktree(worktree.id))
  }

  @Test(.dependencies) func layoutRestoredDefaultCanvasEntersWithOnlyPlainFolder() async {
    let plainRepository = makePlainRepository()
    var repositoriesState = RepositoriesFeature.State(repositories: [plainRepository])
    repositoriesState.selection = nil
    setDefaultViewMode(.canvas)
    defer { setDefaultViewMode(.normal) }
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off

    await store.send(.terminalEvent(.layoutRestored(selectedWorktreeID: nil)))
    await store.finish()
    await store.skipReceivedActions()

    #expect(store.state.repositories.selection == .canvas)
    #expect(store.state.repositories.pendingCanvasFocusRequest?.target == .selectedTabInWorktree(plainRepository.id))
    #expect(
      sentCommands.value.contains { command in
        if case .ensureInitialTab(let worktree, _, _) = command { return worktree.id == plainRepository.id }
        return false
      }
    )
  }

  @Test(.dependencies) func layoutRestoreFailedAppliesDefaultShelf() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.lastFocusedWorktreeID = worktree.id
    repositoriesState.selection = nil
    setDefaultViewMode(.shelf)
    defer { setDefaultViewMode(.normal) }

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState)
    ) {
      AppFeature()
    }
    store.exhaustivity = .off

    await store.send(.terminalEvent(.layoutRestoreFailed(message: "Invalid layout"))) {
      $0.hasAppliedInitialViewMode = true
    }
    await store.receive(\.repositories.showToast) {
      $0.repositories.statusToast = .warning("Invalid layout")
    }
    await store.receive(\.repositories.toggleShelf) {
      $0.repositories.isShelfActive = true
    }
    await store.receive(\.repositories.selectWorktree) {
      $0.repositories.selection = .worktree(worktree.id)
      $0.repositories.openedWorktreeIDs = [worktree.id]
      $0.repositories.pendingTerminalFocusWorktreeIDs = [worktree.id]
    }
    await store.finish()
  }

  @Test(.dependencies) func resigningActiveSavesLayoutSnapshotAfterRestoreConsumed() async {
    let worktree = makeWorktree()
    let repository = makeRepository(worktrees: [worktree])
    var repositoriesState = RepositoriesFeature.State(repositories: [repository])
    repositoriesState.snapshotPersistencePhase = .active
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = true
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])

    let store = TestStore(
      initialState: AppFeature.State(repositories: repositoriesState, settings: settings)
    ) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.worktreeInfoWatcher.send = { _ in }
    }
    store.exhaustivity = .off

    // Consume the restore mode via repositoriesChanged
    await store.send(.repositories(.delegate(.repositoriesChanged([repository])))) {
      $0.launchRestoreMode = .lastFocusedWorktree
      $0.repositories.selection = nil
    }
    await store.finish()
    sentCommands.withValue { $0.removeAll() }

    // Now resigning active should trigger save
    await store.send(.appActivityChanged(isActive: false))
    await store.finish()

    #expect(sentCommands.value == [.saveLayoutSnapshot])
  }

  @Test(.dependencies) func resigningActiveSkipsSaveDuringPendingRestore() async {
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = true
    let store = TestStore(initialState: AppFeature.State(settings: settings)) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off

    // launchRestoreMode is .restoreLayout — save must be skipped
    // to prevent clearing a snapshot before restore has a chance to load it
    await store.send(.appActivityChanged(isActive: false))
    await store.finish()

    #expect(!sentCommands.value.contains(.saveLayoutSnapshot))
  }

  @Test(.dependencies) func resigningActiveSkipsSaveWhenRestoreDisabled() async {
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    let store = TestStore(initialState: AppFeature.State()) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
    }
    store.exhaustivity = .off

    await store.send(.appActivityChanged(isActive: false))
    await store.finish()

    #expect(!sentCommands.value.contains(.saveLayoutSnapshot))
  }

  @Test(.dependencies) func clearLayoutSuppressesSaveOnResigningActive() async {
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = true
    let store = TestStore(initialState: AppFeature.State(settings: settings)) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.terminalLayoutPersistence.clearSnapshot = { true }
    }
    store.exhaustivity = .off

    // Clear the layout
    await store.send(.settings(.delegate(.terminalLayoutSnapshotCleared(success: true)))) {
      $0.suppressLayoutSaveUntilRelaunch = true
    }
    await store.finish()

    sentCommands.withValue { $0.removeAll() }

    // Resigning active should NOT save because layout was cleared
    await store.send(.appActivityChanged(isActive: false))
    await store.finish()

    #expect(!sentCommands.value.contains(.saveLayoutSnapshot))
  }

  @Test(.dependencies) func suppressLayoutSavePersistsAcrossMultipleActivityChanges() async {
    let sentCommands = LockIsolated<[TerminalClient.Command]>([])
    var settings = SettingsFeature.State()
    settings.restoreTerminalLayoutOnLaunch = true
    let store = TestStore(initialState: AppFeature.State(settings: settings)) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.send = { command in
        sentCommands.withValue { $0.append(command) }
      }
      $0.terminalLayoutPersistence.clearSnapshot = { true }
    }
    store.exhaustivity = .off

    // Clear the layout
    await store.send(.settings(.delegate(.terminalLayoutSnapshotCleared(success: true)))) {
      $0.suppressLayoutSaveUntilRelaunch = true
    }
    await store.finish()

    // Multiple resign cycles should all skip saving
    for _ in 0..<3 {
      sentCommands.withValue { $0.removeAll() }
      await store.send(.appActivityChanged(isActive: false))
      await store.finish()
      #expect(!sentCommands.value.contains(.saveLayoutSnapshot))
    }
  }
}

/// A store for `.appLaunched` without saved repositories. The caller loads them.
@MainActor
private func launchStore(
  _ state: AppFeature.State, commands: LockIsolated<[TerminalClient.Command]>
) -> TestStoreOf<AppFeature> {
  let store = TestStore(initialState: state) {
    AppFeature()
  } withDependencies: {
    $0.terminalClient.send = { command in commands.withValue { $0.append(command) } }
    $0.terminalClient.events = { AsyncStream { $0.finish() } }
    $0.worktreeInfoWatcher.send = { _ in }
    $0.worktreeInfoWatcher.events = { AsyncStream { $0.finish() } }
    $0.dockClient.setNotificationBadge = { _ in }
    $0.analyticsClient.capture = { _, _ in }
  }
  store.exhaustivity = .off
  return store
}

private let loadedNoRepositories = AppFeature.Action.repositories(
  .repositoriesLoaded([], failures: [], roots: [], animated: false))

private func makeWorktree() -> Worktree {
  Worktree(
    id: "/tmp/repo/wt-1",
    name: "wt-1",
    detail: "",
    workingDirectory: URL(fileURLWithPath: "/tmp/repo/wt-1"),
    repositoryRootURL: URL(fileURLWithPath: "/tmp/repo")
  )
}

private func makeRepository(worktrees: [Worktree]) -> Repository {
  Repository(
    id: "/tmp/repo",
    rootURL: URL(fileURLWithPath: "/tmp/repo"),
    name: "repo",
    worktrees: IdentifiedArray(uniqueElements: worktrees)
  )
}

/// The first live load after the cached list, which moves the phase out of `.restoring`.
private func liveLoad(of repository: Repository) -> AppFeature.Action {
  .repositories(
    .repositoriesLoaded(
      [repository], failures: [], roots: [.local(URL(fileURLWithPath: "/tmp/repo"))], animated: false))
}

private func makePlainRepository() -> Repository {
  Repository(
    id: "/tmp/plain-folder",
    rootURL: URL(fileURLWithPath: "/tmp/plain-folder"),
    name: "plain-folder",
    kind: .plain,
    worktrees: IdentifiedArray()
  )
}

private func setDefaultViewMode(_ mode: DefaultViewMode) {
  @Shared(.settingsFile) var settingsFile
  $settingsFile.withLock {
    var updated = $0.global
    updated.defaultViewMode = mode
    $0.global = updated
  }
}
