import Foundation

/// The files of one user-global settings instance (docs-ai 101). The portable files are in
/// `configDirectory`; `localURL` holds the data that is valid on this Mac only.
nonisolated struct UserGlobalSettingsLayout: Equatable, Sendable {
  /// The single-file sources of earlier builds, in load order. They are read for the
  /// migration only, and are never changed.
  let legacyURLs: [URL]
  let configDirectory: URL
  let localURL: URL

  /// `legacyURL` is the single file of earlier builds (`~/.prowl/global.user.json`).
  /// The new files are its siblings.
  init(legacyURL: URL) {
    let directory = legacyURL.deletingLastPathComponent()
    legacyURLs = [legacyURL] + ProwlPaths.legacyUserGlobalSettingsURLs(for: legacyURL)
    if legacyURL.lastPathComponent == "global.user.json" {
      configDirectory = directory.appending(path: "config", directoryHint: .isDirectory)
      localURL = directory.appending(path: "global.local.json", directoryHint: .notDirectory)
    } else {
      // An injected file name gets its own siblings, so that two instances in one folder
      // do not share files.
      let stem = legacyURL.deletingPathExtension().lastPathComponent
      configDirectory = directory.appending(path: "\(stem).config", directoryHint: .isDirectory)
      localURL = directory.appending(path: "\(stem).local.json", directoryHint: .notDirectory)
    }
  }

  var profilesDirectory: URL {
    configDirectory.appending(path: "profiles", directoryHint: .isDirectory)
  }

  /// Its presence shows that the split files are complete: the migration writes it last.
  var profilesIndexURL: URL {
    profilesDirectory.appending(path: "index.json", directoryHint: .notDirectory)
  }

  /// Present while the migration from the single file runs. If it is there without the
  /// index, that migration did not finish and runs again.
  var migrationMarkerURL: URL {
    configDirectory.appending(path: ".migration-in-progress", directoryHint: .notDirectory)
  }

  var commandsURL: URL {
    configDirectory.appending(path: "commands.json", directoryHint: .notDirectory)
  }

  var workflowPreferencesURL: URL {
    configDirectory.appending(path: "workflow-preferences.json", directoryHint: .notDirectory)
  }

  func profileDirectory(named name: String) -> URL {
    profilesDirectory.appending(path: name, directoryHint: .isDirectory)
  }

  func profileURL(directoryName name: String) -> URL {
    profileDirectory(named: name).appending(path: "profile.json", directoryHint: .notDirectory)
  }
}

/// `config/profiles/index.json`.
nonisolated struct AgentProfilesIndexFile: Codable, Equatable, Sendable {
  var didSeed: Bool
  /// Menu order. This is a hint: a profile that is not in the list goes to the end, and an
  /// ID without a profile is ignored. Thus two Macs can each add a profile.
  var order: [UUID]

  enum CodingKeys: String, CodingKey {
    case didSeed = "did_seed"
    case order
  }

  init(didSeed: Bool = false, order: [UUID] = []) {
    self.didSeed = didSeed
    self.order = order
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    didSeed = try container.decodeIfPresent(Bool.self, forKey: .didSeed) ?? false
    order = try container.decodeIfPresent([UUID].self, forKey: .order) ?? []
  }
}

/// `config/commands.json`.
nonisolated struct GlobalCustomCommandsFile: Codable, Equatable, Sendable {
  var commands: [UserCustomCommand] = []

  init(commands: [UserCustomCommand] = []) {
    self.commands = commands
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    commands = try container.decodeIfPresent([UserCustomCommand].self, forKey: .commands) ?? []
  }
}

/// `config/workflow-preferences.json`, and the part of `global.local.json` for the entries
/// whose key contains a repository path.
nonisolated struct WorkflowPreferencesFile: Codable, Equatable, Sendable {
  var disabledWorkflowIDs: [String]
  var bindings: [WorkflowRememberedBinding]
  var bindModeOverrides: [WorkflowBindModeOverride]

  enum CodingKeys: String, CodingKey {
    case disabledWorkflowIDs = "disabled_workflow_ids"
    case bindings
    case bindModeOverrides = "bind_mode_overrides"
  }

  init(
    disabledWorkflowIDs: [String] = [],
    bindings: [WorkflowRememberedBinding] = [],
    bindModeOverrides: [WorkflowBindModeOverride] = []
  ) {
    self.disabledWorkflowIDs = disabledWorkflowIDs
    self.bindings = bindings
    self.bindModeOverrides = bindModeOverrides
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    disabledWorkflowIDs = try container.decodeIfPresent([String].self, forKey: .disabledWorkflowIDs) ?? []
    bindings = try container.decodeIfPresent([WorkflowRememberedBinding].self, forKey: .bindings) ?? []
    bindModeOverrides =
      try container.decodeIfPresent([WorkflowBindModeOverride].self, forKey: .bindModeOverrides) ?? []
  }

  /// A key or scope that starts with `repo:` contains an absolute repository path.
  static func isRepositoryScoped(_ key: String) -> Bool {
    key.hasPrefix("repo:")
  }

  /// The entries that are valid on every Mac (`repositoryScoped == false`), or on this Mac only.
  func filtered(repositoryScoped: Bool) -> WorkflowPreferencesFile {
    WorkflowPreferencesFile(
      disabledWorkflowIDs: disabledWorkflowIDs.filter { Self.isRepositoryScoped($0) == repositoryScoped },
      bindings: bindings.filter { Self.isRepositoryScoped($0.key.scope) == repositoryScoped },
      bindModeOverrides: bindModeOverrides.filter { Self.isRepositoryScoped($0.workflowKey) == repositoryScoped }
    )
  }
}

/// `global.local.json`: the user-global data that is valid on this Mac only.
nonisolated struct UserGlobalLocalFile: Codable, Equatable, Sendable {
  /// The value of one environment override row, with the variable name that it is for. The
  /// name is necessary: when another Mac renames the row, this value must not go to the
  /// new variable.
  struct EnvironmentValue: Codable, Equatable, Sendable {
    var name: String
    var value: String
  }

  /// Environment override values: profile ID, then override ID. A value can be a secret, so
  /// the values are not in the portable folder.
  var environmentValues: [String: [String: EnvironmentValue]]
  var workflowPreferences: WorkflowPreferencesFile

  enum CodingKeys: String, CodingKey {
    case environmentValues = "environment_values"
    case workflowPreferences = "workflow_preferences"
  }

  init(
    environmentValues: [String: [String: EnvironmentValue]] = [:],
    workflowPreferences: WorkflowPreferencesFile = WorkflowPreferencesFile()
  ) {
    self.environmentValues = environmentValues
    self.workflowPreferences = workflowPreferences
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    environmentValues =
      try container.decodeIfPresent([String: [String: EnvironmentValue]].self, forKey: .environmentValues) ?? [:]
    workflowPreferences =
      try container.decodeIfPresent(WorkflowPreferencesFile.self, forKey: .workflowPreferences)
      ?? WorkflowPreferencesFile()
  }
}
