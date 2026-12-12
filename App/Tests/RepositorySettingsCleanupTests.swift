import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import Testing

@testable import Prowl

struct RepositorySettingsCleanupTests {
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  private func makeDirectory(_ name: String, in root: URL, changedDaysAgo days: Double) throws -> URL {
    let fileManager = FileManager.default
    let directory = root.appending(path: name, directoryHint: .isDirectory)
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appending(path: "prowl.json")
    try Data("{}".utf8).write(to: file)
    let date = now.addingTimeInterval(-days * 24 * 60 * 60)
    try fileManager.setAttributes([.modificationDate: date], ofItemAtPath: file.path(percentEncoded: false))
    try fileManager.setAttributes([.modificationDate: date], ofItemAtPath: directory.path(percentEncoded: false))
    return directory
  }

  @Test func onlyOldFoldersThatNoRepositoryUsesAreStale() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "repo-cleanup-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let known = RepositoryLocation.local(URL(filePath: "/Projects/App", directoryHint: .isDirectory))
    let knownName = ProwlPaths.repositorySettingsDirectory(for: known).lastPathComponent

    _ = try makeDirectory(knownName, in: root, changedDaysAgo: 400)
    // The folder of earlier builds, which Prowl still reads for this repository.
    _ = try makeDirectory("App", in: root, changedDaysAgo: 400)
    let stale = try makeDirectory("codex-probe", in: root, changedDaysAgo: 31)
    // The user removed this repository a short time ago, and can add it again.
    _ = try makeDirectory("removed-last-week", in: root, changedDaysAgo: 7)
    try Data().write(to: root.appending(path: "a-file"))

    let result = RepositorySettingsCleanup.staleDirectories(in: root, knownLocations: [known], now: now)

    #expect(result.map(\.lastPathComponent) == [stale.lastPathComponent])
  }

  @Test func newFileInAnOldFolderKeepsIt() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "repo-cleanup-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try makeDirectory("old", in: root, changedDaysAgo: 100)
    let icon = directory.appending(path: "icons/icon.png")
    try FileManager.default.createDirectory(at: icon.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: icon)
    try FileManager.default.setAttributes(
      [.modificationDate: now], ofItemAtPath: icon.path(percentEncoded: false))

    #expect(RepositorySettingsCleanup.staleDirectories(in: root, knownLocations: [], now: now).isEmpty)
  }

  @Test(.dependencies) func firstLiveLoadStartsTheCleanupOneTime() async {
    let root = URL(fileURLWithPath: "/tmp/cleanup-repo")
    let repository = Repository(id: root.path, rootURL: root, name: "cleanup-repo", kind: .plain, worktrees: [])
    let hidden = PersistedRepositoryEntry(path: "/tmp/stored-only", kind: .git)
    let calls = LockIsolated<[[RepositoryLocation]]>([])
    let store = TestStore(initialState: RepositoriesFeature.State()) {
      RepositoriesFeature()
    } withDependencies: {
      $0[RepositorySettingsCleanupClient.self].removeStaleDirectories = { locations in
        calls.withValue { $0.append(locations) }
      }
      $0[RepositoryPersistenceClient.self].loadRepositoryEntries = { [hidden] }
    }
    store.exhaustivity = .off

    // A normal launch shows the snapshot of the last launch first. That is not a live load.
    await store.send(.repositorySnapshotLoaded([repository]))
    await store.finish()
    #expect(calls.value.isEmpty)

    await store.send(.repositoriesLoaded([repository], failures: [], roots: [repository.location], animated: false))
    await store.finish()
    await store.send(.repositoriesLoaded([repository], failures: [], roots: [repository.location], animated: false))
    await store.finish()

    #expect(calls.value.count == 1)
    #expect(calls.value.first?.contains(repository.location) == true)
    // A stored entry that the app does not show keeps its settings too.
    #expect(calls.value.first?.contains(hidden.location) == true)
  }
}
