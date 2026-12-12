import Foundation

nonisolated enum UserGlobalSettingsStoreError: Error, Equatable {
  /// The save changes data that belongs to files that Prowl could not read. Those files stay
  /// as they are; the other files are saved. The store reports a refused change one time.
  case unreadableFiles([URL])
  /// The file in a profile folder is for a different profile.
  case profileIDMismatch
  /// The profile has no name, so the settings model does not accept it.
  case profileWithoutName
}

/// Keeps `UserGlobalSettings` as split files (docs-ai 101): the portable files in
/// `~/.prowl/config/`, and the data for this Mac only in `global.local.json`.
///
/// Rules that make the portable folder safe to sync:
/// - A save writes only the files whose content changed since the last load or save, so an
///   edit to one profile does not replace a file that a pull changed.
/// - Each file is valid without the others, so a file that cannot be read stops only the
///   changes to that file. The shared value keeps a refused change, and each later save
///   contains it again: it must not stop the saves of the other files.
/// - A write that fails puts back the files of that save.
/// - A profile folder is removed only when the store loaded that profile.
/// - A file that cannot be read is never written and never removed.
/// - The profile folders decide which profiles exist. The index is a hint for the order: an
///   index that cannot be read does not stop a profile edit.
/// - A local value that the store could not join to a loaded row stays in the local file.
nonisolated final class UserGlobalSettingsStore: @unchecked Sendable {
  private typealias LocalValues = [String: [String: UserGlobalLocalFile.EnvironmentValue]]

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
  /// Local values with no loaded row: the profile or the row is not there (a sync in
  /// progress, a profile file with conflict markers), or the row has a different name now.
  private var retainedValues: LocalValues = [:]
  /// The refused content that the store reported already, for each unreadable file.
  private var reportedRefusals: [URL: Data] = [:]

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
    retainedValues = [:]
    reportedRefusals = [:]
    // The local file is the record that this Mac finished the migration: it is the last file
    // that the migration writes, and it is not in the portable folder. Thus a folder that a
    // sync tool removes or replaces for a moment never starts the migration again.
    if !exists(layout.localURL) {
      try migrate(initialValue: initialValue)
    }
    let value = readSplitFiles()
    baseline = try files(for: value, retaining: retainedValues)
    if !exists(layout.profilesIndexURL) {
      // The next save makes the index.
      baseline[layout.profilesIndexURL] = nil
    }
    isLoaded = true
    return value
  }

  /// True for a file that is there, also when it cannot be read.
  private func exists(_ url: URL) -> Bool {
    do {
      return try StrictSettingsRead.data(at: url, load: storage.load) != nil
    } catch {
      return true
    }
  }

  /// Makes the split files from the single file of earlier builds. It fills only the files
  /// that are missing: a file that is there (from an earlier run that did not finish, from a
  /// sync, from the user) stays as it is. The local file is the last one. The source is not
  /// changed.
  private func migrate(initialValue: UserGlobalSettings) throws {
    var source = initialValue.normalized()
    for candidate in layout.legacyURLs {
      guard let data = try StrictSettingsRead.data(at: candidate, load: storage.load) else { continue }
      source = try JSONDecoder().decode(UserGlobalSettings.self, from: data).normalized()
      break
    }
    let files = try files(for: source, retaining: [:])
    // Files with no content are not created, but the index and the local file always are.
    let empty = try self.files(for: UserGlobalSettings.default, retaining: [:])
    for (url, data) in files.sorted(by: writeOrder)
    where url == layout.profilesIndexURL || url == layout.localURL || empty[url] != data {
      guard !exists(url) else { continue }
      try storage.save(data, url)
    }
  }

  private func readSplitFiles() -> UserGlobalSettings {
    let index = read(AgentProfilesIndexFile.self, at: layout.profilesIndexURL)
    let local = read(UserGlobalLocalFile.self, at: layout.localURL) ?? UserGlobalLocalFile()
    let commands = read(GlobalCustomCommandsFile.self, at: layout.commandsURL) ?? GlobalCustomCommandsFile()
    let preferences =
      read(WorkflowPreferencesFile.self, at: layout.workflowPreferencesURL) ?? WorkflowPreferencesFile()

    retainedValues = local.environmentValues
    var profiles: [UUID: AgentProfile] = [:]
    for (id, directoryName) in profileDirectories(indexOrder: index?.order ?? []) {
      let url = layout.profileURL(directoryName: directoryName)
      guard var profile = read(AgentProfile.self, at: url) else { continue }
      guard profile.id == id else {
        markUnreadable(url, error: UserGlobalSettingsStoreError.profileIDMismatch)
        continue
      }
      // The settings model drops a profile without a name. Stop it here, before its local
      // values are joined: the store must not take it for a profile that the user removed.
      guard let accepted = AgentProfile.normalizedProfiles([profile]).first else {
        markUnreadable(url, error: UserGlobalSettingsStoreError.profileWithoutName)
        continue
      }
      profile = accepted
      profile.environmentOverrides = profile.environmentOverrides.map { override in
        // The name is part of the key: a row that another Mac renamed must not get the
        // value that this Mac has for the old name.
        let rowID = override.id.uuidString
        guard let stored = retainedValues[id.uuidString]?[rowID], stored.name == override.trimmedName else {
          return override.withLocalValue(nil)
        }
        retainedValues[id.uuidString]?[rowID] = nil
        return override.withLocalValue(stored.value)
      }
      profiles[id] = profile
      directoryNames[id] = directoryName
    }
    retainedValues = retainedValues.filter { !$0.value.isEmpty }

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
      // Without a readable index, the seeding state is not known. A second seeding would
      // make duplicate profiles, so do not seed.
      didSeedAgentProfiles: index?.didSeed ?? true,
      disabledWorkflowIDs: portablePreferences.disabledWorkflowIDs + repositoryPreferences.disabledWorkflowIDs,
      workflowBindings: portablePreferences.bindings + repositoryPreferences.bindings,
      workflowBindModeOverrides: portablePreferences.bindModeOverrides + repositoryPreferences.bindModeOverrides
    )
  }

  /// The profile folders on disk. A storage that cannot list the folder knows only the
  /// profiles in the index.
  private func profileDirectories(indexOrder: [UUID]) -> [(UUID, String)] {
    let fromIndex = indexOrder.map { ($0, $0.uuidString) }
    guard let list = storage.list else { return fromIndex }
    do {
      var seen: Set<UUID> = []
      return try list(layout.profilesDirectory).sorted().compactMap { name in
        guard let id = UUID(uuidString: name), seen.insert(id).inserted else { return nil }
        return (id, name)
      }
    } catch {
      ProwlLogger("Settings").warning("Unable to list the Agent Profile folders.", error: error)
      return fromIndex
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
    let liveIDs = Set(value.agentProfiles.map(\.id))
    // A profile that the user removed here takes its retained values with it.
    let removedIDs = Set(directoryNames.keys.filter { !liveIDs.contains($0) }.map(\.uuidString))
    var retained = retainedValues.filter { !removedIDs.contains($0.key) }
    for profile in value.agentProfiles {
      // A new value for a row replaces the retained value of that row for good.
      for override in profile.environmentOverrides where override.hasValue {
        retained[profile.id.uuidString]?[override.id.uuidString] = nil
      }
    }
    retained = retained.filter { !$0.value.isEmpty }
    let desired = try files(for: value, retaining: retained)

    let changes = desired.filter { baseline[$0.key] != $0.value }
    let refused = changes.filter { unreadable.contains($0.key) }
    let writes = changes.filter { !unreadable.contains($0.key) }
    // Only a profile file can go away.
    let removals = baseline.keys.filter { desired[$0] == nil }

    var done: [(url: URL, previous: Data?)] = []
    do {
      for url in removals {
        try storage.remove?(url)
        done.append((url, baseline[url]))
      }
      for (url, data) in writes.sorted(by: writeOrder) {
        try storage.save(data, url)
        done.append((url, baseline[url]))
      }
    } catch {
      // Put the files back, so that the next load does not show a part of this save.
      for (url, previous) in done.reversed() {
        if let previous {
          try? storage.save(previous, url)
        } else {
          try? storage.remove?(url)
        }
      }
      throw error
    }

    for url in removals {
      // The folder goes only when it holds no other file.
      try? storage.remove?(url.deletingLastPathComponent())
      baseline[url] = nil
    }
    for (url, data) in writes {
      baseline[url] = data
    }
    directoryNames = directoryNames.filter { liveIDs.contains($0.key) }
    retainedValues = retained

    // The index is a hint for the order, so its refusal is not an error. Report each other
    // refusal one time: the shared value keeps the refused change, and the same error on
    // each later save would hide whether that save was stored.
    let indexURL = layout.profilesIndexURL
    if refused[indexURL] != nil, reportedRefusals[indexURL] != refused[indexURL] {
      ProwlLogger("Settings").warning("The Agent Profile order is not saved: its index file cannot be read.")
    }
    let unreported = refused.keys.filter { $0 != indexURL && reportedRefusals[$0] != refused[$0] }
    reportedRefusals = refused
    guard unreported.isEmpty else {
      throw UserGlobalSettingsStoreError.unreadableFiles(
        unreported.sorted { $0.path(percentEncoded: false) < $1.path(percentEncoded: false) })
    }
  }

  // MARK: - Files

  /// The content of each file for `value`. `retained` holds the local values that are not
  /// part of `value`.
  private func files(for value: UserGlobalSettings, retaining retained: LocalValues) throws -> [URL: Data] {
    var files: [URL: Data] = [:]
    var environmentValues = retained
    for profile in value.agentProfiles {
      let directoryName = directoryNames[profile.id] ?? profile.id.uuidString
      files[layout.profileURL(directoryName: directoryName)] = try Self.encode(profile, portable: true)
      var rows = environmentValues[profile.id.uuidString] ?? [:]
      for override in profile.environmentOverrides where override.hasValue {
        rows[override.id.uuidString] = UserGlobalLocalFile.EnvironmentValue(
          name: override.trimmedName, value: override.value)
      }
      environmentValues[profile.id.uuidString] = rows.isEmpty ? nil : rows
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

  /// A stable order, with the index and then the local file last. The local file shows
  /// that the migration is complete.
  private func writeOrder(_ lhs: (key: URL, value: Data), _ rhs: (key: URL, value: Data)) -> Bool {
    func rank(_ url: URL) -> Int {
      url == layout.localURL ? 2 : url == layout.profilesIndexURL ? 1 : 0
    }
    let ranks = (rank(lhs.key), rank(rhs.key))
    if ranks.0 != ranks.1 { return ranks.0 < ranks.1 }
    return lhs.key.path(percentEncoded: false) < rhs.key.path(percentEncoded: false)
  }
}
