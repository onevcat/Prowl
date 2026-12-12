import ComposableArchitecture
import Foundation

/// Removes the per-repository settings folders in `~/.prowl/repo/` that no repository uses.
/// Each repository that the user adds gets a folder there, and nothing removed it: temporary
/// repositories left one folder each for ever.
nonisolated struct RepositorySettingsCleanupClient: Sendable {
  /// Moves the stale folders to the Trash. `knownLocations` are the repositories of the app
  /// after a live load. The live client does the work at the first call of a launch only.
  var removeStaleDirectories: @Sendable (_ knownLocations: [RepositoryLocation]) async -> Void
}

nonisolated extension RepositorySettingsCleanupClient: DependencyKey {
  private static let didRun = LockIsolated(false)

  static var liveValue: RepositorySettingsCleanupClient {
    RepositorySettingsCleanupClient(removeStaleDirectories: { knownLocations in
      let isFirstCall = didRun.withValue { didRun in
        defer { didRun = true }
        return !didRun
      }
      guard isFirstCall else { return }
      // The stored entries include the remote folders that are hidden while remote folders
      // are off. The app does not load them, but they keep their settings.
      let stored = await RepositoryPersistenceClient.liveValue.loadRepositoryEntries().map(\.location)
      let fileManager = FileManager.default
      let stale = RepositorySettingsCleanup.staleDirectories(
        in: ProwlPaths.repositorySettingsDirectory, knownLocations: knownLocations + stored, now: Date())
      for directory in stale {
        do {
          try fileManager.trashItem(at: directory, resultingItemURL: nil)
        } catch {
          ProwlLogger("Settings").warning("Unable to remove a stale repository settings folder.", error: error)
        }
      }
    })
  }

  static var testValue: RepositorySettingsCleanupClient {
    RepositorySettingsCleanupClient(removeStaleDirectories: { _ in })
  }

  static var previewValue: RepositorySettingsCleanupClient { testValue }
}

nonisolated enum RepositorySettingsCleanup {
  /// A folder stays for this time after its last change. A repository that the user removed
  /// from the sidebar can come back, and its scripts must be there then.
  static let minimumAge: TimeInterval = 30 * 24 * 60 * 60

  /// The folders in `directory` that no known location can read, and that did not change
  /// for `minimumAge`.
  static func staleDirectories(
    in directory: URL,
    knownLocations: [RepositoryLocation],
    now: Date,
    minimumAge: TimeInterval = minimumAge,
    fileManager: FileManager = .default
  ) -> [URL] {
    var usedNames: Set<String> = []
    for location in knownLocations {
      usedNames.insert(ProwlPaths.repositorySettingsDirectory(for: location).lastPathComponent)
      // The folder of earlier builds has the name of the repository only. Prowl still reads
      // settings and icons from it.
      for legacy in ProwlPaths.legacyRepositorySettingsURLs(for: location) {
        usedNames.insert(legacy.deletingLastPathComponent().lastPathComponent)
      }
    }
    guard
      let entries = try? fileManager.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [])
    else { return [] }
    return entries.filter { entry in
      guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
        !usedNames.contains(entry.lastPathComponent),
        let lastChange = lastChange(in: entry, fileManager: fileManager)
      else { return false }
      return now.timeIntervalSince(lastChange) >= minimumAge
    }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }
  }

  /// The newest modification date of the folder and of all that is in it. `nil` when a date
  /// cannot be read: such a folder is not removed.
  private static func lastChange(in directory: URL, fileManager: FileManager) -> Date? {
    guard var newest = try? directory.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
      let enumerator = fileManager.enumerator(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
    else { return nil }
    for case let url as URL in enumerator {
      guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
      else { return nil }
      newest = max(newest, date)
    }
    return newest
  }
}
