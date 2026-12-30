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

  @Test(.dependencies) func anEntryThatAPersonAddedByHandIsNotShown() {
    let entries = [
      PersistedRepositoryEntry(path: folder.id, kind: .git),
      PersistedRepositoryEntry(path: project.id, kind: .plain),
    ]
    #expect(makeFeature(exists: true).shownEntries(entries).map(\.path) == [project.id])
  }

  @Test(.dependencies, arguments: [true, false]) func anAddDoesNotSaveOrSelectTheFolder(interactive: Bool) async {
    let existing = URL(fileURLWithPath: "/tmp/existing")
    let fixture = BackgroundAddFixture(savedFolders: [existing])
    var state = makeState([project])
    state.selection = .repository(project.id)
    state.isInitialLoadComplete = true
    state.snapshotPersistencePhase = .active
    let store = fixture.makeStore(initialState: state)
    store.dependencies.coordinatorFolder = CoordinatorFolderClient(exists: { true })

    // The add of a background request with resolved entries goes past the resolution.
    let id = UUID()
    let folderEntry = PersistedRepositoryEntry(path: folder.id, kind: .git)
    let added = PersistedRepositoryEntry(path: "/tmp/added", kind: .plain)
    if interactive {
      await store.send(.repositoryManagement(.openRepositories([ProwlPaths.coordinatorDirectory])))
    } else {
      await store.send(.repositoryManagement(.addRepositoryEntriesInBackground(requestID: id, [folderEntry, added])))
    }
    await store.receive(\.repositoryManagement.openRepositoriesFinished)
    await store.finish()

    #expect(fixture.savedPaths == ["/tmp/existing"] + (interactive ? [] : ["/tmp/added"]))
    #expect(store.state.alert == nil)
    #expect(store.state.selection != .repository(folder.id))
    #expect(store.state.repositories.ids.contains(folder.id))
    if !interactive {
      let plain = PersistedRepositoryEntry(path: folder.id, kind: .plain)
      #expect(store.state.backgroundRepositoryAddOutcomes[id]?.map(\.status) == [.alreadyAdded(plain), .added(added)])
    }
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
