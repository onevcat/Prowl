import ComposableArchitecture
import Foundation
import Testing

@testable import Prowl

/// A background add reports an outcome per folder, keeps the selection, shows no alert, and
/// no add, removal or load drops another change of the saved list (docs-ai 099 A2).
@MainActor
struct RepositoriesBackgroundAddTests {
  private let existingFolder = URL(fileURLWithPath: "/tmp/prowl-background-add/existing")
  private let firstFolder = URL(fileURLWithPath: "/tmp/prowl-background-add/first")
  private let secondFolder = URL(fileURLWithPath: "/tmp/prowl-background-add/second")
  private let blockedFolder = URL(fileURLWithPath: "/tmp/prowl-background-add/blocked")

  @Test func backgroundAddKeepsTheSelectionAndShowsNoAlert() async {
    let fixture = BackgroundAddFixture(savedFolders: [existingFolder], blockedFolder: blockedFolder)
    var state = loadedState(folders: [existingFolder])
    state.selection = .repository(Self.path(existingFolder))
    let store = fixture.makeStore(initialState: state)
    let requestID = UUID()

    await store.send(
      .repositoryManagement(.addRepositoriesInBackground(requestID: requestID, [firstFolder, blockedFolder]))
    ) {
      $0.isOpeningRepositories = true
    }
    await store.receive(\.repositoryManagement.openRepositoriesFinished)
    await store.finish()

    #expect(
      store.state.backgroundRepositoryAddOutcomes[requestID] == [
        RepositoryAddOutcome(
          requestedPath: Self.path(firstFolder),
          status: .added(PersistedRepositoryEntry(path: Self.path(firstFolder), kind: .plain))),
        RepositoryAddOutcome(
          requestedPath: Self.path(blockedFolder),
          status: .failed("\(Self.path(blockedFolder)): Operation not permitted")),
      ])
    #expect(store.state.repositories.ids.contains(Self.path(firstFolder)))
    #expect(store.state.selection == .repository(Self.path(existingFolder)))
    #expect(store.state.alert == nil)
    #expect(fixture.savedPaths == [existingFolder, firstFolder].map(Self.path))

    await store.send(.repositoryManagement(.backgroundRepositoryAddOutcomesConsumed(requestID)))
    #expect(store.state.backgroundRepositoryAddOutcomes.isEmpty)
  }

  /// The caller gives up before the add saves: the outcome that comes later is not kept, so
  /// nothing stays in the state.
  @Test func anOutcomeThatNobodyWaitsForIsNotKept() async {
    let fixture = BackgroundAddFixture(savedFolders: [existingFolder], heldFolder: firstFolder)
    let store = fixture.makeStore(initialState: loadedState(folders: [existingFolder]))
    let requestID = UUID()

    await store.send(.repositoryManagement(.addRepositoriesInBackground(requestID: requestID, [firstFolder])))
    await fixture.heldLookup.waitUntilEntered()
    await store.send(.repositoryManagement(.backgroundRepositoryAddOutcomesConsumed(requestID)))
    fixture.heldLookup.release()
    await store.receive(\.repositoryManagement.openRepositoriesFinished)
    await store.finish()

    #expect(store.state.backgroundRepositoryAddOutcomes.isEmpty)
    #expect(store.state.awaitedBackgroundRepositoryAddIDs.isEmpty)
    #expect(fixture.savedPaths == [existingFolder, firstFolder].map(Self.path))
  }

  /// The entry that a caller checked is saved as it is: the add resolves nothing again.
  @Test func aCheckedEntryIsSavedWithoutAnotherResolution() async {
    // The folder check of `blockedFolder` fails: an add that checked it again would fail.
    let fixture = BackgroundAddFixture(savedFolders: [existingFolder], blockedFolder: blockedFolder)
    let store = fixture.makeStore(initialState: loadedState(folders: [existingFolder]))
    let requestID = UUID()
    let entry = PersistedRepositoryEntry(path: Self.path(blockedFolder), kind: .plain)

    await store.send(.repositoryManagement(.addRepositoryEntriesInBackground(requestID: requestID, [entry])))
    await store.receive(\.repositoryManagement.openRepositoriesFinished)
    await store.finish()

    #expect(store.state.backgroundRepositoryAddOutcomes[requestID]?.map(\.status) == [.added(entry)])
  }

  @Test func backgroundAddOfASavedFolderReportsItWasThere() async {
    let fixture = BackgroundAddFixture(savedFolders: [existingFolder])
    let store = fixture.makeStore(initialState: loadedState(folders: [existingFolder]))
    let requestID = UUID()

    await store.send(.repositoryManagement(.addRepositoriesInBackground(requestID: requestID, [existingFolder])))
    await store.receive(\.repositoryManagement.openRepositoriesFinished)
    await store.finish()

    #expect(
      store.state.backgroundRepositoryAddOutcomes[requestID] == [
        RepositoryAddOutcome(
          requestedPath: Self.path(existingFolder),
          status: .alreadyAdded(PersistedRepositoryEntry(path: Self.path(existingFolder), kind: .plain)))
      ])
    #expect(fixture.saveCount == 0)
  }

  /// A save that fails reports the folder as failed and leaves the saved list as it was, so a
  /// later add saves it.
  @Test func aFailedSaveReportsTheFolderAsFailed() async {
    let fixture = BackgroundAddFixture(savedFolders: [existingFolder])
    let store = fixture.makeStore(initialState: loadedState(folders: [existingFolder]))
    let failedID = UUID()
    let retryID = UUID()
    fixture.failsSaves.setValue(true)

    await store.send(.repositoryManagement(.addRepositoriesInBackground(requestID: failedID, [firstFolder])))
    await store.receive(\.repositoryManagement.openRepositoriesFinished)
    #expect(
      store.state.backgroundRepositoryAddOutcomes[failedID]?.map(\.status) == [
        .failed("\(Self.path(firstFolder)): \(BackgroundAddFixture.SaveFailure().localizedDescription)")
      ])
    #expect(fixture.savedPaths == [Self.path(existingFolder)])

    fixture.failsSaves.setValue(false)
    await store.send(.repositoryManagement(.addRepositoriesInBackground(requestID: retryID, [firstFolder])))
    await store.receive(\.repositoryManagement.openRepositoriesFinished)
    await store.finish()
    #expect(
      store.state.backgroundRepositoryAddOutcomes[retryID]?.map(\.status) == [
        .added(PersistedRepositoryEntry(path: Self.path(firstFolder), kind: .plain))
      ])
  }

  /// The first add waits in its folder check while the second add saves. Each add keeps its
  /// folder and gets its own outcome.
  @Test func overlappingAddsKeepBothFolders() async {
    let fixture = BackgroundAddFixture(savedFolders: [existingFolder], heldFolder: firstFolder)
    let store = fixture.makeStore(initialState: loadedState(folders: [existingFolder]))
    let firstID = UUID()
    let secondID = UUID()

    await store.send(.repositoryManagement(.addRepositoriesInBackground(requestID: firstID, [firstFolder])))
    await fixture.heldLookup.waitUntilEntered()
    await store.send(.repositoryManagement(.addRepositoriesInBackground(requestID: secondID, [secondFolder])))
    await store.receive(\.repositoryManagement.openRepositoriesFinished)
    #expect(fixture.savedPaths == [existingFolder, secondFolder].map(Self.path))

    fixture.heldLookup.release()
    await store.receive(\.repositoryManagement.openRepositoriesFinished)
    await store.finish()

    #expect(fixture.savedPaths == [existingFolder, secondFolder, firstFolder].map(Self.path))
    #expect(
      Set(store.state.repositories.ids) == Set([existingFolder, firstFolder, secondFolder].map(Self.path)))
    #expect(store.state.backgroundRepositoryAddOutcomes[firstID]?.first?.entry?.path == Self.path(firstFolder))
    #expect(store.state.backgroundRepositoryAddOutcomes[secondID]?.first?.entry?.path == Self.path(secondFolder))
  }

  /// A load can show a project that a background add saved and an add on the Mac asked for at
  /// the same time. Only the Mac's project takes the selection.
  @Test func onlyTheProjectThatTheMacAddedTakesTheSelection() async {
    let existing = Self.plainRepository(existingFolder)
    let background = Self.plainRepository(firstFolder)
    let interactive = Self.plainRepository(secondFolder)
    var state = loadedState(folders: [existingFolder])
    state.repositoryIDsToSelectAfterAdd = [interactive.id]
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.repositoryPersistence.saveRepositorySnapshot = { _ in }
      $0.repositoryIconDetector.detect = { _ in nil }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(
      .repositoryManagement(
        .openRepositoriesFinished(
          [existing, background, interactive],
          failures: [],
          roots: [existing.location, background.location, interactive.location])))
    await store.receive(\.selectRepository)
    await store.finish()

    #expect(store.state.selection == .repository(interactive.id))
    #expect(store.state.repositoryIDsToSelectAfterAdd.isEmpty)
  }

  /// Another load can show the project of an add from the Mac before the add's own load. The
  /// add's load still selects it.
  @Test func anAddFromTheMacSelectsItsProjectThatAnotherLoadShowedFirst() async {
    let fixture = BackgroundAddFixture(savedFolders: [existingFolder, firstFolder])
    var state = loadedState(folders: [existingFolder, firstFolder])
    state.selection = .repository(Self.path(existingFolder))
    let store = fixture.makeStore(initialState: state)
    let entry = PersistedRepositoryEntry(path: Self.path(firstFolder), kind: .plain)

    await store.send(
      .repositoryManagement(
        .repositoriesAdded(
          .interactive, [RepositoryAddOutcome(requestedPath: Self.path(firstFolder), status: .added(entry))])))
    await store.receive(\.repositoryManagement.openRepositoriesFinished)
    await store.receive(\.selectRepository)
    await store.finish()

    #expect(store.state.selection == .repository(Self.path(firstFolder)))
  }

  /// A removal can report after an add that saved later. The load that the removal starts
  /// reads the saved list, so it shows the add and selects it.
  @Test func aRemovalThatReportsLateShowsTheLaterAdd() async {
    let fixture = BackgroundAddFixture(savedFolders: [firstFolder])
    var state = loadedState(folders: [existingFolder])
    state.selection = .repository(Self.path(existingFolder))
    let store = fixture.makeStore(initialState: state)
    let entry = PersistedRepositoryEntry(path: Self.path(firstFolder), kind: .plain)

    await store.send(
      .repositoryManagement(
        .repositoriesAdded(
          .interactive, [RepositoryAddOutcome(requestedPath: Self.path(firstFolder), status: .added(entry))])))
    await store.send(.repositoryManagement(.repositoryEntryRemoved))
    await store.receive(\.repositoriesLoaded)
    await store.finish()

    #expect(store.state.repositoryRoots == [.local(firstFolder)])
    #expect(store.state.selection == .repository(Self.path(firstFolder)))
  }

  /// A load upgrades a saved entry while an add saves: the upgrade applies to the list with
  /// the add, and does not drop it.
  @Test func entryUpgradeDuringAnAddKeepsTheAdd() async throws {
    let upgradedFolder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: upgradedFolder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: upgradedFolder) }
    let upgradedPath = Self.path(upgradedFolder)
    let addedPath = Self.path(firstFolder)
    let saved = LockIsolated([PersistedRepositoryEntry(path: upgradedPath, kind: .git)])
    let heldLookup = HeldLookup()
    let feature = withDependencies {
      $0.repositoryPersistence.loadRepositoryEntries = { saved.value }
      $0.repositoryPersistence.saveRepositoryEntries = { saved.setValue($0) }
      $0.gitClient.repoRoot = { url in
        if Self.path(url) == upgradedPath {
          await heldLookup.hold()
        }
        throw GitClientError.notRepository
      }
    } operation: {
      RepositoriesFeature()
    }

    async let loaded = feature.loadPersistedRepositoryEntries()
    await heldLookup.waitUntilEntered()
    let outcomes = await feature.addRepositoryEntries([firstFolder])
    heldLookup.release()
    let entries = await loaded

    #expect(outcomes.map(\.status) == [.added(PersistedRepositoryEntry(path: addedPath, kind: .plain))])
    let expected = [
      PersistedRepositoryEntry(path: upgradedPath, kind: .plain),
      PersistedRepositoryEntry(path: addedPath, kind: .plain),
    ]
    #expect(entries == expected)
    #expect(saved.value == expected)
  }

  /// A change of the saved list waits until the change before it has saved, so it reads the
  /// list with that change.
  @Test func overlappingListChangesRunOneAtATime() async {
    let saved = LockIsolated<[PersistedRepositoryEntry]>([])
    let loads = LockIsolated(0)
    let gate = HeldLookup()
    var client = RepositoryPersistenceClient.testValue
    client.loadRepositoryEntries = {
      let count = loads.withValue {
        $0 += 1
        return $0
      }
      if count == 1 { await gate.hold() }
      return saved.value
    }
    client.saveRepositoryEntries = { saved.setValue($0) }
    let first = PersistedRepositoryEntry(path: "/tmp/prowl-lane/first", kind: .plain)
    let second = PersistedRepositoryEntry(path: "/tmp/prowl-lane/second", kind: .plain)

    let lane = RepositoryEntriesLane()
    async let firstUpdate = client.updateRepositoryEntries(lane: lane) { $0 + [first] }
    await gate.waitUntilEntered()
    async let secondUpdate = client.updateRepositoryEntries(lane: lane) { $0 + [second] }
    for _ in 0..<100 { await Task.yield() }
    #expect(loads.value == 1)

    gate.release()
    let updates = await [firstUpdate, secondUpdate]
    #expect(updates.map(\.entries) == [[first], [first, second]])
    #expect(saved.value == [first, second])
  }

  /// The folder of the coordinators is a project already, also for an entry that skips the resolution.
  @Test(arguments: [true, false]) func anAddDoesNotSaveOrSelectTheFolderOfTheCoordinators(interactive: Bool) async {
    let folder = Repository.coordinatorFolder
    let fixture = BackgroundAddFixture(savedFolders: [existingFolder])
    var state = loadedState(folders: [existingFolder])
    state.selection = .repository(Self.path(existingFolder))
    let store = fixture.makeStore(initialState: state)
    store.dependencies.coordinatorFolder = CoordinatorFolderClient(exists: { true })
    let requestID = UUID()

    if interactive {
      await store.send(.repositoryManagement(.openRepositories([ProwlPaths.coordinatorDirectory, firstFolder])))
    } else {
      let entries = [folder.id, Self.path(firstFolder)].map { PersistedRepositoryEntry(path: $0, kind: .plain) }
      await store.send(.repositoryManagement(.addRepositoryEntriesInBackground(requestID: requestID, entries)))
    }
    await store.receive(\.repositoryManagement.openRepositoriesFinished)
    await store.skipReceivedActions()
    await store.finish()

    #expect(fixture.savedPaths == [existingFolder, firstFolder].map(Self.path))
    #expect(store.state.repositories.ids.contains(folder.id))
    #expect(store.state.alert == nil)
    // Open Folder selects the other folder of the same add.
    #expect(store.state.selection == .repository(Self.path(interactive ? firstFolder : existingFolder)))
    if !interactive {
      #expect(
        store.state.backgroundRepositoryAddOutcomes[requestID]?.map(\.status) == [
          .alreadyAdded(PersistedRepositoryEntry(path: folder.id, kind: .plain)),
          .added(PersistedRepositoryEntry(path: Self.path(firstFolder), kind: .plain)),
        ])
    }
  }

  private func loadedState(folders: [URL]) -> RepositoriesFeature.State {
    var state = RepositoriesFeature.State()
    state.repositories = IdentifiedArray(uniqueElements: folders.map(Self.plainRepository))
    state.repositoryRoots = folders.map { .local($0) }
    state.isInitialLoadComplete = true
    state.snapshotPersistencePhase = .active
    return state
  }

  nonisolated static func plainRepository(_ folder: URL) -> Repository {
    Repository(id: path(folder), rootURL: folder, name: folder.lastPathComponent, kind: .plain, worktrees: [])
  }

  nonisolated static func path(_ url: URL) -> String {
    url.standardizedFileURL.path(percentEncoded: false)
  }
}

/// Saved plain-folder entries kept in memory. The folder check of `heldFolder` waits until the
/// test releases it, and the check of `blockedFolder` fails.
final class BackgroundAddFixture: Sendable {
  struct SaveFailure: Error {}

  let heldLookup = HeldLookup()
  /// Each save throws while this is true, and the saved list stays as it was.
  let failsSaves = LockIsolated(false)
  private let entries: LockIsolated<[PersistedRepositoryEntry]>
  private let saves = LockIsolated(0)
  private let heldPath: String?
  private let blockedPath: String?

  init(savedFolders: [URL], heldFolder: URL? = nil, blockedFolder: URL? = nil) {
    entries = LockIsolated(
      savedFolders.map { PersistedRepositoryEntry(path: RepositoriesBackgroundAddTests.path($0), kind: .plain) })
    heldPath = heldFolder.map(RepositoriesBackgroundAddTests.path)
    blockedPath = blockedFolder.map(RepositoriesBackgroundAddTests.path)
  }

  var savedPaths: [String] { entries.value.map(\.path) }
  var saveCount: Int { saves.value }

  @MainActor
  func makeStore(initialState: RepositoriesFeature.State) -> TestStoreOf<RepositoriesFeature> {
    let entries = entries
    let saves = saves
    let heldPath = heldPath
    let blockedPath = blockedPath
    let heldLookup = heldLookup
    let failsSaves = failsSaves
    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.repositoryPersistence.loadRepositoryEntries = { entries.value }
      $0.repositoryPersistence.saveRepositoryEntries = { newEntries in
        if failsSaves.value { throw SaveFailure() }
        saves.withValue { $0 += 1 }
        entries.setValue(newEntries)
      }
      $0.repositoryPersistence.saveRepositorySnapshot = { _ in }
      $0.repositoryIconDetector.detect = { _ in nil }
      $0.gitClient.repoRoot = { url in
        let path = RepositoriesBackgroundAddTests.path(url)
        if path == heldPath {
          await heldLookup.hold()
        }
        if path == blockedPath {
          throw GitClientError.commandFailed(command: "wt root", message: "Operation not permitted")
        }
        throw GitClientError.notRepository
      }
      $0.gitClient.worktrees = { root in
        Issue.record("worktrees should not load for a plain folder: \(root.path(percentEncoded: false))")
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    store.timeout = .realWorkTestStoreTimeout
    return store
  }
}
