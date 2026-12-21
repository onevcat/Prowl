import Dependencies
import DependenciesTestSupport
import Foundation
import IdentifiedCollections
import Sharing
import Testing

@testable import Prowl

struct RepositoryPersistenceClientTests {
  @Test(.dependencies) func savesAndLoadsRootsAndPins() async throws {
    let storage = SettingsTestStorage()

    withDependencies {
      $0.settingsFileStorage = storage.storage
    } operation: {
      @Shared(.settingsFile) var settings: SettingsFile
      $settings.withLock {
        $0.global.appearanceMode = .dark
      }
    }

    let client = RepositoryPersistenceClient.liveValue
    let result = await withDependencies {
      $0.settingsFileStorage = storage.storage
    } operation: {
      await client.saveRoots([
        "/tmp/repo-a",
        "/tmp/repo-a",
        "/tmp/repo-b/../repo-b",
      ])
      await client.savePinnedWorktreeIDs([
        "/tmp/repo-a/wt-1",
        "/tmp/repo-a/wt-1",
      ])
      let roots = await client.loadRoots()
      let pinned = await client.loadPinnedWorktreeIDs()
      return (roots: roots, pinned: pinned)
    }

    #expect(result.roots == ["/tmp/repo-a", "/tmp/repo-b"])
    #expect(result.pinned == ["/tmp/repo-a/wt-1"])

    let finalSettings: SettingsFile = withDependencies {
      $0.settingsFileStorage = storage.storage
    } operation: {
      @Shared(.settingsFile) var settings: SettingsFile
      return settings
    }

    #expect(finalSettings.global.appearanceMode == .dark)
  }

  /// A save that cannot write the file throws, and a later read does not show the change
  /// (docs-ai 099 A2).
  @Test(.dependencies) func aFailedSaveOfRepositoryEntriesThrowsAndKeepsTheList() async throws {
    struct WriteFailure: Error {}
    let storage = SettingsTestStorage()
    let failsWrites = LockIsolated(false)
    let failingStorage = SettingsFileStorage(
      load: { try storage.storage.load($0) },
      save: { data, url in
        if failsWrites.value { throw WriteFailure() }
        try storage.storage.save(data, url)
      }
    )
    let client = RepositoryPersistenceClient.liveValue
    let saved = [PersistedRepositoryEntry(path: "/tmp/repo-a", kind: .git)]

    let (failed, result) = try await withDependencies {
      $0.settingsFileStorage = failingStorage
    } operation: {
      try await client.saveRepositoryEntries(saved)
      failsWrites.setValue(true)
      var failed = false
      do {
        try await client.saveRepositoryEntries(saved + [PersistedRepositoryEntry(path: "/tmp/repo-b", kind: .git)])
      } catch {
        failed = true
      }
      return (failed, await client.loadRepositoryEntries())
    }

    #expect(failed)
    #expect(result == saved)
  }

  @Test(.dependencies) func savesAndLoadsRepositoryEntries() async throws {
    let storage = SettingsTestStorage()
    let client = RepositoryPersistenceClient.liveValue

    let result = try await withDependencies {
      $0.settingsFileStorage = storage.storage
    } operation: {
      try await client.saveRepositoryEntries([
        PersistedRepositoryEntry(path: "/tmp/repo-a", kind: .git),
        PersistedRepositoryEntry(path: "/tmp/repo-a", kind: .git),
        PersistedRepositoryEntry(path: "/tmp/folder/../folder", kind: .plain),
      ])
      return await client.loadRepositoryEntries()
    }

    #expect(
      result == [
        PersistedRepositoryEntry(path: "/tmp/repo-a", kind: .git),
        PersistedRepositoryEntry(path: "/tmp/folder", kind: .plain),
      ]
    )

    let finalSettings: SettingsFile = withDependencies {
      $0.settingsFileStorage = storage.storage
    } operation: {
      @Shared(.settingsFile) var settings: SettingsFile
      return settings
    }

    #expect(finalSettings.repositoryRoots == result.map(\.path))
  }

  @Test(.dependencies) func loadsLegacyRepositoryRootsAsGitEntries() async throws {
    let storage = SettingsTestStorage()
    let legacySettings = SettingsFile(
      repositoryRoots: ["/tmp/repo-a", "/tmp/repo-b/../repo-b"]
    )

    withDependencies {
      $0.settingsFileStorage = storage.storage
    } operation: {
      @Shared(.settingsFile) var settings: SettingsFile
      $settings.withLock { $0 = legacySettings }
    }

    let client = RepositoryPersistenceClient.liveValue
    let result = await withDependencies {
      $0.settingsFileStorage = storage.storage
    } operation: {
      await client.loadRepositoryEntries()
    }

    #expect(
      result == [
        PersistedRepositoryEntry(path: "/tmp/repo-a", kind: .git),
        PersistedRepositoryEntry(path: "/tmp/repo-b", kind: .git),
      ]
    )
  }

  @Test(.dependencies) func legacyArchivedWorktreeIDsMigratedAndCleared() async {
    let client = RepositoryPersistenceClient.liveValue

    // Seed legacy key
    @Shared(.appStorage("archivedWorktreeIDs")) var legacyArchived: [Worktree.ID] = []
    $legacyArchived.withLock { $0 = ["/tmp/repo/wt-1", "/tmp/repo/wt-2"] }

    // First load should migrate
    let loaded = await client.loadArchivedWorktrees()
    #expect(loaded.count == 2)
    #expect(loaded.map(\.id) == ["/tmp/repo/wt-1", "/tmp/repo/wt-2"])
    // Migrated timestamps should be recent, not distantPast
    for entry in loaded {
      #expect(entry.archivedAt > Date.distantPast)
    }

    // Legacy key should be cleared
    #expect(legacyArchived.isEmpty)

    // New key should be populated
    @Shared(.appStorage("archivedWorktrees")) var newArchived: [ArchivedWorktree] = []
    #expect(newArchived.count == 2)

    // Save empty (user clears all archives)
    await client.saveArchivedWorktrees([])

    // Reload should return empty — no resurrection from legacy key
    let reloaded = await client.loadArchivedWorktrees()
    #expect(reloaded.isEmpty)
  }

  /// `worktree archive` reads the saved list for the proof that an archive is saved.
  @Test(.dependencies) func theSavedArchivedListAnswersForAWorktreeOnlyAfterTheSave() async {
    let client = RepositoryPersistenceClient.liveValue
    @Shared(.appStorage("archivedWorktreeIDs")) var legacyArchived: [Worktree.ID] = []
    $legacyArchived.withLock { $0 = ["/tmp/repo/wt-legacy"] }

    #expect(!RepositoryPersistenceClient.savedArchivedListContains("/tmp/repo/wt-1"))
    // The read does not migrate the list of an earlier build.
    #expect(!RepositoryPersistenceClient.savedArchivedListContains("/tmp/repo/wt-legacy"))
    #expect(legacyArchived == ["/tmp/repo/wt-legacy"])

    await client.saveArchivedWorktrees([
      ArchivedWorktree(id: "/tmp/repo/wt-1/", archivedAt: Date(timeIntervalSince1970: 1))
    ])

    // The save keeps normalized ids; the read normalizes the id that it gets in the same way.
    #expect(RepositoryPersistenceClient.savedArchivedListContains("/tmp/repo/wt-1/"))
    #expect(RepositoryPersistenceClient.savedArchivedListContains("/tmp/repo/wt-1"))
    #expect(!RepositoryPersistenceClient.savedArchivedListContains("/tmp/repo/wt-2"))
    #expect(!RepositoryPersistenceClient.savedArchivedListContains(""))

    await client.saveArchivedWorktrees([])
    #expect(!RepositoryPersistenceClient.savedArchivedListContains("/tmp/repo/wt-1"))
  }

  @Test func repositorySnapshotPayloadRoundTripsRepositories() {
    let repoRoot = "/tmp/repo"
    let worktree = Worktree(
      id: "\(repoRoot)/main",
      name: "main",
      detail: ".",
      workingDirectory: URL(fileURLWithPath: "\(repoRoot)/main"),
      repositoryRootURL: URL(fileURLWithPath: repoRoot),
      createdAt: Date(timeIntervalSince1970: 123)
    )
    let repository = Repository(
      id: repoRoot,
      rootURL: URL(fileURLWithPath: repoRoot),
      name: "repo",
      worktrees: IdentifiedArray(uniqueElements: [worktree])
    )

    let payload = RepositorySnapshotCachePayload(repositories: [repository])
    let restored = payload.restoreRepositories { path in
      [repoRoot, "\(repoRoot)/main"].contains(path)
    }

    #expect(restored == [repository])
  }

  @Test func repositorySnapshotPayloadDeduplicatesRestoredWorktreeIDs() throws {
    let payloadData = Data(
      """
      {
        "version": 3,
        "repositories": [
          {
            "rootPath": "/tmp/repo",
            "name": "repo",
            "kind": "git",
            "worktrees": [
              {
                "name": "feature",
                "detail": ".worktrees/feature",
                "workingDirectoryPath": "/tmp/repo/.worktrees/feature",
                "createdAt": null
              },
              {
                "name": "duplicate",
                "detail": ".worktrees/feature",
                "workingDirectoryPath": "/tmp/repo/.worktrees/./feature",
                "createdAt": null
              }
            ]
          }
        ]
      }
      """.utf8
    )
    let payload = try JSONDecoder().decode(RepositorySnapshotCachePayload.self, from: payloadData)

    let restored = payload.restoreRepositories { path in
      path == "/tmp/repo" || path == "/tmp/repo/.worktrees/feature"
    }

    #expect(restored?.first?.worktrees.map(\.name) == ["feature"])
  }

  @Test func repositorySnapshotPayloadRejectsMissingWorktreePath() {
    let repoRoot = "/tmp/repo"
    let worktree = Worktree(
      id: "\(repoRoot)/main",
      name: "main",
      detail: ".",
      workingDirectory: URL(fileURLWithPath: "\(repoRoot)/main"),
      repositoryRootURL: URL(fileURLWithPath: repoRoot)
    )
    let repository = Repository(
      id: repoRoot,
      rootURL: URL(fileURLWithPath: repoRoot),
      name: "repo",
      worktrees: IdentifiedArray(uniqueElements: [worktree])
    )

    let payload = RepositorySnapshotCachePayload(repositories: [repository])
    let restored = payload.restoreRepositories { path in
      path == repoRoot
    }

    #expect(restored == nil)
  }

  @Test func repositorySnapshotPayloadRejectsTooManyRepositories() {
    let repositories = (0..<RepositorySnapshotCachePayload.maxRepositories + 1).map { index in
      Repository(
        id: "/tmp/repo-\(index)",
        rootURL: URL(fileURLWithPath: "/tmp/repo-\(index)"),
        name: "repo-\(index)",
        worktrees: IdentifiedArray()
      )
    }

    let payload = RepositorySnapshotCachePayload(repositories: repositories)
    let restored = payload.restoreRepositories { _ in true }

    #expect(restored == nil)
  }

  @Test func repositorySnapshotPayloadRejectsTooManyWorktreesPerRepository() {
    let repoRoot = "/tmp/repo"
    let worktrees = (0..<RepositorySnapshotCachePayload.maxWorktreesPerRepository + 1).map { index in
      Worktree(
        id: "\(repoRoot)/wt-\(index)",
        name: "wt-\(index)",
        detail: ".",
        workingDirectory: URL(fileURLWithPath: "\(repoRoot)/wt-\(index)"),
        repositoryRootURL: URL(fileURLWithPath: repoRoot)
      )
    }
    let repository = Repository(
      id: repoRoot,
      rootURL: URL(fileURLWithPath: repoRoot),
      name: "repo",
      worktrees: IdentifiedArray(uniqueElements: worktrees)
    )

    let payload = RepositorySnapshotCachePayload(repositories: [repository])
    let restored = payload.restoreRepositories { _ in true }

    #expect(restored == nil)
  }

  @Test func repositorySnapshotPayloadRoundTripsPlainRepositories() {
    let repository = Repository(
      id: "/tmp/folder",
      rootURL: URL(fileURLWithPath: "/tmp/folder"),
      name: "folder",
      kind: .plain,
      worktrees: IdentifiedArray()
    )

    let payload = RepositorySnapshotCachePayload(repositories: [repository])
    let restored = payload.restoreRepositories { path in
      path == "/tmp/folder"
    }

    #expect(restored == [repository])
  }
}
