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
  /// A folder stays for this time after Prowl first finds that no repository uses it. A
  /// repository that the user removed from the sidebar can come back, and its scripts must be
  /// there then.
  static let minimumAge: TimeInterval = 30 * 24 * 60 * 60

  /// The file that records when Prowl first found the folder unused. Its modification date is
  /// that time. The folder of a removed repository does not change at removal, so the age of
  /// its contents does not tell when it became unused.
  static let unusedMarkerName = ".prowl-unused-since"

  /// The folders in `directory` that no known location can read, that were unused for
  /// `minimumAge`, and that did not change in that time. An unused folder without a marker gets
  /// one, and a used folder loses its marker.
  static func staleDirectories(
    in directory: URL,
    knownLocations: [RepositoryLocation],
    now: Date,
    minimumAge: TimeInterval = minimumAge,
    fileManager: FileManager = .default
  ) -> [URL] {
    // No known repository is not a normal state: the stored lists could not be read.
    guard !knownLocations.isEmpty else { return [] }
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
      guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
      let marker = entry.appending(path: unusedMarkerName, directoryHint: .notDirectory)
      if usedNames.contains(entry.lastPathComponent) {
        if fileManager.fileExists(atPath: marker.path(percentEncoded: false)) {
          try? fileManager.removeItem(at: marker)
        }
        return false
      }
      guard let unusedSince = unusedSince(marker: marker, now: now, fileManager: fileManager),
        let lastChange = lastChange(in: entry, fileManager: fileManager)
      else { return false }
      return now.timeIntervalSince(unusedSince) >= minimumAge && now.timeIntervalSince(lastChange) >= minimumAge
    }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }
  }

  /// The date of the marker. Without one, writes it with the date `now`. `nil` when the marker
  /// cannot be read or written: such a folder is not removed.
  private static func unusedSince(marker: URL, now: Date, fileManager: FileManager) -> Date? {
    let path = marker.path(percentEncoded: false)
    if fileManager.fileExists(atPath: path) {
      return try? marker.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
    guard fileManager.createFile(atPath: path, contents: Data()) else { return nil }
    try? fileManager.setAttributes([.modificationDate: now], ofItemAtPath: path)
    return now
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
