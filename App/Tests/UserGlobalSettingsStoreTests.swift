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

  @Test func unreadableLocalFileKeepsTheRowWithoutItsValue() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    _ = try disk.store(layout).load(initialValue: .default)
    let invalid = Data("invalid".utf8)
    try disk.memory.save(invalid, layout.localURL)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)

    value.agentProfiles[1].environmentOverrides = [AgentProfileEnvironmentOverride(name: "TOKEN", value: "t")]
    #expect(throws: UserGlobalSettingsStoreError.unreadableFiles([layout.localURL])) { try store.save(value) }

    #expect(try disk.memory.load(layout.localURL) == invalid)
    let row = try #require(
      try disk.store(layout).load(initialValue: .default).agentProfiles[1].environmentOverrides.first)
    #expect(row.name == "TOKEN")
    #expect(!row.hasValue)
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

  @Test func fileThatCannotBeWrittenDoesNotStopTheOtherFiles() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)
    let local = try disk.memory.load(layout.localURL)
    // For example, the user locked the file in Finder.
    disk.failSaves(at: [layout.localURL])

    value.agentProfiles[0].environmentOverrides[0].value = "sk-new"
    #expect(throws: RecordingStorage.Failure.self) { try store.save(value) }
    // The shared value keeps the first edit. The second edit is for a different file.
    value.agentProfiles[1].model = "opus"
    #expect(throws: Never.self) { try store.save(value) }

    #expect(try disk.memory.load(layout.localURL) == local)
    #expect(try disk.store(layout).load(initialValue: .default).agentProfiles[1].model == "opus")

    // The store tries the file again with each save, so the edit is stored when it can be.
    disk.failSaves(at: [])
    value.agentProfiles[1].model = "sonnet"
    try store.save(value)
    let reloaded = try disk.store(layout).load(initialValue: .default)
    #expect(reloaded.agentProfiles[0].environmentOverrides[0].value == "sk-new")
  }

  @Test func removedProfileStaysRemovedWhenItsValuesCannotBeRemoved() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)
    disk.failSaves(at: [layout.localURL])

    value.agentProfiles.removeAll { $0.id == alphaID }
    #expect(throws: RecordingStorage.Failure.self) { try store.save(value) }

    // Each file is valid without the others: the profile is gone, its values are not yet.
    #expect(try disk.store(layout).load(initialValue: .default).agentProfiles.map(\.name) == ["Beta"])
    #expect(try text(layout.localURL, in: disk).contains("sk-secret"))

    disk.failSaves(at: [])
    try store.save(value)
    #expect(try !text(layout.localURL, in: disk).contains("sk-secret"))
  }

  @Test func indexThatFailsToReadIsIsolated() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    _ = try disk.store(layout).load(initialValue: .default)
    disk.failLoads(at: [layout.profilesIndexURL])
    let store = disk.store(layout)

    var value = try store.load(initialValue: .default)
    #expect(value.didSeedAgentProfiles)
    #expect(value.agentProfiles.map(\.name) == ["Alpha", "Beta"])
    value.customCommands = []
    #expect(throws: Never.self) { try store.save(value) }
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

  @Test func profileWithABlankNameKeepsItsLocalValues() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    _ = try disk.store(layout).load(initialValue: .default)
    let alphaURL = layout.profileURL(directoryName: alphaID.uuidString)
    let blank = try text(alphaURL, in: disk).replacing(#""Alpha""#, with: #""  ""#)
    try disk.memory.save(Data(blank.utf8), alphaURL)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)
    #expect(value.agentProfiles.map(\.name) == ["Beta"])

    value.disabledWorkflowIDs.append("repo:/Projects/Other/x")
    try store.save(value)

    #expect(try text(layout.localURL, in: disk).contains("sk-secret"))
    #expect(try text(alphaURL, in: disk) == blank)
  }

  @Test func replacedValueRetiresTheValueOfTheOldName() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    _ = try disk.store(layout).load(initialValue: .default)
    let alphaURL = layout.profileURL(directoryName: alphaID.uuidString)
    let renamed = try text(alphaURL, in: disk).replacing("OPENAI_API_KEY", with: "OTHER_PROVIDER_KEY")
    try disk.memory.save(Data(renamed.utf8), alphaURL)
    let store = disk.store(layout)
    var value = try store.load(initialValue: .default)

    value.agentProfiles[0].environmentOverrides[0].value = "other-secret"
    try store.save(value)
    value.agentProfiles[0].environmentOverrides = []
    try store.save(value)

    let local = try text(layout.localURL, in: disk)
    #expect(!local.contains("sk-secret"))
    #expect(!local.contains("other-secret"))
  }

  // MARK: - Migration safety

  @Test func interruptedMigrationDoesNotReplaceLaterWrites() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    disk.failSaves(at: [layout.localURL])
    #expect(throws: RecordingStorage.Failure.self) { try disk.store(layout).load(initialValue: .default) }
    disk.failSaves(at: [])
    let conflict = Data("<<<<<<< HEAD".utf8)
    try disk.memory.save(conflict, layout.commandsURL)
    let alphaURL = layout.profileURL(directoryName: alphaID.uuidString)
    let pulled = try text(alphaURL, in: disk).replacing(#""Alpha""#, with: #""Alpha from Git""#)
    try disk.memory.save(Data(pulled.utf8), alphaURL)

    let loaded = try disk.store(layout).load(initialValue: .default)

    #expect(loaded.agentProfiles[0].name == "Alpha from Git")
    #expect(loaded.agentProfiles[0].environmentOverrides[0].value == "sk-secret")
    #expect(try disk.memory.load(layout.commandsURL) == conflict)
  }

  @Test func migrationKeepsAFileThatAppearsWhileItRuns() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let alphaURL = layout.profileURL(directoryName: alphaID.uuidString)
    let incoming = Data(#"{"id":"\#(alphaID.uuidString)","name":"Alpha from sync","runtime":"codex"}"#.utf8)
    // A sync client makes the file after the store found it missing.
    disk.beforeCreate = { url in
      if url == alphaURL { try? disk.memory.save(incoming, url) }
    }

    let loaded = try disk.store(layout).load(initialValue: .default)

    #expect(try disk.memory.load(alphaURL) == incoming)
    #expect(loaded.agentProfiles.map(\.name).contains("Alpha from sync"))
  }

  @Test func migrationThatCannotReachTheFolderIsNotRecordedAsComplete() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    let alphaURL = layout.profileURL(directoryName: alphaID.uuidString)
    // For example, the folder has wrong permissions: no create and no read.
    disk.failSaves(at: [alphaURL])
    disk.failLoads(at: [alphaURL])

    #expect(throws: RecordingStorage.Failure.self) { try disk.store(layout).load(initialValue: .default) }
    #expect(throws: SettingsFileStorageError.self) { try disk.memory.load(layout.localURL) }

    disk.failSaves(at: [])
    disk.failLoads(at: [])
    #expect(try disk.store(layout).load(initialValue: .default) == sample)
  }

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

  @Test func unreadableIndexDoesNotSeedAgain() throws {
    let disk = RecordingStorage()
    _ = try seedLegacy(sample, in: disk)
    _ = try disk.store(layout).load(initialValue: .default)
    try disk.memory.save(Data("invalid".utf8), layout.profilesIndexURL)

    let loaded = try disk.store(layout).load(initialValue: .default)

    #expect(loaded.didSeedAgentProfiles)
    #expect(loaded.agentProfiles.map(\.name) == ["Alpha", "Beta"])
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

/// An in-memory disk that records the files that a store writes, and can fail on request.
private nonisolated final class RecordingStorage: @unchecked Sendable {
  struct Failure: Error {}
  struct AlreadyExists: Error {}

  /// Runs before an exclusive creation looks at its destination.
  nonisolated(unsafe) var beforeCreate: (@Sendable (URL) -> Void)?

  let memory = InMemorySettingsFileStorage()
  private let lock = NSLock()
  private var record: [URL] = []
  private var failingSaves: Set<URL> = []
  private var failingLoads: Set<URL> = []

  var saved: [URL] { lock.withLock { record } }

  func resetRecord() {
    lock.withLock { record = [] }
  }

  func failSaves(at urls: Set<URL>) {
    lock.withLock { failingSaves = urls }
  }

  func failLoads(at urls: Set<URL>) {
    lock.withLock { failingLoads = urls }
  }

  func store(_ layout: UserGlobalSettingsLayout) -> UserGlobalSettingsStore {
    UserGlobalSettingsStore(
      layout: layout,
      storage: SettingsFileStorage(
        load: { url in
          if self.lock.withLock({ self.failingLoads.contains(url) }) { throw Failure() }
          return try self.memory.load(url)
        },
        save: { data, url in
          if self.lock.withLock({ self.failingSaves.contains(url) }) { throw Failure() }
          try self.memory.save(data, url)
          self.lock.withLock { self.record.append(url) }
        },
        create: { data, url, _ in
          self.beforeCreate?(url)
          if self.lock.withLock({ self.failingSaves.contains(url) }) { throw Failure() }
          guard (try? self.memory.load(url)) == nil else { throw AlreadyExists() }
          try self.memory.save(data, url)
          self.lock.withLock { self.record.append(url) }
        },
        list: { self.memory.list($0) },
        remove: { self.memory.remove($0) }
      ))
  }
}
