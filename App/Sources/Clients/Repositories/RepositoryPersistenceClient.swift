import ComposableArchitecture
import Foundation
import Sharing

struct RepositoryPersistenceClient {
  var loadRepositoryEntries: @Sendable () async -> [PersistedRepositoryEntry]
  /// Throws when the file cannot be written. The saved list then stays as it was.
  var saveRepositoryEntries: @Sendable ([PersistedRepositoryEntry]) async throws -> Void
  var loadRoots: @Sendable () async -> [String]
  var saveRoots: @Sendable ([String]) async -> Void
  var loadPinnedWorktreeIDs: @Sendable () async -> [Worktree.ID]
  var savePinnedWorktreeIDs: @Sendable ([Worktree.ID]) async -> Void
  var loadArchivedWorktrees: @Sendable () async -> [ArchivedWorktree]
  var saveArchivedWorktrees: @Sendable ([ArchivedWorktree]) async -> Void
  var loadSidebarLayout: @Sendable () async -> SidebarLayout
  var saveSidebarLayout: @Sendable (SidebarLayout) async -> Void
  var loadWorktreeOrderByRepository: @Sendable () async -> [Repository.ID: [Worktree.ID]]
  var saveWorktreeOrderByRepository: @Sendable ([Repository.ID: [Worktree.ID]]) async -> Void
  var loadLastFocusedWorktreeID: @Sendable () async -> Worktree.ID?
  var saveLastFocusedWorktreeID: @Sendable (Worktree.ID?) async -> Void
  var loadRepositorySnapshot: @Sendable () async -> [Repository]?
  var saveRepositorySnapshot: @Sendable ([Repository]) async -> Void
}

extension RepositoryPersistenceClient: DependencyKey {
  static let liveValue: RepositoryPersistenceClient = {
    return RepositoryPersistenceClient(
      loadRepositoryEntries: {
        @Shared(.repositoryEntries) var entries: [PersistedRepositoryEntry]
        return entries
      },
      saveRepositoryEntries: { entries in
        @Shared(.repositoryEntries) var sharedEntries: [PersistedRepositoryEntry]
        let previous = sharedEntries
        $sharedEntries.withLock {
          $0 = entries
        }
        do {
          try await $sharedEntries.save()
        } catch {
          // A later read must not show a change that the file does not have.
          $sharedEntries.withLock {
            $0 = previous
          }
          throw error
        }
      },
      loadRoots: {
        @Shared(.repositoryEntries) var entries: [PersistedRepositoryEntry]
        return entries.map(\.path)
      },
      saveRoots: { roots in
        @Shared(.repositoryEntries) var sharedEntries: [PersistedRepositoryEntry]
        let entries = RepositoryIDNormalizer.normalizeRoots(roots).map {
          PersistedRepositoryEntry(path: $0, kind: .git)
        }
        $sharedEntries.withLock {
          $0 = entries
        }
      },
      loadPinnedWorktreeIDs: {
        @Shared(.pinnedWorktreeIDs) var pinned: [Worktree.ID]
        return pinned
      },
      savePinnedWorktreeIDs: { ids in
        @Shared(.pinnedWorktreeIDs) var sharedPinned: [Worktree.ID]
        $sharedPinned.withLock {
          $0 = ids
        }
      },
      loadArchivedWorktrees: {
        @Shared(.appStorage("archivedWorktrees")) var archived: [ArchivedWorktree] = []
        if !archived.isEmpty {
          return normalizeArchivedWorktrees(archived)
        }
        // One-time migration from legacy format
        @Shared(.appStorage("archivedWorktreeIDs")) var legacyArchived: [Worktree.ID] = []
        let legacyIDs = RepositoryIDNormalizer.normalize(legacyArchived)
        guard !legacyIDs.isEmpty else { return [] }
        let now = Date()
        let migrated = legacyIDs.map { ArchivedWorktree(id: $0, archivedAt: now) }
        $archived.withLock { $0 = migrated }
        $legacyArchived.withLock { $0 = [] }
        return migrated
      },
      saveArchivedWorktrees: { worktrees in
        @Shared(.appStorage("archivedWorktrees")) var sharedArchived: [ArchivedWorktree] = []
        let normalized = normalizeArchivedWorktrees(worktrees)
        $sharedArchived.withLock {
          $0 = normalized
        }
      },
      loadSidebarLayout: {
        @Shared(.sidebarLayout) var layout: SidebarLayout
        return layout
      },
      saveSidebarLayout: { layout in
        @Shared(.sidebarLayout) var sharedLayout: SidebarLayout
        $sharedLayout.withLock {
          $0 = layout
        }
      },
      loadWorktreeOrderByRepository: {
        @Shared(.appStorage("worktreeOrderByRepository")) var order: [Repository.ID: [Worktree.ID]] = [:]
        return RepositoryOrderNormalizer.normalizeWorktreeOrderByRepository(order)
      },
      saveWorktreeOrderByRepository: { order in
        @Shared(.appStorage("worktreeOrderByRepository")) var sharedOrder: [Repository.ID: [Worktree.ID]] = [:]
        let normalized = RepositoryOrderNormalizer.normalizeWorktreeOrderByRepository(order)
        $sharedOrder.withLock {
          $0 = normalized
        }
      },
      loadLastFocusedWorktreeID: {
        @Shared(.appStorage("lastFocusedWorktreeID")) var lastFocused: Worktree.ID?
        return lastFocused
      },
      saveLastFocusedWorktreeID: { id in
        @Shared(.appStorage("lastFocusedWorktreeID")) var sharedLastFocused: Worktree.ID?
        $sharedLastFocused.withLock {
          $0 = id
        }
      },
      loadRepositorySnapshot: {
        let snapshotURL = ProwlPaths.repositorySnapshotURL
        guard let data = try? Data(contentsOf: snapshotURL) else {
          return nil
        }
        guard !data.isEmpty else {
          discardRepositorySnapshot(at: snapshotURL)
          return nil
        }
        guard data.count <= RepositorySnapshotCachePayload.maxSnapshotFileBytes else {
          repositoryPersistenceLogger.warning("Repository snapshot exceeded size fuse and was reset")
          discardRepositorySnapshot(at: snapshotURL)
          return nil
        }
        let decoder = JSONDecoder()
        do {
          let payload = try await MainActor.run {
            try decoder.decode(RepositorySnapshotCachePayload.self, from: data)
          }
          guard
            let repositories = await MainActor.run(
              resultType: [Repository]?.self,
              body: {
                payload.restoreRepositories(
                  pathExists: { FileManager.default.fileExists(atPath: $0) }
                )
              }
            )
          else {
            discardRepositorySnapshot(at: snapshotURL)
            return nil
          }
          return repositories
        } catch {
          repositoryPersistenceLogger.warning(
            "Unable to decode repository snapshot cache", error: error
          )
          discardRepositorySnapshot(at: snapshotURL)
          return nil
        }
      },
      saveRepositorySnapshot: { repositories in
        let snapshotURL = ProwlPaths.repositorySnapshotURL
        guard !repositories.isEmpty else {
          discardRepositorySnapshot(at: snapshotURL)
          return
        }
        do {
          try FileManager.default.createDirectory(
            at: ProwlPaths.cacheDirectory,
            withIntermediateDirectories: true
          )
          let encoder = JSONEncoder()
          encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
          let payload = await MainActor.run {
            RepositorySnapshotCachePayload(repositories: repositories)
          }
          let data = try await MainActor.run {
            try encoder.encode(payload)
          }
          guard data.count <= RepositorySnapshotCachePayload.maxSnapshotFileBytes else {
            repositoryPersistenceLogger.warning("Repository snapshot exceeded size fuse and was skipped")
            return
          }
          try data.write(to: snapshotURL, options: .atomic)
        } catch {
          repositoryPersistenceLogger.warning(
            "Unable to write repository snapshot cache", error: error
          )
        }
      }
    )
  }()
  static let testValue = RepositoryPersistenceClient(
    loadRepositoryEntries: { [] },
    saveRepositoryEntries: { _ in },
    loadRoots: { [] },
    saveRoots: { _ in },
    loadPinnedWorktreeIDs: { [] },
    savePinnedWorktreeIDs: { _ in },
    loadArchivedWorktrees: { [] },
    saveArchivedWorktrees: { _ in },
    loadSidebarLayout: { SidebarLayout() },
    saveSidebarLayout: { _ in },
    loadWorktreeOrderByRepository: { [:] },
    saveWorktreeOrderByRepository: { _ in },
    loadLastFocusedWorktreeID: { nil },
    saveLastFocusedWorktreeID: { _ in },
    loadRepositorySnapshot: { nil },
    saveRepositorySnapshot: { _ in }
  )
}

extension RepositoryPersistenceClient {
  /// Reads the saved repository entries, changes them and saves the result as one step.
  /// Each change of the saved list goes through here. Without it, two changes that overlap
  /// read the same list, and the later save drops the other change (docs-ai 099 A2).
  /// `change` returns nil to keep the list as it is. The app has one saved list, so it has one
  /// lane; a test can give its own. When the save fails, the update has the list as it was
  /// and the error.
  func updateRepositoryEntries(
    lane: RepositoryEntriesLane = .shared,
    _ change: @escaping @Sendable ([PersistedRepositoryEntry]) -> [PersistedRepositoryEntry]?
  ) async -> RepositoryEntriesUpdate {
    let load = loadRepositoryEntries
    let save = saveRepositoryEntries
    return await lane.run {
      let previous = await load()
      guard let entries = change(previous), entries != previous else {
        return RepositoryEntriesUpdate(previous: previous, entries: previous)
      }
      do {
        try await save(entries)
      } catch {
        return RepositoryEntriesUpdate(previous: previous, entries: previous, saveError: error.localizedDescription)
      }
      return RepositoryEntriesUpdate(previous: previous, entries: entries)
    }
  }
}

nonisolated struct RepositoryEntriesUpdate: Equatable, Sendable {
  /// The saved list before the change.
  let previous: [PersistedRepositoryEntry]
  /// The saved list after the change.
  let entries: [PersistedRepositoryEntry]
  /// Why the save failed, when it failed.
  var saveError: String?
}

/// Runs one change of the saved repository list at a time, in the order the changes arrive.
/// A change runs to its end also when its caller is cancelled, so that no save stops
/// halfway.
actor RepositoryEntriesLane {
  static let shared = RepositoryEntriesLane()

  init() {}

  private var tail: Task<Void, Never>?

  func run<Value: Sendable>(_ operation: @escaping @Sendable () async -> Value) async -> Value {
    let previous = tail
    let task = Task<Value, Never> {
      await previous?.value
      return await operation()
    }
    tail = Task { _ = await task.value }
    return await task.value
  }
}

extension DependencyValues {
  var repositoryPersistence: RepositoryPersistenceClient {
    get { self[RepositoryPersistenceClient.self] }
    set { self[RepositoryPersistenceClient.self] = newValue }
  }
}

private nonisolated let repositoryPersistenceLogger = ProwlLogger("Repositories")

private nonisolated func discardRepositorySnapshot(at url: URL) {
  guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
    return
  }
  do {
    try FileManager.default.removeItem(at: url)
  } catch {
    repositoryPersistenceLogger.warning(
      "Unable to remove repository snapshot cache", error: error
    )
  }
}

nonisolated struct RepositorySnapshotCachePayload: Codable, Equatable, Sendable {
  /// Version 3 (docs-ai 084 B2): repositories and worktrees are stored by location ID. A
  /// local location's ID is its path, so a version 2 snapshot reads the same way.
  nonisolated static let currentVersion = 3
  nonisolated static let readableVersions = 2...3
  nonisolated static let maxSnapshotFileBytes = 2 * 1024 * 1024
  nonisolated static let maxRepositories = 256
  nonisolated static let maxWorktreesPerRepository = 512

  let version: Int
  let repositories: [SnapshotRepository]

  init(repositories: [Repository]) {
    version = Self.currentVersion
    self.repositories = repositories.map { SnapshotRepository(repository: $0) }
  }

  func restoreRepositories(
    pathExists: @Sendable (String) -> Bool
  ) -> [Repository]? {
    guard Self.readableVersions.contains(version), !repositories.isEmpty else {
      return nil
    }
    guard repositories.count <= Self.maxRepositories else {
      return nil
    }

    // One repository that cannot be restored still discards the whole snapshot. A partial
    // snapshot would prune the left-out repository's pins, archives and order on load, and
    // spend the one-time restore of the last focused worktree (docs-ai 084 018).
    var restored: [Repository] = []
    restored.reserveCapacity(repositories.count)
    for repository in repositories {
      guard let restoredRepository = repository.restore(pathExists: pathExists) else {
        return nil
      }
      restored.append(restoredRepository)
    }
    return restored
  }
}

extension RepositorySnapshotCachePayload {
  nonisolated struct SnapshotRepository: Codable, Equatable, Sendable {
    /// The repository's location ID: a local path, or an encoded remote location.
    let rootPath: String
    let name: String
    let kind: Repository.Kind
    let worktrees: [SnapshotWorktree]
    let workspace: ProjectWorkspace?

    init(repository: Repository) {
      rootPath = repository.location.id
      name = repository.name
      kind = repository.kind
      worktrees = repository.worktrees.map { SnapshotWorktree(worktree: $0) }
      workspace = repository.workspace
    }

    /// Nil when the repository cannot be restored: a local folder that is gone, a worktree
    /// that is gone, or a stored value that does not decode. Remote locations are not
    /// checked on this Mac, so they never fail on a missing local path; their host reloads
    /// them.
    func restore(
      pathExists: @Sendable (String) -> Bool
    ) -> Repository? {
      if RepositoryLocation.hasRemoteForm(rootPath) {
        return restoreRemote()
      }
      guard let normalizedRootPath = normalizePath(rootPath), pathExists(normalizedRootPath) else {
        return nil
      }
      guard worktrees.count <= RepositorySnapshotCachePayload.maxWorktreesPerRepository else {
        return nil
      }

      let rootURL = URL(fileURLWithPath: normalizedRootPath).standardizedFileURL
      var restoredWorktrees: [Worktree] = []
      restoredWorktrees.reserveCapacity(worktrees.count)

      for worktree in worktrees {
        guard
          let restoredWorktree = worktree.restore(
            repositoryRootURL: rootURL,
            pathExists: pathExists
          )
        else {
          return nil
        }
        restoredWorktrees.append(restoredWorktree)
      }

      let repositoryName = name.trimmingCharacters(in: .whitespacesAndNewlines)
      return Repository(
        id: normalizedRootPath,
        rootURL: rootURL,
        name: repositoryName.isEmpty ? Repository.name(for: rootURL) : repositoryName,
        kind: kind,
        worktrees: IdentifiedArray(restoredWorktrees, uniquingIDsWith: { current, _ in current }),
        workspace: workspace?.normalized(relativeTo: rootURL)
      )
    }

    private func restoreRemote() -> Repository? {
      guard let location = RepositoryLocation(id: rootPath), case .remote(let hostProfileID, _) = location,
        worktrees.count <= RepositorySnapshotCachePayload.maxWorktreesPerRepository
      else { return nil }
      var restoredWorktrees: [Worktree] = []
      for worktree in worktrees {
        // A remote repository's worktrees live on the same host.
        guard let worktreeLocation = RepositoryLocation(id: worktree.workingDirectoryPath),
          case .remote(hostProfileID, _) = worktreeLocation
        else { return nil }
        restoredWorktrees.append(
          Worktree(
            name: worktree.name, detail: worktree.detail, location: worktreeLocation, repositoryLocation: location,
            createdAt: worktree.createdAt))
      }
      let repositoryName = name.trimmingCharacters(in: .whitespacesAndNewlines)
      return Repository(
        location: location,
        name: repositoryName.isEmpty ? Repository.name(for: location) : repositoryName,
        kind: kind,
        worktrees: IdentifiedArray(restoredWorktrees, uniquingIDsWith: { current, _ in current })
      )
    }
  }

  nonisolated struct SnapshotWorktree: Codable, Equatable, Sendable {
    let name: String
    let detail: String
    /// The worktree's location ID: a local path, or an encoded remote location.
    let workingDirectoryPath: String
    let createdAt: Date?

    init(worktree: Worktree) {
      name = worktree.name
      detail = worktree.detail
      workingDirectoryPath = worktree.location.id
      createdAt = worktree.createdAt
    }

    func restore(
      repositoryRootURL: URL,
      pathExists: @Sendable (String) -> Bool
    ) -> Worktree? {
      guard let normalizedPath = normalizePath(workingDirectoryPath), pathExists(normalizedPath) else {
        return nil
      }

      let worktreeURL = URL(fileURLWithPath: normalizedPath).standardizedFileURL
      return Worktree(
        id: normalizedPath,
        name: name,
        detail: detail,
        workingDirectory: worktreeURL,
        repositoryRootURL: repositoryRootURL,
        createdAt: createdAt
      )
    }
  }
}

extension RepositoryPersistenceClient {
  /// Whether the saved archived list has the worktree. It only reads: it does not migrate
  /// the list of an earlier build. `saveArchivedWorktrees` writes that list, so this is the
  /// proof of a save for each archive, of the app and of the CLI.
  nonisolated static func savedArchivedListContains(_ worktreeID: Worktree.ID) -> Bool {
    @Shared(.appStorage("archivedWorktrees")) var archived: [ArchivedWorktree] = []
    // The save keeps normalized ids.
    guard let id = RepositoryIDNormalizer.normalize(worktreeID, resolvingSymlinks: true) else { return false }
    return archived.contains { $0.id == id }
  }
}

private nonisolated func normalizeArchivedWorktrees(_ worktrees: [ArchivedWorktree]) -> [ArchivedWorktree] {
  var seen = Set<Worktree.ID>()
  var result: [ArchivedWorktree] = []
  result.reserveCapacity(worktrees.count)
  for entry in worktrees {
    guard let normalized = RepositoryIDNormalizer.normalize(entry.id, resolvingSymlinks: true),
      seen.insert(normalized).inserted
    else {
      continue
    }
    result.append(ArchivedWorktree(id: normalized, archivedAt: entry.archivedAt, identity: entry.identity))
  }
  return result
}

private nonisolated func normalizePath(_ path: String) -> String? {
  PathPolicy.normalizePath(path)
}

nonisolated enum RepositoryOrderNormalizer {
  static func normalizeRepositoryIDs(_ ids: [Repository.ID]) -> [Repository.ID] {
    RepositoryIDNormalizer.normalize(ids)
  }

  static func normalizeWorktreeOrderByRepository(
    _ order: [Repository.ID: [Worktree.ID]]
  ) -> [Repository.ID: [Worktree.ID]] {
    var normalized: [Repository.ID: [Worktree.ID]] = [:]
    for (repoID, worktreeIDs) in order {
      guard let normalizedRepoID = normalizeKey(repoID) else { continue }
      let normalizedWorktreeIDs = RepositoryIDNormalizer.normalize(worktreeIDs)
      guard !normalizedWorktreeIDs.isEmpty else { continue }
      if var existing = normalized[normalizedRepoID] {
        for id in normalizedWorktreeIDs where !existing.contains(id) {
          existing.append(id)
        }
        normalized[normalizedRepoID] = existing
      } else {
        normalized[normalizedRepoID] = normalizedWorktreeIDs
      }
    }
    return normalized
  }

  /// Local keys keep their own normalization (no tilde expansion, the trailing
  /// slash kept); other IDs are kept as stored.
  private static func normalizeKey(_ key: String) -> String? {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard RepositoryLocation.isLocalPathForm(key) else { return key }
    return URL(fileURLWithPath: trimmed)
      .standardizedFileURL
      .path(percentEncoded: false)
  }
}
