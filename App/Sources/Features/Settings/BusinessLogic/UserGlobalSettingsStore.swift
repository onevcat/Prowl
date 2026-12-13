import Foundation

nonisolated enum UserGlobalSettingsStoreError: Error, Equatable {
  /// The save changes data that belongs to files that Prowl could not read. Those files stay
  /// as they are; the other files are saved.
  case unreadableFiles([URL])
  /// The files changed on disk, and the caller does not have the new value yet. The save
  /// is dropped: to compare an old value with the new files would undo that change.
  case changedOnDisk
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
/// - Each file is valid without the others, and is stored by itself. A file that cannot be
///   read, written or removed stops only its own change; the other files are stored. There
///   is no transaction across files: the shared value keeps a change that was not stored,
///   so each later save contains it again, and it must not stop the other files.
/// - A change that was not stored is reported one time, and tried again with each save.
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
  /// What the last actual read found in each file (`nil`: no file), updated after each write and
  /// removal. A save that finds other bytes on disk refuses: a sync wrote the file after the load
  /// (docs-ai 102 S5), and the old value must not go over it. A file with no entry must be absent.
  private var onDisk: [URL: Data?] = [:]
  /// The folder name of each loaded profile. A folder that the user renamed by hand keeps
  /// its name.
  private var directoryNames: [UUID: String] = [:]
  /// Local values with no loaded row: the profile or the row is not there (a sync in
  /// progress, a profile file with conflict markers), or the row has a different name now.
  private var retainedValues: LocalValues = [:]
  /// The content that the last save could not store, for each file. Empty data is a removal.
  /// A save reports only what is not in here, so that the same failure is reported one time.
  private var notStored: [URL: Data] = [:]

  /// The names of the profile folders that the last load found.
  private var profileFolderNames: [String] = []
  /// True from a reload that found a different value until that value is published. A
  /// save in that time has a value from before the reload.
  private var hasUnpublishedReload = false
  /// Counts the reloads that found a different value. It has its own lock, so that a save
  /// can read it before it waits for `lock`.
  private let generationLock = NSLock()
  private var generation = 0
  /// The value of the last load or save.
  private var lastValue: UserGlobalSettings?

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
    // Read the generation before the wait for the lock: a reload holds the lock while it
    // reads the files, and a save that waited for it has a value from before that reload.
    try save(value, seenGeneration: reloadGeneration())
  }

  /// The number of reloads that found a different value.
  func reloadGeneration() -> Int {
    generationLock.withLock { generation }
  }

  /// `seenGeneration` is the generation at the time when the caller had `value`.
  func save(_ value: UserGlobalSettings, seenGeneration: Int) throws {
    try lock.withLock {
      // A transient load failure can clear before automatic seeding saves.
      // Only an explicit successful load can replace the in-memory defaults.
      if let loadFailure { throw loadFailure }
      guard !hasUnpublishedReload, seenGeneration == reloadGeneration() else {
        throw UserGlobalSettingsStoreError.changedOnDisk
      }
      if !isLoaded {
        _ = try loadLocked(initialValue: value)
      }
      try saveLocked(value.normalized())
    }
  }

  // MARK: - External changes

  /// The files and folders whose change on disk can change the value. A folder reports the
  /// entries that come and go (also an atomic replacement); a file reports a write in place.
  func watchedPaths() -> [URL] {
    lock.withLock {
      // All the profile folders, also one that has no profile file yet: a sync tool can
      // make the folder first and the file later.
      let profileDirectories = profileFolderNames.map(layout.profileDirectory(named:))
      let profileFiles = profileFolderNames.map(layout.profileURL(directoryName:))
      // The folder that holds config/ reports a config/ that a rename puts in place, for example
      // `prowl sync setup --replace-local` (docs-ai 102); a watch on config/ follows the old one.
      return [
        layout.configDirectory.deletingLastPathComponent(),
        layout.configDirectory, layout.profilesDirectory, layout.profilesIndexURL, layout.commandsURL,
        layout.workflowPreferencesURL, layout.localURL,
      ] + profileDirectories + profileFiles + unreadable
    }
  }

  /// Reads the files again after a change on disk. `nil` when the files give the value that
  /// the store has: the store's own saves cause a change on disk too. After a value, call
  /// `didPublishReload()` when the shared reference has it: until then the store refuses a
  /// save, because its value is from before the reload.
  func reloadIfChanged() -> UserGlobalSettings? {
    lock.withLock {
      guard isLoaded, let previous = lastValue, let value = try? loadLocked(initialValue: previous) else {
        return nil
      }
      guard value != previous else { return nil }
      hasUnpublishedReload = true
      generationLock.withLock { generation += 1 }
      return value
    }
  }

  /// The caller passed the value of `reloadIfChanged` to the shared reference. Saves are
  /// possible again.
  func didPublishReload() {
    lock.withLock { hasUnpublishedReload = false }
  }

  /// The files that Prowl cannot read, or could not write or remove in the last save. A
  /// change that belongs to one of them is not stored.
  func problemFiles() -> [URL] {
    lock.withLock {
      unreadable.union(notStored.keys).sorted { $0.path(percentEncoded: false) < $1.path(percentEncoded: false) }
    }
  }

  // MARK: - Load

  private func loadLocked(initialValue: UserGlobalSettings) throws -> UserGlobalSettings {
    baseline = [:]
    unreadable = []
    onDisk = [:]
    directoryNames = [:]
    retainedValues = [:]
    notStored = [:]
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
    lastValue = value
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
      if let create = storage.create {
        // An exclusive creation: a file that a sync client makes at this moment stays.
        do {
          try create(data, url, nil)
        } catch {
          // Only a destination that can be read shows that another writer made it. With an
          // unknown state, stop: the local file must not record a migration that lost a file.
          guard (try? StrictSettingsRead.data(at: url, load: storage.load)) ?? nil != nil else { throw error }
        }
      } else {
        guard !exists(url) else { continue }
        try storage.save(data, url)
      }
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
    let folders = profileDirectories(indexOrder: index?.order ?? [])
    profileFolderNames = folders.map(\.1)
    for (id, directoryName) in folders {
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
      let data = try StrictSettingsRead.data(at: url, load: storage.load)
      onDisk[url] = .some(data)
      guard let data else { return nil }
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
    // Only a profile file can go away.
    let removals = baseline.keys.filter { desired[$0] == nil }
    let indexURL = layout.profilesIndexURL

    // Nothing is written when one of the files changed on disk since the load: the watch reloads
    // it, and the user makes the change again on the new value.
    for url in removals + changes.keys where !unreadable.contains(url) && !matchesDisk(url) {
      throw UserGlobalSettingsStoreError.changedOnDisk
    }

    var pending: [URL: Data] = [:]
    var refused: [URL] = []
    var failure: (any Error)?
    for url in removals {
      do {
        try storage.remove?(url)
        // The folder goes only when it holds no other file.
        try? storage.remove?(url.deletingLastPathComponent())
        baseline[url] = nil
        onDisk[url] = .some(nil)
      } catch {
        pending[url] = Data()
        if notStored[url] != Data() { failure = failure ?? error }
      }
    }
    for (url, data) in changes.sorted(by: writeOrder) {
      let isNew = notStored[url] != data
      if unreadable.contains(url) {
        pending[url] = data
        if url == indexURL {
          // The index is a hint for the order, so this is not an error.
          if isNew {
            ProwlLogger("Settings").warning("The Agent Profile order is not saved: its index file cannot be read.")
          }
        } else if isNew {
          refused.append(url)
        }
        continue
      }
      do {
        try storage.save(data, url)
        baseline[url] = data
        onDisk[url] = .some(data)
      } catch {
        pending[url] = data
        if isNew { failure = failure ?? error }
      }
    }
    directoryNames = directoryNames.filter { liveIDs.contains($0.key) }
    retainedValues = retained
    notStored = pending
    lastValue = value

    if let failure { throw failure }
    guard refused.isEmpty else {
      throw UserGlobalSettingsStoreError.unreadableFiles(
        refused.sorted { $0.path(percentEncoded: false) < $1.path(percentEncoded: false) })
    }
  }

  /// The file holds what the store last read or wrote there.
  private func matchesDisk(_ url: URL) -> Bool {
    let expected = onDisk[url] ?? nil
    do {
      return try StrictSettingsRead.data(at: url, load: storage.load) == expected
    } catch {
      return false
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
