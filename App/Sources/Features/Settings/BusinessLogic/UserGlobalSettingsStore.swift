import Foundation

nonisolated enum UserGlobalSettingsStoreError: Error, Equatable {
  /// A save changed data that belongs to files that Prowl could not read. Those files stay
  /// as they are; all other changes are saved.
  case unreadableFiles([URL])
  /// The file in a profile folder is for a different profile.
  case profileIDMismatch
}

/// Keeps `UserGlobalSettings` as split files (docs-ai 101): the portable files in
/// `~/.prowl/config/`, and the data for this Mac only in `global.local.json`.
///
/// Rules that make the portable folder safe to sync:
/// - A save writes only the files whose content changed since the last load or save, so an
///   edit to one profile does not replace a file that a pull changed.
/// - A profile folder is removed only when the store loaded that profile.
/// - A file that cannot be read is never written and never removed.
nonisolated final class UserGlobalSettingsStore: @unchecked Sendable {
  private let layout: UserGlobalSettingsLayout
  private let storage: SettingsFileStorage
  private let lock = NSLock()
  /// A failed migration blocks saves until a load succeeds (docs-ai 080).
  private var loadFailure: (any Error)?
  private var isLoaded = false
  /// The content of each file that agrees with the last loaded or saved value.
  private var baseline: [URL: Data] = [:]
  /// Files that exist but could not be read.
  private var unreadable: Set<URL> = []
  /// The folder name of each loaded profile. A folder that the user renamed by hand keeps
  /// its name.
  private var directoryNames: [UUID: String] = [:]

  init(layout: UserGlobalSettingsLayout, storage: SettingsFileStorage) {
    self.layout = layout
    self.storage = storage
  }

  func load(initialValue: UserGlobalSettings) throws -> UserGlobalSettings {
    try lock.withLock {
      do {
        let value = try loadLocked(initialValue: initialValue)
        loadFailure = nil
        return value
      } catch {
        loadFailure = error
        isLoaded = false
        throw error
      }
    }
  }

  func save(_ value: UserGlobalSettings) throws {
    try lock.withLock {
      // A transient load failure can clear before automatic seeding saves.
      // Only an explicit successful load can replace the in-memory defaults.
      if let loadFailure { throw loadFailure }
      if !isLoaded {
        _ = try loadLocked(initialValue: value)
      }
      try saveLocked(value.normalized())
    }
  }

  // MARK: - Load

  private func loadLocked(initialValue: UserGlobalSettings) throws -> UserGlobalSettings {
    baseline = [:]
    unreadable = []
    directoryNames = [:]
    if try StrictSettingsRead.data(at: layout.profilesIndexURL, load: storage.load) == nil {
      try migrate(initialValue: initialValue)
    }
    let value = try readSplitFiles()
    baseline = try files(for: value)
    isLoaded = true
    return value
  }

  /// Writes the split files from the single file of earlier builds. The index is the last
  /// file, so an incomplete migration runs again. The source is not changed.
  private func migrate(initialValue: UserGlobalSettings) throws {
    var source = initialValue.normalized()
    for candidate in layout.legacyURLs {
      guard let data = try StrictSettingsRead.data(at: candidate, load: storage.load) else { continue }
      source = try JSONDecoder().decode(UserGlobalSettings.self, from: data).normalized()
      break
    }
    let files = try files(for: source)
    // Files with no content are not created.
    let empty = try self.files(for: UserGlobalSettings.default)
    for (url, data) in files.sorted(by: Self.writeOrder(indexURL: layout.profilesIndexURL))
    where url == layout.profilesIndexURL || empty[url] != data {
      try storage.save(data, url)
    }
  }

  private func readSplitFiles() throws -> UserGlobalSettings {
    let index = read(AgentProfilesIndexFile.self, at: layout.profilesIndexURL)
    let local = read(UserGlobalLocalFile.self, at: layout.localURL) ?? UserGlobalLocalFile()
    let commands = read(GlobalCustomCommandsFile.self, at: layout.commandsURL) ?? GlobalCustomCommandsFile()
    let preferences =
      read(WorkflowPreferencesFile.self, at: layout.workflowPreferencesURL) ?? WorkflowPreferencesFile()

    var profiles: [UUID: AgentProfile] = [:]
    for (id, directoryName) in try profileDirectories(indexOrder: index?.order ?? []) {
      let url = layout.profileURL(directoryName: directoryName)
      guard var profile = read(AgentProfile.self, at: url) else { continue }
      guard profile.id == id else {
        markUnreadable(url, error: UserGlobalSettingsStoreError.profileIDMismatch)
        continue
      }
      let values = local.environmentValues[id.uuidString] ?? [:]
      profile.environmentOverrides = profile.environmentOverrides.map {
        $0.withLocalValue(values[$0.id.uuidString])
      }
      profiles[id] = profile
      directoryNames[id] = directoryName
    }

    let listed = (index?.order ?? []).compactMap { profiles[$0] }
    let listedIDs = Set(listed.map(\.id))
    let others = profiles.values.filter { !listedIDs.contains($0.id) }.sorted {
      ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString)
    }
    let repositoryPreferences = local.workflowPreferences.filtered(repositoryScoped: true)
    let portablePreferences = preferences.filtered(repositoryScoped: false)
    return UserGlobalSettings(
      customCommands: commands.commands,
      agentProfiles: listed + others,
      // An index that cannot be read must not cause a second seeding.
      didSeedAgentProfiles: index?.didSeed ?? true,
      disabledWorkflowIDs: portablePreferences.disabledWorkflowIDs + repositoryPreferences.disabledWorkflowIDs,
      workflowBindings: portablePreferences.bindings + repositoryPreferences.bindings,
      workflowBindModeOverrides: portablePreferences.bindModeOverrides + repositoryPreferences.bindModeOverrides
    )
  }

  /// The profile folders on disk. A storage that cannot list a folder knows only the
  /// profiles in the index.
  private func profileDirectories(indexOrder: [UUID]) throws -> [(UUID, String)] {
    guard let list = storage.list else {
      return indexOrder.map { ($0, $0.uuidString) }
    }
    var seen: Set<UUID> = []
    return try list(layout.profilesDirectory).sorted().compactMap { name in
      guard let id = UUID(uuidString: name), seen.insert(id).inserted else { return nil }
      return (id, name)
    }
  }

  /// `nil` for a missing file, and for a file that cannot be read. The second is recorded
  /// in `unreadable`.
  private func read<File: Decodable>(_ type: File.Type, at url: URL) -> File? {
    do {
      guard let data = try StrictSettingsRead.data(at: url, load: storage.load) else { return nil }
      return try JSONDecoder().decode(type, from: data)
    } catch {
      markUnreadable(url, error: error)
      return nil
    }
  }

  private func markUnreadable(_ url: URL, error: any Error) {
    unreadable.insert(url)
    let path = url.path(percentEncoded: false)
    ProwlLogger("Settings").warning("Unable to read \(path); Prowl does not change this file.", error: error)
  }

  // MARK: - Save

  private func saveLocked(_ value: UserGlobalSettings) throws {
    let desired = try files(for: value)
    for url in baseline.keys where desired[url] == nil {
      // Only a profile file can go away.
      try storage.remove?(url)
      try? storage.remove?(url.deletingLastPathComponent())
      baseline[url] = nil
    }
    let liveIDs = Set(value.agentProfiles.map(\.id))
    directoryNames = directoryNames.filter { liveIDs.contains($0.key) }

    var refused: [URL] = []
    var replaced: [(url: URL, previous: Data?)] = []
    do {
      for (url, data) in desired.sorted(by: Self.writeOrder(indexURL: layout.profilesIndexURL))
      where baseline[url] != data {
        guard !unreadable.contains(url) else {
          refused.append(url)
          continue
        }
        try storage.save(data, url)
        replaced.append((url, baseline[url]))
        baseline[url] = data
      }
    } catch {
      // The caller drops its change when a save fails. Put the files back, so that the next
      // load does not show a part of that change.
      for (url, previous) in replaced.reversed() {
        if let previous {
          try? storage.save(previous, url)
        } else {
          try? storage.remove?(url)
        }
        baseline[url] = previous
      }
      throw error
    }
    if !refused.isEmpty {
      throw UserGlobalSettingsStoreError.unreadableFiles(refused)
    }
  }

  // MARK: - Files

  /// The content of each file for `value`.
  private func files(for value: UserGlobalSettings) throws -> [URL: Data] {
    var files: [URL: Data] = [:]
    var environmentValues: [String: [String: String]] = [:]
    for profile in value.agentProfiles {
      let directoryName = directoryNames[profile.id] ?? profile.id.uuidString
      files[layout.profileURL(directoryName: directoryName)] = try Self.encode(profile, portable: true)
      let values = profile.environmentOverrides.filter(\.hasValue).map { ($0.id.uuidString, $0.value) }
      if !values.isEmpty {
        environmentValues[profile.id.uuidString] = Dictionary(values) { _, last in last }
      }
    }
    files[layout.profilesIndexURL] = try Self.encode(
      AgentProfilesIndexFile(didSeed: value.didSeedAgentProfiles, order: value.agentProfiles.map(\.id)))
    files[layout.commandsURL] = try Self.encode(GlobalCustomCommandsFile(commands: value.customCommands))
    let preferences = WorkflowPreferencesFile(
      disabledWorkflowIDs: value.disabledWorkflowIDs,
      bindings: value.workflowBindings,
      bindModeOverrides: value.workflowBindModeOverrides
    )
    files[layout.workflowPreferencesURL] = try Self.encode(preferences.filtered(repositoryScoped: false))
    files[layout.localURL] = try Self.encode(
      UserGlobalLocalFile(
        environmentValues: environmentValues,
        workflowPreferences: preferences.filtered(repositoryScoped: true)
      ))
    return files
  }

  private static func encode(_ value: some Encodable, portable: Bool = false) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.userInfo[.omitsEnvironmentOverrideValues] = portable
    // The files are for Git: end with a newline.
    return try encoder.encode(value) + Data("\n".utf8)
  }

  /// A stable order with the index last: its presence shows that the other files are complete.
  private static func writeOrder(indexURL: URL) -> ((key: URL, value: Data), (key: URL, value: Data)) -> Bool {
    { lhs, rhs in
      if (lhs.key == indexURL) != (rhs.key == indexURL) { return rhs.key == indexURL }
      return lhs.key.path(percentEncoded: false) < rhs.key.path(percentEncoded: false)
    }
  }
}
