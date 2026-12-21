import ComposableArchitecture
import ConcurrencyExtras
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import Sharing
import Testing

@testable import Prowl

/// `worktree list` against the real repositories reducer and real Git, in temporary folders
/// (docs-ai 013.003).
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct WorktreeListIntegrationTests {
  private let home: String
  private let fileManager = FileManager.default

  init() throws {
    let folder = fileManager.temporaryDirectory.appending(path: "prowl-worktree-list-\(UUID().uuidString)")
    try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
    var path = folder.path(percentEncoded: false)
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    home = path
  }

  private func git(_ arguments: [String], in directory: String) throws -> String {
    try runFixtureGit(
      ["-c", "user.name=Prowl", "-c", "user.email=prowl@example.com"] + arguments,
      in: URL(filePath: directory, directoryHint: .isDirectory))
  }

  private struct Fixture {
    let store: StoreOf<RepositoriesFeature>
    let handler: WorktreeCommandHandler
    let repository: Repository
    let app: String
  }

  /// A loaded Git repository with the worktree `topic`, and a handler that reads the store.
  private func makeFixture() async throws -> Fixture {
    let app = "\(home)/code/app"
    try fileManager.createDirectory(atPath: app, withIntermediateDirectories: true)
    _ = try git(["init", "-q", "-b", "main"], in: app)
    _ = try git(["commit", "-q", "--allow-empty", "-m", "start"], in: app)
    _ = try git(["worktree", "add", "-q", "-b", "topic", "\(home)/worktrees/topic"], in: app)
    let standardized = URL(fileURLWithPath: app).standardizedFileURL.path(percentEncoded: false)
    let entry = PersistedRepositoryEntry(path: standardized, kind: .git)
    let entries = [RepositoryEntryNormalizer.normalize([entry]).first ?? entry]
    let savedLists = LockIsolated<[[ArchivedWorktree]]>([])
    let store = Store(initialState: RepositoriesFeature.State()) {
      RepositoriesFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.date = .constant(Date(timeIntervalSince1970: 1_000_000))
      $0.repositoryPersistence.loadRepositoryEntries = { entries }
      $0.repositoryPersistence.saveRepositoryEntries = { _ in }
      $0.repositoryPersistence.saveRepositorySnapshot = { _ in }
      $0.repositoryPersistence.saveArchivedWorktrees = { archived in savedLists.withValue { $0.append(archived) } }
      $0.repositoryIconDetector.detect = { _ in nil }
    }
    store.send(.loadPersistedRepositories)
    await waitUntil { store.state.snapshotPersistencePhase.hasLoadedLiveRepositories }
    let repository = try #require(store.state.repositories[id: entries[0].path])

    var environment = WorktreeCommandHandler.Environment(
      isReady: { store.state.snapshotPersistencePhase.hasLoadedLiveRepositories },
      repositories: { WorktreeCommandHandler.repositoryReferences(in: store.state) },
      fetchesBeforeCreation: { false },
      startCreation: { _, _ in },
      outcome: { _ in nil },
      consumeOutcome: { _ in },
      hasTab: { _ in false },
      sleep: { _ in await Task.yield() },
      pollInterval: .zero
    )
    environment.archiveReadiness = { worktreeID, repositoryID in
      store.state.worktreeArchiveReadiness(worktreeID: worktreeID, repositoryID: repositoryID)
    }
    environment.startArchive = { requestID, worktreeID, repositoryID in
      store.send(.worktreeLifecycle(.archiveWorktreeInBackground(requestID: requestID, worktreeID, repositoryID)))
    }
    environment.archiveOutcome = { store.state.backgroundWorktreeArchiveOutcomes[$0] }
    environment.consumeArchiveOutcome = { store.send(.worktreeLifecycle(.backgroundArchiveOutcomeConsumed($0))) }
    environment.isArchiveSaved = { worktreeID in savedLists.value.last?.contains { $0.id == worktreeID } == true }
    return Fixture(
      store: store, handler: WorktreeCommandHandler(environment: environment), repository: repository, app: app)
  }

  private func list(_ fixture: Fixture, _ input: WorktreeListInput = WorktreeListInput()) async throws
    -> WorktreeListCommandPayload
  {
    let response = await fixture.handler.handle(envelope: CommandEnvelope(output: .json, command: .worktreeList(input)))
    #expect(response.ok, "\(String(describing: response.error))")
    return try JSONDecoder().decode(WorktreeListCommandPayload.self, from: try #require(response.data).bytes)
  }

  @Test(.dependencies) func aWorktreeThatGitAddsOutsideProwlIsListedAfterTheNextLoad() async throws {
    let fixture = try await makeFixture()
    let before = try await list(fixture, WorktreeListInput(repository: "app"))
    #expect(before.items.map(\.worktree.name) == ["main", "topic"])
    #expect(before.items.map(\.isMain) == [true, false])

    // Outside Prowl. The registry monitor of the app sends this event for the change.
    _ = try git(["worktree", "add", "-q", "-b", "outside", "\(home)/worktrees/outside"], in: fixture.app)
    fixture.store.send(.worktreeInfoEvent(.repositoryWorktreesChanged(repository: fixture.repository.location)))
    await waitUntil {
      fixture.store.state.repositories[id: fixture.repository.id]?.worktrees.contains { $0.name == "outside" } == true
        && !fixture.store.state.isRefreshingWorktrees
    }

    let after = try await list(fixture)
    #expect(after.items.map(\.worktree.name).sorted() == ["main", "outside", "topic"])
    #expect(after.items.first?.worktree.name == "main")
    let outside = try #require(after.items.first { $0.worktree.name == "outside" })
    #expect(outside.worktree.kind == .git)
    #expect(outside.worktree.rootPath == fixture.repository.location.path)
    #expect(!outside.archived)
    // A worktree without a pane is in the list: no tab was opened in this test.

    // The list changes nothing in the app.
    #expect(fixture.store.state.archivedWorktrees.isEmpty)
    #expect(fixture.store.state.alert == nil)
  }

  @Test(.dependencies) func anArchivedWorktreeIsListedOnlyWithIncludeArchived() async throws {
    let fixture = try await makeFixture()
    let archive = await fixture.handler.handle(
      envelope: CommandEnvelope(output: .json, command: .worktreeArchive(WorktreeArchiveInput(worktree: "topic"))))
    #expect(archive.ok, "\(String(describing: archive.error))")

    let visible = try await list(fixture)
    #expect(visible.items.map(\.worktree.name) == ["main"])
    let all = try await list(fixture, WorktreeListInput(repository: "topic", includeArchived: true))
    #expect(all.items.map(\.worktree.name) == ["main", "topic"])
    #expect(all.items.map(\.archived) == [false, true])
    #expect(all.items.last?.archivedAt == "1970-01-12T13:46:40Z")
  }
}
