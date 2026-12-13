import Foundation
import Testing

@testable import Prowl

struct UserGlobalSettingsStoreTests {
  private let directory = URL(filePath: "/tmp/prowl-store-\(UUID().uuidString)", directoryHint: .isDirectory)
  private var legacyURL: URL { directory.appending(path: "global.user.json") }
  private var layout: UserGlobalSettingsLayout { UserGlobalSettingsLayout(legacyURL: legacyURL) }

  private let alphaID = UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000001")!
  private let betaID = UUID(uuidString: "BBBBBBBB-0000-4000-8000-000000000002")!
  private let overrideID = UUID(uuidString: "CCCCCCCC-0000-4000-8000-000000000003")!

  private var sample: UserGlobalSettings {
    UserGlobalSettings(
      customCommands: [
        UserCustomCommand(
          id: "build", title: "Build", systemImage: "hammer", command: "make", execution: .split,
          splitDirection: .down, closeOnSuccess: true, shortcut: nil)
      ],
      agentProfiles: [
        AgentProfile(
          id: alphaID, name: "Alpha", runtime: .codex,
          environmentOverrides: [
            AgentProfileEnvironmentOverride(id: overrideID, name: "OPENAI_API_KEY", value: "sk-secret")
          ]),
        AgentProfile(id: betaID, name: "Beta", runtime: .claude),
      ],
      didSeedAgentProfiles: true,
      disabledWorkflowIDs: ["user/review", "repo:/Projects/App/local"],
      workflowBindings: [
        binding(scope: "user", profileID: alphaID),
        binding(scope: "repo:/Projects/App/", profileID: betaID),
      ],
      workflowBindModeOverrides: [
        WorkflowBindModeOverride(workflowKey: "bundle/prowl.handoff", mode: .auto),
        WorkflowBindModeOverride(workflowKey: "repo:/Projects/App/local", mode: .ask),
      ]
    )
  }

  private func binding(scope: String, profileID: UUID) -> WorkflowRememberedBinding {
    WorkflowRememberedBinding(
      key: WorkflowBindingMemoryKey(scope: scope, workflowID: "review", role: "reviewer", digest: "d"),
      profileID: profileID)
  }

  private func seedLegacy(_ value: UserGlobalSettings, in disk: RecordingStorage) throws -> Data {
    let data = try JSONEncoder().encode(value)
    try disk.memory.save(data, legacyURL)
    return data
  }

  private func text(_ url: URL, in disk: RecordingStorage) throws -> String {
    try #require(String(bytes: disk.memory.load(url), encoding: .utf8))
  }

  // MARK: - Migration

  @Test func migrationSplitsTheLegacyFileAndKeepsIt() throws {
    let disk = RecordingStorage()
    let legacy = try seedLegacy(sample, in: disk)

    let loaded = try disk.store(layout).load(initialValue: .default)

    #expect(loaded == sample)
    #expect(try disk.memory.load(legacyURL) == legacy)
    let alpha = try text(layout.profileURL(directoryName: alphaID.uuidString), in: disk)
    #expect(alpha.contains("OPENAI_API_KEY"))
    #expect(!alpha.contains("sk-secret"))
    let local = try JSONDecoder().decode(UserGlobalLocalFile.self, from: disk.memory.load(layout.localURL))
    #expect(
      local.environmentValues == [
        alphaID.uuidString: [overrideID.uuidString: .init(name: "OPENAI_API_KEY", value: "sk-secret")]
      ])
    #expect(local.workflowPreferences.disabledWorkflowIDs == ["repo:/Projects/App/local"])
    #expect(local.workflowPreferences.bindings.map(\.key.scope) == ["repo:/Projects/App/"])
    #expect(local.workflowPreferences.bindModeOverrides.map(\.workflowKey) == ["repo:/Projects/App/local"])
    let preferences = try text(layout.workflowPreferencesURL, in: disk)
    #expect(preferences.contains("user/review"))
    #expect(!preferences.contains("/Projects/App"))
    let index = try JSONDecoder().decode(AgentProfilesIndexFile.self, from: disk.memory.load(layout.profilesIndexURL))
    #expect(index == AgentProfilesIndexFile(didSeed: true, order: [alphaID, betaID]))
    // The local file is last: it is the record that the migration is complete.
    #expect(disk.saved.suffix(2) == [layout.profilesIndexURL, layout.localURL])
  }

  @Test func legacyFileIsNotReadAgainAfterMigration() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    _ = try disk.store(layout).load(initialValue: .default)

    _ = try seedLegacy(.default, in: disk)

    #expect(try disk.store(layout).load(initialValue: .default) == sample)
  }

  @Test func unreadableLegacyFileBlocksMigrationAndSaves() throws {
    let disk = RecordingStorage()
    try disk.memory.save(Data("invalid".utf8), legacyURL)
    let store = disk.store(layout)

    #expect(throws: (any Error).self) { try store.load(initialValue: .default) }
    #expect(throws: (any Error).self) { try store.save(sample) }
    #expect(disk.saved.isEmpty)
  }

  @Test func firstLaunchCreatesTheIndexAndTheLocalFile() throws {
    let disk = RecordingStorage()

    #expect(try disk.store(layout).load(initialValue: .default) == .default)
    #expect(disk.saved == [layout.profilesIndexURL, layout.localURL])
  }

  // MARK: - Save

  @Test func saveWritesOnlyTheChangedFiles() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)
    disk.resetRecord()

    try store.save(value)
    #expect(disk.saved.isEmpty)

    value.agentProfiles[1].model = "opus"
    try store.save(value)
    #expect(disk.saved == [layout.profileURL(directoryName: betaID.uuidString)])
  }

  @Test func externalChangeSurvivesAnUnrelatedSave() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)
    let betaURL = layout.profileURL(directoryName: betaID.uuidString)
    let pulled = Data(#"{"id":"\#(betaID.uuidString)","name":"Beta from Git","runtime":"claude"}"#.utf8)
    try disk.memory.save(pulled, betaURL)

    value.agentProfiles[0].model = "gpt"
    try store.save(value)

    #expect(try disk.memory.load(betaURL) == pulled)
    #expect(try disk.store(layout).load(initialValue: .default).agentProfiles[1].name == "Beta from Git")
  }

  // MARK: - Stale saves (docs-ai 102 S5)

  @Test func saveBeforeTheReloadDoesNotRevertAPulledProfile() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)
    let alphaURL = layout.profileURL(directoryName: alphaID.uuidString)
    // A pull changes Alpha; the watch has not reloaded yet.
    let pulled = Data(#"{"id":"\#(alphaID.uuidString)","name":"Alpha from Git","runtime":"codex"}"#.utf8)
    try disk.memory.save(pulled, alphaURL)

    value.agentProfiles[0].model = "gpt"
    #expect(throws: UserGlobalSettingsStoreError.changedOnDisk) { try store.save(value) }
    #expect(try disk.memory.load(alphaURL) == pulled)
  }

  @Test func removalBeforeTheReloadDoesNotDropAPulledProfile() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)
    let betaURL = layout.profileURL(directoryName: betaID.uuidString)
    let pulled = Data(#"{"id":"\#(betaID.uuidString)","name":"Beta from Git","runtime":"claude"}"#.utf8)
    try disk.memory.save(pulled, betaURL)

    value.agentProfiles.removeAll { $0.id == betaID }
    #expect(throws: UserGlobalSettingsStoreError.changedOnDisk) { try store.save(value) }
    #expect(try disk.memory.load(betaURL) == pulled)
  }

  @Test func firstCommandSaveOnAFreshMacWorks() throws {
    let disk = RecordingStorage()
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)
    value.customCommands = sample.customCommands
    value.disabledWorkflowIDs = ["user/review"]

    try store.save(value)

    #expect(try disk.store(layout).load(initialValue: .default).customCommands == sample.customCommands)
  }

  @Test func editAndRemovalOfAFileThatIsNotNormalizedWork() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    // Compact JSON from another tool: the same value, other bytes.
    let betaURL = layout.profileURL(directoryName: betaID.uuidString)
    let compact = Data(#"{"id":"\#(betaID.uuidString)","name":"Beta","runtime":"claude"}"#.utf8)
    try disk.memory.save(compact, betaURL)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)

    value.agentProfiles[1].model = "opus"
    try store.save(value)
    value.agentProfiles.removeAll { $0.id == betaID }
    try store.save(value)

    #expect(try disk.store(layout).load(initialValue: .default).agentProfiles.map(\.name) == ["Alpha"])
  }

  @Test func removedProfileLosesItsFileButAnExternalProfileStays() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)
    let gammaID = UUID()
    let gammaURL = layout.profileURL(directoryName: gammaID.uuidString)
    try disk.memory.save(Data(#"{"id":"\#(gammaID.uuidString)","name":"Gamma","runtime":"claude"}"#.utf8), gammaURL)

    value.agentProfiles.removeAll { $0.id == betaID }
    try store.save(value)

    #expect(throws: SettingsFileStorageError.self) {
      try disk.memory.load(layout.profileURL(directoryName: betaID.uuidString))
    }
    let reloaded = try disk.store(layout).load(initialValue: .default)
    #expect(reloaded.agentProfiles.map(\.name) == ["Alpha", "Gamma"])
  }

  // MARK: - External changes

  @Test func reloadIsNilAfterTheStoresOwnSave() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)

    value.agentProfiles[1].model = "opus"
    try store.save(value)

    #expect(store.reloadIfChanged() == nil)
  }

  @Test func reloadReturnsAChangeFromAnotherProgram() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let store = disk.store(layout)
    _ = try store.load(initialValue: .default)
    let gammaID = UUID()
    let gammaURL = layout.profileURL(directoryName: gammaID.uuidString)
    try disk.memory.save(Data(#"{"id":"\#(gammaID.uuidString)","name":"Gamma","runtime":"claude"}"#.utf8), gammaURL)

    let reloaded = try #require(store.reloadIfChanged())

    #expect(reloaded.agentProfiles.map(\.name) == ["Alpha", "Beta", "Gamma"])
    // The store follows the new profile: it watches its file, and a later save keeps it.
    #expect(store.watchedPaths().contains(gammaURL))
    #expect(store.reloadIfChanged() == nil)
    store.didPublishReload()
    try store.save(reloaded)
    #expect(try disk.store(layout).load(initialValue: .default).agentProfiles.count == 3)
  }

  @Test func saveOfAnOldValueDuringAReloadDoesNotUndoThePull() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let store = disk.store(layout)
    var old = try store.load(initialValue: .default)
    let gammaID = UUID()
    let gammaURL = layout.profileURL(directoryName: gammaID.uuidString)
    let pulled = Data(#"{"id":"\#(gammaID.uuidString)","name":"Gamma","runtime":"claude"}"#.utf8)
    try disk.memory.save(pulled, gammaURL)
    let reloaded = try #require(store.reloadIfChanged())

    // An edit that started before the shared reference got the new value.
    old.customCommands = []
    #expect(throws: UserGlobalSettingsStoreError.changedOnDisk) { try store.save(old) }
    #expect(try disk.memory.load(gammaURL) == pulled)

    store.didPublishReload()
    var current = reloaded
    current.customCommands = []
    try store.save(current)
    #expect(
      try disk.store(layout).load(initialValue: .default).agentProfiles.map(\.name) == ["Alpha", "Beta", "Gamma"])
  }

  @Test func saveThatWaitedForAReloadDoesNotUndoThePull() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let store = disk.store(layout)
    var old = try store.load(initialValue: .default)
    // The save starts, and then waits while the reload reads the files.
    let generation = store.reloadGeneration()
    let gammaID = UUID()
    let gammaURL = layout.profileURL(directoryName: gammaID.uuidString)
    let pulled = Data(#"{"id":"\#(gammaID.uuidString)","name":"Gamma","runtime":"claude"}"#.utf8)
    try disk.memory.save(pulled, gammaURL)
    _ = try #require(store.reloadIfChanged())
    store.didPublishReload()

    // The reload is published, but this save has the value from before it.
    old.customCommands = []
    #expect(throws: UserGlobalSettingsStoreError.changedOnDisk) {
      try store.save(old, seenGeneration: generation)
    }
    #expect(try disk.memory.load(gammaURL) == pulled)
  }

  @Test func folderWithoutAProfileFileIsWatched() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let store = disk.store(layout)
    _ = try store.load(initialValue: .default)
    // A sync tool made the folder, and the profile file comes later.
    let gammaID = UUID()
    let other = layout.profileDirectory(named: gammaID.uuidString).appending(path: "instructions.md")
    try disk.memory.save(Data("later".utf8), other)

    #expect(store.reloadIfChanged() == nil)

    #expect(store.watchedPaths().contains(layout.profileDirectory(named: gammaID.uuidString)))
    #expect(store.watchedPaths().contains(layout.profileURL(directoryName: gammaID.uuidString)))
  }

  @Test func folderThatHoldsConfigIsWatched() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let store = disk.store(layout)
    _ = try store.load(initialValue: .default)

    // A rename that puts a new config folder in place changes only the parent folder.
    #expect(store.watchedPaths().contains(layout.configDirectory.deletingLastPathComponent()))
  }

  // MARK: - Order

  @Test func indexOrderIsAHint() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    _ = try disk.store(layout).load(initialValue: .default)
    let earlyID = UUID()
    try disk.memory.save(
      Data(#"{"id":"\#(earlyID.uuidString)","name":"Aardvark","runtime":"claude"}"#.utf8),
      layout.profileURL(directoryName: earlyID.uuidString))
    try disk.memory.save(
      Data(#"{"did_seed":true,"order":["\#(betaID.uuidString)","\#(UUID().uuidString)"]}"#.utf8),
      layout.profilesIndexURL)

    let loaded = try disk.store(layout).load(initialValue: .default)

    #expect(loaded.agentProfiles.map(\.name) == ["Beta", "Aardvark", "Alpha"])
  }

  // MARK: - Unreadable files

  @Test func unreadableProfileIsSkippedAndNeverChanged() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    _ = try disk.store(layout).load(initialValue: .default)
    let betaURL = layout.profileURL(directoryName: betaID.uuidString)
    let conflict = Data("<<<<<<< HEAD\n{}\n=======\n{}\n>>>>>>> theirs\n".utf8)
    try disk.memory.save(conflict, betaURL)
    let store = disk.store(layout)

    var value = try store.load(initialValue: .default)
    #expect(value.agentProfiles.map(\.name) == ["Alpha"])
    value.agentProfiles[0].model = "gpt"
    value.agentProfiles.append(AgentProfile(name: "Delta", runtime: .claude))
    #expect(throws: Never.self) { try store.save(value) }

    #expect(try disk.memory.load(betaURL) == conflict)
  }

  @Test func unreadableCommandsFileRefusesOnlyCommandEdits() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    _ = try disk.store(layout).load(initialValue: .default)
    let invalid = Data("invalid".utf8)
    try disk.memory.save(invalid, layout.commandsURL)
    let store = disk.store(layout)

    var value = try store.load(initialValue: .default)
    #expect(value.customCommands.isEmpty)
    value.agentProfiles[0].model = "gpt"
    #expect(throws: Never.self) { try store.save(value) }

    value.customCommands = sample.customCommands
    value.agentProfiles[1].model = "opus"
    #expect(throws: UserGlobalSettingsStoreError.unreadableFiles([layout.commandsURL])) { try store.save(value) }
    #expect(try disk.memory.load(layout.commandsURL) == invalid)
    // The refusal is for that file only.
    #expect(try text(layout.profileURL(directoryName: betaID.uuidString), in: disk).contains("opus"))
  }

  @Test func refusedEditDoesNotStopLaterSavesOfOtherFiles() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    _ = try disk.store(layout).load(initialValue: .default)
    let invalid = Data("invalid".utf8)
    try disk.memory.save(invalid, layout.localURL)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)

    // The shared value keeps a refused edit, so each later save contains it again.
    value.agentProfiles[1].environmentOverrides = [AgentProfileEnvironmentOverride(name: "TOKEN", value: "t")]
    #expect(throws: UserGlobalSettingsStoreError.self) { try store.save(value) }
    value.agentProfiles[0].model = "gpt"
    #expect(throws: Never.self) { try store.save(value) }
    value.customCommands = []
    #expect(throws: Never.self) { try store.save(value) }

    let reloaded = try disk.store(layout).load(initialValue: .default)
    #expect(reloaded.agentProfiles[0].model == "gpt")
    #expect(reloaded.customCommands.isEmpty)
    #expect(try disk.memory.load(layout.localURL) == invalid)
  }

  @Test func unreadableIndexDoesNotBlockProfileAddAndRemove() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    _ = try disk.store(layout).load(initialValue: .default)
    let conflict = Data("<<<<<<< HEAD".utf8)
    try disk.memory.save(conflict, layout.profilesIndexURL)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)

    value.agentProfiles.removeAll { $0.id == betaID }
    value.agentProfiles.append(AgentProfile(name: "Delta", runtime: .claude))
    #expect(throws: Never.self) { try store.save(value) }

    // The folders decide which profiles exist; the index is a hint.
    #expect(try disk.memory.load(layout.profilesIndexURL) == conflict)
    #expect(try disk.store(layout).load(initialValue: .default).agentProfiles.map(\.name) == ["Alpha", "Delta"])
  }

  // MARK: - Local values

  @Test func unreadableProfileKeepsItsLocalValues() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    _ = try disk.store(layout).load(initialValue: .default)
    let alphaURL = layout.profileURL(directoryName: alphaID.uuidString)
    let alpha = try disk.memory.load(alphaURL)
    try disk.memory.save(Data("<<<<<<< HEAD".utf8), alphaURL)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)

    value.agentProfiles[0].environmentOverrides = [AgentProfileEnvironmentOverride(name: "TOKEN", value: "t")]
    try store.save(value)
    try disk.memory.save(alpha, alphaURL)

    let repaired = try disk.store(layout).load(initialValue: .default)
    #expect(repaired.agentProfiles.first { $0.id == alphaID }?.environmentOverrides.first?.value == "sk-secret")
  }

  @Test func renamedRowDoesNotTakeTheValueOfItsOldName() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    _ = try disk.store(layout).load(initialValue: .default)
    // Another Mac renamed the variable; this Mac has a value for the old name only.
    let alphaURL = layout.profileURL(directoryName: alphaID.uuidString)
    let renamed = try text(alphaURL, in: disk).replacing("OPENAI_API_KEY", with: "OTHER_PROVIDER_KEY")
    try disk.memory.save(Data(renamed.utf8), alphaURL)

    let override = try #require(
      try disk.store(layout).load(initialValue: .default).agentProfiles[0].environmentOverrides.first)

    #expect(override.name == "OTHER_PROVIDER_KEY")
    #expect(!override.hasValue)
  }

  // MARK: - Migration safety

  @Test func migrationIsNotRepeatedWhenTheWholeFolderIsAway() throws {
    let disk = RecordingStorage()
    let portableOnly = UserGlobalSettings(
      customCommands: sample.customCommands,
      agentProfiles: [AgentProfile(id: betaID, name: "Beta", runtime: .claude)],
      didSeedAgentProfiles: true)
    _ = try seedLegacy(portableOnly, in: disk)
    #expect(try disk.store(layout).load(initialValue: .default) == portableOnly)

    // A checkout replaces the folder: for a moment it is not there.
    disk.memory.remove(layout.commandsURL)
    disk.memory.remove(layout.profilesIndexURL)
    disk.memory.remove(layout.profileURL(directoryName: betaID.uuidString))

    let loaded = try disk.store(layout).load(initialValue: .default)
    #expect(loaded.agentProfiles.isEmpty)
    #expect(loaded.customCommands.isEmpty)
    #expect(loaded.didSeedAgentProfiles)
  }

  @Test func missingIndexDoesNotReplayTheLegacyFile() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let first = disk.store(layout)
    var value = try first.load(initialValue: .default)
    value.agentProfiles[0].environmentOverrides[0].value = "sk-rotated"
    try first.save(value)
    disk.memory.remove(layout.profilesIndexURL)
    let conflict = Data("<<<<<<< HEAD".utf8)
    try disk.memory.save(conflict, layout.commandsURL)

    let loaded = try disk.store(layout).load(initialValue: .default)

    #expect(loaded.agentProfiles[0].environmentOverrides[0].value == "sk-rotated")
    #expect(loaded.didSeedAgentProfiles)
    #expect(try disk.memory.load(layout.commandsURL) == conflict)
  }

  @Test func interruptedMigrationRunsAgain() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    disk.failSaves(at: [layout.profilesIndexURL])
    #expect(throws: RecordingStorage.Failure.self) { try disk.store(layout).load(initialValue: .default) }

    disk.failSaves(at: [])

    #expect(try disk.store(layout).load(initialValue: .default) == sample)
  }

  // MARK: - Environment values

  @Test func overrideWithoutALocalValueIsNotApplied() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    _ = try disk.store(layout).load(initialValue: .default)
    // A second Mac receives the portable folder only.
    disk.memory.remove(layout.localURL)
    disk.memory.remove(legacyURL)
    let store = disk.store(layout)

    var value = try store.load(initialValue: .default)
    let override = value.agentProfiles[0].environmentOverrides[0]
    #expect(override.name == "OPENAI_API_KEY")
    #expect(!override.hasValue)
    #expect(AgentProfileEnvironmentPolicy.issue(for: override) == .missingValue)
    #expect(AgentProfileEnvironmentPolicy.effectiveOverrides([override]).isEmpty)

    disk.resetRecord()
    value.agentProfiles[0].environmentOverrides[0].value = "sk-second-mac"
    try store.save(value)

    #expect(disk.saved == [layout.localURL])
    let reloaded = try disk.store(layout).load(initialValue: .default)
    #expect(reloaded.agentProfiles[0].environmentOverrides[0].value == "sk-second-mac")
    #expect(reloaded.agentProfiles[0].environmentOverrides[0].hasValue)
  }

  // MARK: - Real files

  @Test func realFilesAreOwnerOnlyAndAProfileFolderWithOtherFilesStays() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "prowl-store-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let legacyURL = root.appending(path: "global.user.json")
    let legacy = try JSONEncoder().encode(sample)
    try legacy.write(to: legacyURL)
    let layout = UserGlobalSettingsLayout(legacyURL: legacyURL)
    let store = UserGlobalSettingsStore(layout: layout, storage: SettingsFileStorageKey.liveValue)

    var value = try store.load(initialValue: .default)
    #expect(value == sample)
    #expect(try Data(contentsOf: legacyURL) == legacy)
    for url in [layout.profilesIndexURL, layout.localURL, layout.profileURL(directoryName: alphaID.uuidString)] {
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
      #expect(attributes[.posixPermissions] as? Int == 0o600)
    }

    let notes = layout.profileDirectory(named: alphaID.uuidString).appending(path: "instructions.md")
    try Data("Keep me".utf8).write(to: notes)
    value.agentProfiles = []
    try store.save(value)

    let fileManager = FileManager.default
    #expect(
      !fileManager.fileExists(atPath: layout.profileDirectory(named: betaID.uuidString).path(percentEncoded: false)))
    #expect(fileManager.fileExists(atPath: notes.path(percentEncoded: false)))
    #expect(
      !fileManager.fileExists(atPath: layout.profileURL(directoryName: alphaID.uuidString).path(percentEncoded: false)))
    #expect(
      try UserGlobalSettingsStore(layout: layout, storage: SettingsFileStorageKey.liveValue)
        .load(initialValue: .default).agentProfiles.isEmpty)
  }
}

/// An in-memory disk that records the files that a store writes, and can fail a write.
private nonisolated final class RecordingStorage: @unchecked Sendable {
  struct Failure: Error {}

  let memory = InMemorySettingsFileStorage()
  private let lock = NSLock()
  private var record: [URL] = []
  private var failingSaves: Set<URL> = []

  var saved: [URL] { lock.withLock { record } }

  func resetRecord() {
    lock.withLock { record = [] }
  }

  func failSaves(at urls: Set<URL>) {
    lock.withLock { failingSaves = urls }
  }

  func store(_ layout: UserGlobalSettingsLayout) -> UserGlobalSettingsStore {
    UserGlobalSettingsStore(
      layout: layout,
      storage: SettingsFileStorage(
        load: { try self.memory.load($0) },
        save: { data, url in
          if self.lock.withLock({ self.failingSaves.contains(url) }) { throw Failure() }
          try self.memory.save(data, url)
          self.lock.withLock { self.record.append(url) }
        },
        list: { self.memory.list($0) },
        remove: { self.memory.remove($0) }
      ))
  }
}
