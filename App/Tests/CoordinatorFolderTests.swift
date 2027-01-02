import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import IdentifiedCollections
import OrderedCollections
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct CoordinatorFolderTests {
  private let project = Repository(
    location: .local(URL(fileURLWithPath: "/tmp/project")), name: "Project", kind: .plain, worktrees: [])
  private let folder = Repository.coordinatorFolder

  // MARK: - Path

  @Test func anIsolatedDebugAppUsesItsOwnFolder() {
    let isolated = ProwlPaths.coordinatorDirectory(in: ["PROWL_DEBUG_DATA_DIRECTORY": "/tmp/isolated"])
    #expect(isolated.path(percentEncoded: false) == "/tmp/isolated/coordinator/")
    let usual = ProwlPaths.coordinatorDirectory(in: [:])
    #expect(usual.deletingLastPathComponent().standardizedFileURL == ProwlPaths.baseDirectory.standardizedFileURL)
  }

  @Test func theFolderIsKnownWithAndWithoutATrailingSlash() {
    let path = PathPolicy.trimmingTrailingSlashes(folder.id)
    #expect(Repository.isCoordinatorFolder(path))
    #expect(Repository.isCoordinatorFolder(path + "/"))
    #expect(!Repository.isCoordinatorFolder(path + "/inside"))
    #expect(!Repository.isCoordinatorFolder(path + "-2"))
  }

  // MARK: - Load

  @Test(.dependencies) func aLoadAddsTheFolderAsAPlainProject() async {
    let feature = makeFeature(exists: true)
    let (loaded, failures) = await feature.loadRepositoriesData([])
    #expect(loaded == [folder])
    #expect(failures.isEmpty)
    #expect(loaded.first?.kind == .plain)
    #expect(loaded.first?.name == "Coordinator")
  }

  @Test(.dependencies) func aLoadDoesNotAddAFolderThatIsMissing() async {
    let (loaded, _) = await makeFeature(exists: false).loadRepositoriesData([])
    #expect(loaded.isEmpty)
  }

  @Test(.dependencies) func theFirstCoordinatorCanStartWithoutProjects() async throws {
    let exists = LockIsolated(false)
    let loads = LockIsolated(0)
    let store = TestStore(initialState: RepositoriesFeature.State()) {
      RepositoriesFeature()
    } withDependencies: {
      $0.coordinatorFolder = CoordinatorFolderClient(exists: { exists.value })
      $0.repositoryPersistence.loadRepositoryEntries = {
        loads.withValue { $0 += 1 }
        return []
      }
    }
    store.exhaustivity = .off
    await store.send(.loadPersistedRepositories)
    await store.receive(\.repositoriesLoaded)
    #expect(store.state.isInitialLoadComplete)
    #expect(store.state.repositories.isEmpty)

    await store.send(.reloadRepositories(animated: false))
    await store.finish()
    #expect(loads.value == 1)

    exists.setValue(true)
    await store.send(.reloadRepositories(animated: false))
    await store.receive(\.repositoriesLoaded)
    await store.finish()
    let contexts = ListRuntimeSnapshotBuilder.orderedWorktreeContexts(from: store.state)
    let target = try ProwlApp.resolveCLITabCreationTarget(folder.id, worktrees: contexts).get()
    #expect(target.worktreeID == folder.id)
    #expect(store.state.repositoryRoots.isEmpty)
    #expect(store.state.listedRepositories.isEmpty)
    #expect(!store.state.canEnterShelf)

    await store.send(.reloadRepositories(animated: false))
    await store.finish()
    #expect(loads.value == 2)
    #expect(store.state.repositories.ids == [folder.id])
  }

  @Test(.dependencies) func anEntryThatAPersonAddedByHandIsNotShown() {
    let entries = [
      PersistedRepositoryEntry(path: folder.id, kind: .git),
      PersistedRepositoryEntry(path: project.id, kind: .plain),
    ]
    #expect(makeFeature(exists: true).shownEntries(entries).map(\.path) == [project.id])
  }

  @Test(.dependencies) func theSnapshotIsSavedWithoutTheFolder() async {
    let saved = LockIsolated<[[Repository]]>([])
    let store = TestStore(initialState: RepositoriesFeature.State()) {
      RepositoriesFeature()
    } withDependencies: {
      $0.coordinatorFolder = CoordinatorFolderClient(exists: { true })
      $0.repositoryPersistence.saveRepositorySnapshot = { repositories in saved.withValue { $0.append(repositories) } }
    }
    store.exhaustivity = .off
    await store.send(
      .repositoriesLoaded([project, folder], failures: [], roots: [project.location], animated: false))
    await store.skipReceivedActions()
    await store.finish()
    #expect(saved.value == [[project]])
    #expect(store.state.repositories.ids == [project.id, folder.id])
    #expect(store.state.repositoryRoots == [project.location])
  }

  @Test(.dependencies, arguments: [true, false]) func aSnapshotShowsTheFolderOnlyWhenItExists(exists: Bool) async {
    var state = RepositoriesFeature.State()
    state.lastFocusedWorktreeID = folder.id
    state.shouldRestoreLastFocusedWorktree = true
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.coordinatorFolder = CoordinatorFolderClient(exists: { exists })
    }
    store.exhaustivity = .off
    // An earlier version could save the folder that a person added by hand.
    await store.send(.repositorySnapshotLoaded([project, folder]))
    #expect(Array(store.state.repositories.ids) == [project.id] + (exists ? [folder.id] : []))
    #expect(store.state.repositoryRoots == [project.location])
    await store.skipReceivedActions()
    await store.finish()
  }

  // MARK: - Lists

  @Test func theListsOfProjectsDoNotHaveTheFolder() {
    let state = makeState([project, folder])
    #expect(state.listedRepositories == [project])
    #expect(state.orderedRepositoryIDs() == [project.id])
    #expect(state.settingsRepositoryListItems() == [.repository(project.id)])
    #expect(state.workspaceCreationCandidates.map(\.id).contains(folder.id) == false)
    #expect(state.plainRepositoryRootsForInfoWatcher() == [project.location.localURL])
    #expect(state.canEnterShelf)
  }

  @Test func anOldLayoutWithTheFolderDoesNotShowItInSettings() {
    var state = makeState([project, folder])
    state.sidebarLayout = SidebarLayout(repositoryIDs: [folder.id, project.id])
    #expect(state.settingsRepositoryListItems() == [.repository(project.id)])
  }

  @Test func onlyTheFolderIsTheSameAsNoProject() {
    var state = makeState([folder])
    state.isShelfActive = true
    #expect(state.orderedRepositoryIDs().isEmpty)
    #expect(state.settingsRepositoryListItems().isEmpty)
    #expect(state.workspaceCreationCandidates.isEmpty)
    #expect(state.plainRepositoryRootsForInfoWatcher().isEmpty)
    #expect(!state.canEnterShelf)
    #expect(!state.isShowingShelf)
    let empty = CommandPaletteFeature.commandPaletteItems(from: makeState([]))
    #expect(CommandPaletteFeature.commandPaletteItems(from: state).map(\.id) == empty.map(\.id))
  }

  // MARK: - Shelf

  /// The Shelf shows panes. Without this book, a person in Shelf cannot see a coordinator at all.
  @Test func theShelfHasTheFolderAsItsLastBook() {
    var state = makeState([folder, project])
    #expect(state.orderedShelfBooks().isEmpty)
    state.openedWorktreeIDs = [folder.id, project.id]
    let books = state.orderedShelfBooks()
    #expect(books.map(\.id) == [project.id, folder.id])
    #expect(books.map(\.isCoordinatorFolder) == [false, true])
    #expect(books.last?.projectName == "Coordinator" && books.last?.branchName == nil)
  }

  /// The start of a coordinator, its row, its Needs You item and the list of agents all send `showPane`.
  @Test(.dependencies) func aCoordinatorOpensItsBookAndTheBookGoesWithItsLastTab() async {
    var state = makeState([project, folder])
    state.isShelfActive = true
    state.selection = .repository(project.id)
    state.openedWorktreeIDs = [project.id]
    state.snapshotPersistencePhase = .active
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.coordinatorFolder = CoordinatorFolderClient(exists: { true })
      $0.terminalClient.focusSurface = { _, _ in true }
    }
    store.exhaustivity = .off
    await store.send(.showPane(.init(worktreeID: folder.id, tabID: TerminalTabID(), surfaceID: UUID())))
    await store.receive(\.selectRepository)
    #expect(store.state.openShelfBook(in: store.state.orderedShelfBooks())?.id == folder.id)

    await store.send(.markWorktreeClosed(folder.id))
    await store.receive(\.selectRepository)
    #expect(store.state.orderedShelfBooks().map(\.id) == [project.id])
    #expect(store.state.openShelfBookID == project.id)
    await store.finish()
  }

  @Test(.dependencies, arguments: [true, false])
  func closingTheOnlyOpenCoordinatorBookClearsTheTerminalTarget(hasProject: Bool) async {
    var state = makeState(hasProject ? [project, folder] : [folder])
    state.selection = .repository(folder.id)
    state.openedWorktreeIDs = [folder.id]
    state.pendingTerminalFocusWorktreeIDs = [folder.id]
    let store = TestStore(initialState: state) { RepositoriesFeature() }

    await store.send(.markWorktreeClosed(folder.id)) {
      $0.openedWorktreeIDs = []
      $0.pendingTerminalFocusWorktreeIDs = []
      $0.selection = nil
    }
    await store.receive(\.delegate.selectedWorktreeChanged)
    #expect(store.state.actionTargetTerminalWorktree(explicitTargetID: nil) == nil)
    #expect(store.state.repositories[id: folder.id] == folder)
  }

  @Test(.dependencies) func closingTheLastCoordinatorTabReturnsToAnOpenProjectInNormalView() async {
    var state = makeState([project, folder])
    state.selection = .repository(folder.id)
    state.openedWorktreeIDs = [project.id, folder.id]
    state.pendingTerminalFocusWorktreeIDs = [folder.id]
    let store = TestStore(initialState: state) { RepositoriesFeature() }

    await store.send(.markWorktreeClosed(folder.id)) {
      $0.openedWorktreeIDs = [project.id]
      $0.pendingTerminalFocusWorktreeIDs = []
    }
    await store.receive(\.selectRepository) {
      $0.selection = .repository(project.id)
    }
    await store.receive(\.delegate.selectedWorktreeChanged)
    #expect(store.state.actionTargetTerminalWorktree(explicitTargetID: nil)?.id == project.id)
    #expect(!store.state.isShelfActive)
  }

  @Test(.dependencies) func closingABackgroundCoordinatorLeavesTheCurrentSelectionAlone() async {
    var state = makeState([project, folder])
    state.selection = .repository(project.id)
    state.openedWorktreeIDs = [project.id, folder.id]
    let store = TestStore(initialState: state) { RepositoriesFeature() }

    await store.send(.markWorktreeClosed(folder.id)) {
      $0.openedWorktreeIDs = [project.id]
    }
  }

  /// A selected worktree with the ID of a plain folder shows no terminal.
  @Test func aTerminalOfAFolderOpensTheFolder() {
    let state = makeState([project, folder])
    for id in [project.id, folder.id] {
      guard case .selectRepository(id) = state.showTerminalAction(id) else {
        Issue.record("\(id) is not opened as a folder")
        continue
      }
    }
    guard
      case .selectWorktree("/w", focusTerminal: true, recordHistory: true) =
        state.showTerminalAction("/w", focusTerminal: true)
    else { return #expect(Bool(false), "a worktree is not opened as a worktree") }
  }

  @Test(.dependencies, arguments: [true, false], [true, false])
  func retryKeepsTheFolderSelectedUntilTheReplacementIsReady(hasProject: Bool, succeeds: Bool) async throws {
    let team = try MissionTeamFixture()
    let launcher = try #require(team.coordinators)
    let request = NewMissionRequest(text: "Retry", profileID: team.profile.id.uuidString)
    let id = try await launcher.start(request).id
    let old = try #require(team.openPanes.first)
    team.endAgent(in: old)

    var state = makeState(hasProject ? [project, folder] : [folder])
    state.selection = .repository(folder.id)
    state.openedWorktreeIDs = hasProject ? [project.id, folder.id] : [folder.id]
    let store = TestStore(initialState: AppFeature.State(repositories: state, settings: .init())) {
      AppFeature()
    } withDependencies: {
      $0.worktreeInfoWatcher.send = { _ in }
    }
    if !succeeds { store.exhaustivity = .off }
    team.holdsPreparations = true
    if !succeeds { team.fault = .noRecord }
    let retry = Task { try await launcher.retry(id) }
    for _ in 0..<1_000 where !team.isPreparing { await Task.yield() }
    try #require(team.isPreparing)
    #expect(team.openPanes == [old])
    #expect(team.coordinatorCloses.isEmpty)
    team.finishPreparation(succeeds: true)
    let next = try await retry.value

    // Deliver the actual count at close, even if a new tab has appeared since.
    #expect(team.coordinatorCloses == [team.openPanes])
    for remaining in team.coordinatorCloses {
      await store.send(.terminalEvent(.tabClosed(worktreeID: folder.id, remainingTabs: remaining.count)))
    }
    if !succeeds {
      await store.receive(\.repositories.markWorktreeClosed)
      if hasProject { await store.receive(\.repositories.selectRepository) }
    }
    await store.finish()
    #expect(try team.store.coordinator(id: id) == next)
    if succeeds {
      #expect(team.openPanes.count == 1 && !team.openPanes.contains(old))
      #expect(store.state.repositories.selectedRepositoryID == folder.id)
      #expect(store.state.repositories.openedWorktreeIDs.contains(folder.id))
    } else {
      #expect(team.openPanes.isEmpty)
      #expect(next.state == .interrupted && next.failure != nil && next.request == request)
      #expect(store.state.repositories.selectedRepositoryID == (hasProject ? project.id : nil))
    }
  }

  /// A shell sets its folder as the title at its prompt.
  @Test func aTabDoesNotShowThePathOfTheFolder() throws {
    let worktree = try #require(folder.terminalWorktree)
    let terminal = WorktreeTerminalState(runtime: GhosttyRuntime(), worktree: worktree)
    let path = PathPolicy.trimmingTrailingSlashes(folder.id)
    for title in [path, "~/.prowl/coordinator", "…/data/coordinator"] {
      #expect(terminal.tabTitle(fromTerminal: title) == "Coordinator")
    }
    for title in ["✳ Split the work", "~/coordinator/other", "vim notes/coordinator"] {
      #expect(terminal.tabTitle(fromTerminal: title) == title)
    }
    let other = WorktreeTerminalState(runtime: GhosttyRuntime(), worktree: try #require(project.terminalWorktree))
    #expect(other.tabTitle(fromTerminal: "~/coordinator") == "~/coordinator")
  }

  @Test func thePaletteHasNoProjectCommandsForTheFolder() {
    var state = makeState([project, folder])
    state.selection = .repository(project.id)
    let ofProject = CommandPaletteFeature.commandPaletteItems(from: state).map(\.kind)
    #expect(ofProject.contains(.revealInSidebar))
    #expect(ofProject.contains(.openRepositorySettings(project.id)))

    state.selection = .repository(folder.id)
    let ofFolder = CommandPaletteFeature.commandPaletteItems(from: state).map(\.kind)
    #expect(!ofFolder.contains(.revealInSidebar))
    #expect(!ofFolder.contains(.openRepositorySettings(folder.id)))
    #expect(ofFolder.contains(.changeFocusedTabIcon(folder.id)))
  }

  @Test func theListsOfPanesHaveTheFolderAtTheEnd() {
    let state = makeState([folder, project])
    let contexts = ListRuntimeSnapshotBuilder.orderedWorktreeContexts(from: state)
    #expect(contexts.map(\.id) == [project.id, folder.id])
    #expect(contexts.map(\.kind) == [.plain, .plain])
    #expect(contexts.last?.name == "Coordinator")
  }

  @Test func theBellShowsNotificationsOfACoordinator() throws {
    let state = makeState([project, folder])
    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime())
    let worktree = try #require(folder.terminalWorktree)
    manager.state(for: worktree).notifications = [
      WorktreeTerminalNotification(surfaceId: UUID(), title: "Question", body: "Which one?")
    ]
    #expect(state.toolbarNotificationGroups(terminalManager: manager).map(\.id) == [folder.id])
  }

  // MARK: - Missions

  @Test func noMissionCanUseTheFolder() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let worktree = try #require(folder.terminalWorktree)
    let request = MissionRegistration(
      id: "m1", name: "Work", worktree: worktree, parent: .person, seats: [.init(name: "lead", profileID: "p1")])
    #expect(throws: MissionRefusal.coordinatorFolder) { try store.registerMission(request) }
    #expect(try store.openMissions().isEmpty)
    let failure = MissionCommandHandler.failure(MissionRefusal.coordinatorFolder)
    #expect(failure.error.message.contains("--new-worktree"))
  }

  // MARK: - Helpers

  private func makeFeature(exists: Bool) -> RepositoriesFeature {
    withDependencies {
      $0.coordinatorFolder = CoordinatorFolderClient(exists: { exists })
    } operation: {
      RepositoriesFeature()
    }
  }

  private func makeState(_ repositories: [Repository]) -> RepositoriesFeature.State {
    var state = RepositoriesFeature.State()
    state.repositories = IdentifiedArray(uniqueElements: repositories)
    state.repositoryRoots = repositories.filter { !$0.isCoordinatorFolder }.map(\.location)
    return state
  }
}
