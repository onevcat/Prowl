import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import Testing

@testable import Prowl

struct RepositorySettingsCleanupTests {
  // A marker write changes the date of its folder to the wall clock, so `now` is the wall clock.
  private let now = Date()
  private let day: TimeInterval = 24 * 60 * 60
  private let known = RepositoryLocation.local(URL(filePath: "/Projects/App", directoryHint: .isDirectory))

  private func makeRoot() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "repo-cleanup-\(UUID().uuidString)")
  }

  private func makeDirectory(_ name: String, in root: URL, changedDaysAgo days: Double) throws -> URL {
    let fileManager = FileManager.default
    let directory = root.appending(path: name, directoryHint: .isDirectory)
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appending(path: "prowl.json")
    try Data("{}".utf8).write(to: file)
    let date = now.addingTimeInterval(-days * day)
    try fileManager.setAttributes([.modificationDate: date], ofItemAtPath: file.path(percentEncoded: false))
    try fileManager.setAttributes([.modificationDate: date], ofItemAtPath: directory.path(percentEncoded: false))
    return directory
  }

  private func hasMarker(_ directory: URL) -> Bool {
    FileManager.default.fileExists(
      atPath: directory.appending(path: RepositorySettingsCleanup.unusedMarkerName).path(percentEncoded: false))
  }

  private func stale(in root: URL, known: [RepositoryLocation], daysLater days: Double = 0) -> [String] {
    RepositorySettingsCleanup.staleDirectories(
      in: root, knownLocations: known, now: now.addingTimeInterval(days * day)
    ).map(\.lastPathComponent)
  }

  @Test func anUnusedFolderStaysForThirtyDaysAfterProwlFindsIt() throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    // The user removed this repository today. Its settings did not change for a long time.
    let removed = try makeDirectory("removed-today", in: root, changedDaysAgo: 400)

    #expect(stale(in: root, known: [known]).isEmpty)
    #expect(hasMarker(removed))
    #expect(stale(in: root, known: [known], daysLater: 29).isEmpty)
    #expect(stale(in: root, known: [known], daysLater: 31) == [removed.lastPathComponent])
  }

  @Test func foldersThatARepositoryUsesStayAndLoseTheirMarker() throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let knownName = ProwlPaths.repositorySettingsDirectory(for: known).lastPathComponent
    let current = try makeDirectory(knownName, in: root, changedDaysAgo: 400)
    // The folder of earlier builds, which Prowl still reads for this repository.
    let legacy = try makeDirectory("App", in: root, changedDaysAgo: 400)
    try Data("{}".utf8).write(to: root.appending(path: "a-file"))

    // The repository was removed, and comes back after 20 days.
    #expect(stale(in: root, known: [.local(URL(filePath: "/Projects/Other"))]).isEmpty)
    #expect(hasMarker(current) && hasMarker(legacy))
    #expect(stale(in: root, known: [known], daysLater: 20).isEmpty)
    #expect(!hasMarker(current) && !hasMarker(legacy))
    #expect(stale(in: root, known: [known], daysLater: 400).isEmpty)
  }

  @Test func newFileInAnUnusedFolderKeepsIt() throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try makeDirectory("old", in: root, changedDaysAgo: 100)
    #expect(stale(in: root, known: [known]).isEmpty)
    let icon = directory.appending(path: "icons/icon.png")
    try FileManager.default.createDirectory(at: icon.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: icon)
    try FileManager.default.setAttributes(
      [.modificationDate: now.addingTimeInterval(20 * day)], ofItemAtPath: icon.path(percentEncoded: false))

    #expect(stale(in: root, known: [known], daysLater: 31).isEmpty)
    #expect(stale(in: root, known: [known], daysLater: 51) == ["old"])
  }

  @Test func noKnownRepositoryRemovesAndMarksNothing() throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try makeDirectory("old", in: root, changedDaysAgo: 400)

    #expect(stale(in: root, known: []).isEmpty)
    #expect(!hasMarker(directory))
  }

  @Test(.dependencies) func liveLoadStartsTheCleanupButTheSnapshotDoesNot() async {
    let root = URL(fileURLWithPath: "/tmp/cleanup-repo")
    let repository = Repository(id: root.path, rootURL: root, name: "cleanup-repo", kind: .plain, worktrees: [])
    let calls = LockIsolated<[[RepositoryLocation]]>([])
    let store = TestStore(initialState: RepositoriesFeature.State()) {
      RepositoriesFeature()
    } withDependencies: {
      $0[RepositorySettingsCleanupClient.self].removeStaleDirectories = { locations in
        calls.withValue { $0.append(locations) }
      }
    }
    store.exhaustivity = .off

    // A normal launch shows the snapshot of the last launch first. Its list can be old, so
    // it must not start the cleanup.
    await store.send(.repositorySnapshotLoaded([repository]))
    await store.finish()
    #expect(calls.value.isEmpty)

    await store.send(.repositoriesLoaded([repository], failures: [], roots: [repository.location], animated: false))
    await store.finish()

    #expect(calls.value.count == 1)
    #expect(calls.value.first?.contains(repository.location) == true)
  }
}
