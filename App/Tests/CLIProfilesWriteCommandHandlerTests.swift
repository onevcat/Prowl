import Dependencies
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import Sharing
import Testing

@testable import Prowl

@MainActor
struct CLIProfilesWriteCommandHandlerTests {
  private let signer = AgentProfileRevisionSigner()

  private func makeHandler(
    catalog: @escaping @Sendable (AgentProfileRuntime) async -> AgentModelCatalog? = {
      AgentModelCatalog.builtIn(for: $0)
    },
    probeResults: [AgentProfileRuntime: AgentRuntimeAvailabilityProbeResult] = [:],
    iconStore: AgentProfileIconStore = .testValue,
    onRefresh: @escaping @MainActor () -> Void = {}
  ) -> ProfilesCommandHandler {
    var environment = ProfilesCommandHandler.Environment()
    environment.refreshAvailability = { onRefresh() }
    environment.modelCatalog = catalog
    environment.signer = signer
    environment.iconStore = iconStore
    return ProfilesCommandHandler(environment: environment) {
      @Shared(.userGlobalSettings) var settings
      return ProfilesRuntimeSnapshot(profiles: settings.agentProfiles, probeResults: probeResults)
    }
  }

  private func send(_ command: Command, to handler: ProfilesCommandHandler) async -> CommandResponse {
    await handler.handle(envelope: CommandEnvelope(output: .json, command: command))
  }

  private func written(_ response: CommandResponse) throws -> ProfilesWriteCommandPayload {
    #expect(response.ok, "\(response.error?.code ?? "") \(response.error?.message ?? "")")
    return try #require(response.data).decode(as: ProfilesWriteCommandPayload.self)
  }

  // MARK: - list

  @Test(.dependencies) func listCarriesRevisionModesAndTheAdvancedMark() async throws {
    var advanced = AgentProfile(name: "Yolo by flags", runtime: .claude)
    advanced.extraArguments = "--dangerously-skip-permissions"
    var follows = AgentProfile(name: "Flags", runtime: .claude)
    follows.extraArguments = "--verbose"
    var picked = AgentProfile(name: "Picked", runtime: .claude)
    picked.executionMode = .unrestricted
    let plain = AgentProfile(name: "Plain", runtime: .claude)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [advanced, follows, picked, plain] }

    let response = await send(.profiles(ProfilesInput()), to: makeHandler())

    let profiles = try #require(response.data).decode(as: ProfilesCommandPayload.self).profiles
    #expect(profiles.map(\.executionMode) == ["standard", "standard", "unrestricted", "standard"])
    #expect(
      profiles.map(\.effectiveExecutionMode) == [.unrestricted, .followsExtraArguments, .unrestricted, .standard])
    #expect(profiles.map(\.hasAdvanced) == [true, true, false, false])
    #expect(profiles[3].revision == (try signer.revision(of: plain)))
    #expect(Set(profiles.compactMap(\.revision)).count == 4)
  }

  @Test func theRevisionChangesWithAnyFieldAndWithTheKey() throws {
    var profile = AgentProfile(name: "Codex", runtime: .codex)
    let first = try signer.revision(of: profile)
    #expect(try signer.revision(of: profile) == first)

    profile.environmentOverrides = [AgentProfileEnvironmentOverride(name: "TOKEN", value: "secret")]
    let second = try signer.revision(of: profile)
    #expect(second != first)
    profile.environmentOverrides[0].value = "other"
    #expect(try signer.revision(of: profile) != second)

    // A new run of the app has a new key: an old token never matches.
    #expect(try AgentProfileRevisionSigner().revision(of: profile) != (try signer.revision(of: profile)))
  }

  // MARK: - runtimes

  @Test(.dependencies) func runtimesStartsTheProbeAndListsWhatEachRuntimeCanSet() async throws {
    var stored = AgentProfile(name: "Custom", runtime: .codex)
    stored.model = "my-gateway-model"
    stored.reasoningEffort = "turbo"
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [stored] }
    let checkedAt = Date(timeIntervalSince1970: 1_787_390_000)
    var refreshes = 0
    let handler = makeHandler(
      catalog: { runtime in
        runtime == .codex
          ? AgentModelCatalog(
            models: [.init(id: "gpt-5.6-sol", reasoningEfforts: ["low", "high"])], primaryCount: 1,
            source: .installedAgent)
          : AgentModelCatalog.builtIn(for: runtime)
      },
      probeResults: [
        .codex: AgentRuntimeAvailabilityProbeResult(isAvailable: true, checkedAt: checkedAt),
        .claude: AgentRuntimeAvailabilityProbeResult(isAvailable: false, checkedAt: checkedAt),
      ],
      onRefresh: { refreshes += 1 }
    )

    let response = await send(.profilesRuntimes(ProfilesRuntimesInput()), to: handler)

    #expect(refreshes == 1)
    #expect(response.command == "profiles.runtimes")
    #expect(response.schemaVersion == "prowl.cli.profiles.runtimes.v1")
    let payload = try #require(response.data).decode(as: ProfilesRuntimesCommandPayload.self)
    #expect(payload.runtimes.map(\.runtime) == AgentProfileRuntime.allCases.map(\.rawValue))
    #expect(payload.count == payload.runtimes.count)

    let codex = try #require(payload.runtimes.first { $0.runtime == "codex" })
    #expect(codex.name == "Codex")
    #expect(codex.availability == ProfilesCommandAvailability(status: .available))
    #expect(codex.supportsModel && codex.supportsReasoningEffort)
    #expect(codex.executionModes == ["standard", "unrestricted"])
    // The catalog of the installed agent first, then a value that a stored Profile uses.
    #expect(
      codex.models == [
        ProfilesCommandModel(id: "gpt-5.6-sol", reasoningEfforts: ["low", "high"]),
        ProfilesCommandModel(id: "my-gateway-model"),
      ])
    #expect(codex.reasoningEfforts.last == "turbo")
    #expect(codex.reasoningEfforts.contains("high"))

    let claude = try #require(payload.runtimes.first { $0.runtime == "claude" })
    #expect(claude.availability.status == .unavailable)

    for runtime in payload.runtimes {
      let id = try #require(AgentProfileRuntime(rawValue: runtime.runtime))
      let adapter = try #require(AgentRuntimeAdapterRegistry.profileAdapter(for: id))
      #expect(runtime.supportsModel == adapter.supportsModelSelection)
      #expect(runtime.supportsProjectTrust == (adapter.projectTrust != nil))
      #expect(runtime.supportsModel || runtime.models.isEmpty)
      #expect(runtime.supportsReasoningEffort || runtime.reasoningEfforts.isEmpty)
    }
  }

  // MARK: - add

  @Test(.dependencies) func addFromFieldsStoresTheProfileAtTheEnd() async throws {
    let existing = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [existing] }
    let id = UUID()

    let response = await send(
      .profilesAdd(
        ProfilesAddInput(
          id: id.uuidString, name: " Reviewer ", runtime: "claude", model: "opus", reasoningEffort: "high",
          executionMode: "standard")),
      to: makeHandler()
    )

    #expect(response.command == "profiles.add")
    #expect(response.schemaVersion == "prowl.cli.profiles.add.v1")
    let payload = try written(response)
    #expect(payload.created == true)
    let expected = AgentProfile(id: id, name: "Reviewer", runtime: .claude, model: "opus", reasoningEffort: "high")
    #expect(settings.agentProfiles == [existing, expected])
    #expect(payload.profile.id == id.uuidString)
    #expect(payload.profile.revision == (try signer.revision(of: expected)))
  }

  @Test func addWithAKnownIDReturnsTheStoredProfileAndTestsAndWritesNothing() async throws {
    let disk = SettingsTestStorage()
    let saves = LockIsolated(0)
    let storage = SettingsFileStorage(
      load: disk.storage.load,
      save: { data, url in
        saves.withValue { $0 += 1 }
        try disk.storage.save(data, url)
      }
    )
    try await withDependencies {
      $0.settingsFileStorage = storage
    } operation: {
      let stored = AgentProfile(name: "Reviewer", runtime: .claude, model: "opus")
      @Shared(.userGlobalSettings) var settings
      $settings.withLock { $0.agentProfiles = [stored] }
      let savesBefore = saves.value
      let handler = makeHandler()

      // A repeat after a restart of Prowl: the revision of the source is from the old run.
      let response = await send(
        .profilesAdd(
          ProfilesAddInput(
            id: stored.id.uuidString, name: "Other", duplicateOf: UUID().uuidString, sourceRevision: "old-run")),
        to: handler
      )

      let payload = try written(response)
      #expect(payload.created == false)
      #expect(payload.profile.name == "Reviewer")
      #expect(settings.agentProfiles == [stored])
      // The repeat does not write the settings file: it would replace an edit made to the
      // file after the first add. A refused request does not write it either.
      let refused = await send(
        .profilesAdd(ProfilesAddInput(id: UUID().uuidString, name: "A", runtime: "no-such-runtime")), to: handler)
      #expect(refused.error?.code == "INVALID_ARGUMENT")
      #expect(saves.value == savesBefore)
    }
  }

  @Test(.dependencies) func duplicateKeepsTheMacOnlySettingsButNotTheDedicatedHome() async throws {
    var source = AgentProfile(
      name: "Work", isEnabled: false, runtime: .codex, icon: .sfSymbol("briefcase"), model: "gpt-5.6-sol")
    source.description = "Writes code.\nNot for reviews."
    source.extraArguments = "--search"
    source.environmentOverrides = [AgentProfileEnvironmentOverride(name: "OPENAI_BASE_URL", value: "https://example")]
    source.bindsDedicatedHome = true
    source.placement = .split
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [source] }
    let id = UUID()

    let response = await send(
      .profilesAdd(
        ProfilesAddInput(
          id: id.uuidString, reasoningEffort: "high", duplicateOf: source.id.uuidString,
          sourceRevision: try signer.revision(of: source))),
      to: makeHandler()
    )

    let payload = try written(response)
    var expected = source
    expected.id = id
    expected.name = "Work Copy"
    expected.isEnabled = true
    expected.reasoningEffort = "high"
    expected.bindsDedicatedHome = false
    #expect(settings.agentProfiles == [source, expected])
    #expect(payload.profile.hasAdvanced == true)
    #expect(payload.profile.effectiveExecutionMode == .followsExtraArguments)
  }

  @Test(.dependencies) func duplicateGetsItsOwnCopyOfTheIconImage() async throws {
    let folder = try TemporaryProfileFolder()
    var source = AgentProfile(name: "Work", runtime: .codex, color: .purple)
    let filename = try folder.store.importImage(try folder.writeSVG(), source.id)
    source.icon = .userImage(filename: filename)
    var broken = AgentProfile(name: "Broken", runtime: .codex)
    broken.icon = .userImage(filename: "icon-\(UUID().uuidString).png")
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [source, broken] }
    let handler = makeHandler(iconStore: folder.store)
    let (copyID, brokenCopyID) = (UUID(), UUID())

    for (id, original) in [(copyID, source), (brokenCopyID, broken)] {
      _ = try written(
        await send(
          .profilesAdd(
            ProfilesAddInput(
              id: id.uuidString, duplicateOf: original.id.uuidString,
              sourceRevision: try signer.revision(of: original))),
          to: handler))
    }

    let copy = try #require(settings.agentProfiles.first { $0.id == copyID })
    #expect(copy.icon == source.icon)
    #expect(copy.color == .purple)
    #expect(folder.files(of: copyID) == [filename])
    #expect(folder.files(of: source.id) == [filename])
    // Without the image the duplicate uses the brand icon.
    #expect(settings.agentProfiles.first { $0.id == brokenCopyID }?.icon == nil)
  }

  @Test(.dependencies) func duplicateOfAProfileThatChangedIsAConflict() async throws {
    var source = AgentProfile(name: "Work", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [source] }
    let seen = try signer.revision(of: source)
    source.extraArguments = "--dangerously-bypass-approvals-and-sandbox"
    $settings.withLock { $0.agentProfiles = [source] }

    let response = await send(
      .profilesAdd(
        ProfilesAddInput(id: UUID().uuidString, duplicateOf: source.id.uuidString, sourceRevision: seen)),
      to: makeHandler()
    )

    #expect(response.error?.code == "PROFILE_CONFLICT")
    #expect(settings.agentProfiles == [source])
  }

  @Test(.dependencies) func aDuplicateThatRunsUnrestrictedByItsArgumentsNeedsTheConfirmation() async throws {
    var source = AgentProfile(name: "Yolo", runtime: .codex)
    source.extraArguments = "--dangerously-bypass-approvals-and-sandbox"
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [source] }
    let id = UUID()
    let input = ProfilesAddInput(
      id: id.uuidString, executionMode: "standard", duplicateOf: source.id.uuidString,
      sourceRevision: try signer.revision(of: source))
    let handler = makeHandler()

    let refused = await send(.profilesAdd(input), to: handler)

    #expect(refused.error?.code == "UNRESTRICTED_NEEDS_CONFIRMATION")
    #expect(
      try #require(refused.error?.details).decode(as: ProfilesUnrestrictedDetails.self)
        == ProfilesUnrestrictedDetails(effectiveExecutionMode: .unrestricted, cause: .extraArguments))
    #expect(settings.agentProfiles == [source])

    let confirmed = await send(
      .profilesAdd(
        ProfilesAddInput(
          id: id.uuidString, executionMode: "standard", duplicateOf: source.id.uuidString,
          sourceRevision: input.sourceRevision, confirmUnrestricted: true)),
      to: handler
    )

    #expect(try written(confirmed).profile.effectiveExecutionMode == .unrestricted)
    #expect(settings.agentProfiles.count == 2)
  }

  @Test(.dependencies) func addRefusesBadInputAndStoresNothing() async throws {
    let source = AgentProfile(name: "Work", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [source] }
    let handler = makeHandler()
    let id = UUID().uuidString
    let revision = try signer.revision(of: source)
    let noModelRuntime = try #require(
      AgentProfileRuntime.allCases.first {
        AgentRuntimeAdapterRegistry.profileAdapter(for: $0)?.supportsModelSelection == false
      })
    let noModeRuntime = try #require(
      AgentProfileRuntime.allCases.first {
        AgentRuntimeAdapterRegistry.profileAdapter(for: $0)?.executionModeOptions.contains(.unrestricted) == false
      })

    let invalid: [ProfilesAddInput] = [
      ProfilesAddInput(id: "not-a-uuid", name: "A", runtime: "claude"),
      ProfilesAddInput(id: id, name: "A", runtime: "no-such-runtime"),
      ProfilesAddInput(id: id, name: "A"),
      ProfilesAddInput(id: id, runtime: "claude"),
      ProfilesAddInput(id: id, name: "   ", runtime: "claude"),
      ProfilesAddInput(id: id, name: "A\nB", runtime: "claude"),
      ProfilesAddInput(id: id, name: String(repeating: "a", count: 257), runtime: "claude"),
      ProfilesAddInput(id: id, name: "A", runtime: "claude", executionMode: "yolo"),
      ProfilesAddInput(id: id, name: "A", runtime: noModelRuntime.rawValue, model: "x"),
      ProfilesAddInput(id: id, name: "A", runtime: noModeRuntime.rawValue, executionMode: "unrestricted"),
      ProfilesAddInput(id: id, duplicateOf: source.id.uuidString),
      ProfilesAddInput(id: id, runtime: "claude", duplicateOf: source.id.uuidString, sourceRevision: revision),
    ]
    for input in invalid {
      let response = await send(.profilesAdd(input), to: handler)
      #expect(response.error?.code == "INVALID_ARGUMENT", "\(input)")
    }
    let missing = await send(
      .profilesAdd(ProfilesAddInput(id: id, duplicateOf: UUID().uuidString, sourceRevision: revision)), to: handler)
    #expect(missing.error?.code == "PROFILE_NOT_FOUND")
    #expect(settings.agentProfiles == [source])
  }

  // MARK: - update

  @Test(.dependencies) func updateChangesOnlyTheGivenFieldsAndAnEmptyValueClears() async throws {
    var stored = AgentProfile(name: "Reviewer", runtime: .claude, model: "opus", reasoningEffort: "high")
    stored.extraArguments = "--verbose"
    stored.icon = .sfSymbol("wand.and.stars")
    let other = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [stored, other] }

    let response = await send(
      .profilesUpdate(
        ProfilesUpdateInput(
          id: stored.id.uuidString, baseRevision: try signer.revision(of: stored), name: "Deep", model: "")),
      to: makeHandler()
    )

    #expect(response.command == "profiles.update")
    #expect(response.schemaVersion == "prowl.cli.profiles.update.v1")
    let payload = try written(response)
    var expected = stored
    expected.name = "Deep"
    expected.model = nil
    #expect(settings.agentProfiles == [expected, other])
    #expect(payload.created == nil)
    #expect(payload.profile.revision == (try signer.revision(of: expected)))
    #expect(payload.profile.revision != (try signer.revision(of: stored)))
  }

  @Test(.dependencies) func updateWithAnOldRevisionIsAConflictAlsoForAMacOnlyField() async throws {
    var stored = AgentProfile(name: "Reviewer", runtime: .claude)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [stored] }
    let seen = try signer.revision(of: stored)
    // The Mac changes a field that the caller cannot read.
    stored.environmentOverrides = [AgentProfileEnvironmentOverride(name: "TOKEN", value: "secret")]
    $settings.withLock { $0.agentProfiles = [stored] }

    let response = await send(
      .profilesUpdate(ProfilesUpdateInput(id: stored.id.uuidString, baseRevision: seen, model: "opus")),
      to: makeHandler()
    )

    #expect(response.error?.code == "PROFILE_CONFLICT")
    #expect(settings.agentProfiles == [stored])
  }

  @Test(.dependencies) func updateToUnrestrictedNeedsTheConfirmationForTheSameRevision() async throws {
    let stored = AgentProfile(name: "Reviewer", runtime: .claude)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [stored] }
    let revision = try signer.revision(of: stored)
    let handler = makeHandler()

    let refused = await send(
      .profilesUpdate(
        ProfilesUpdateInput(id: stored.id.uuidString, baseRevision: revision, executionMode: "unrestricted")),
      to: handler
    )

    #expect(refused.error?.code == "UNRESTRICTED_NEEDS_CONFIRMATION")
    #expect(
      try #require(refused.error?.details).decode(as: ProfilesUnrestrictedDetails.self)
        == ProfilesUnrestrictedDetails(effectiveExecutionMode: .unrestricted, cause: .executionMode))
    #expect(settings.agentProfiles == [stored])

    let confirmed = await send(
      .profilesUpdate(
        ProfilesUpdateInput(
          id: stored.id.uuidString, baseRevision: revision, executionMode: "unrestricted",
          confirmUnrestricted: true)),
      to: handler
    )

    #expect(try written(confirmed).profile.executionMode == "unrestricted")
    #expect(settings.agentProfiles.first?.executionMode == .unrestricted)
  }

  @Test(.dependencies) func folderTrustIsStoredOnlyForARuntimeThatCanTrust() async throws {
    let piProfile = AgentProfile(name: "Pi", runtime: .pi)
    let codex = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [piProfile, codex] }
    let handler = makeHandler()

    let trusted = await send(
      .profilesUpdate(
        ProfilesUpdateInput(
          id: piProfile.id.uuidString, baseRevision: try signer.revision(of: piProfile), trustProjectFolders: true)
      ),
      to: handler
    )
    #expect(try written(trusted).profile.trustProjectFolders == true)
    #expect(settings.agentProfiles.first?.trustsProjectFolders == true)

    let refused = await send(
      .profilesUpdate(
        ProfilesUpdateInput(
          id: codex.id.uuidString, baseRevision: try signer.revision(of: codex), trustProjectFolders: true)),
      to: handler
    )
    #expect(refused.error?.code == "INVALID_ARGUMENT")
    #expect(settings.agentProfiles.last == codex)

    // Turning it off is a no-op for a runtime that cannot trust, not an error.
    let off = await send(
      .profilesUpdate(
        ProfilesUpdateInput(
          id: codex.id.uuidString, baseRevision: try signer.revision(of: codex), trustProjectFolders: false)),
      to: handler
    )
    #expect(try written(off).profile.trustProjectFolders == false)

    let added = await send(
      .profilesAdd(
        ProfilesAddInput(id: UUID().uuidString, name: "Pi · Trusted", runtime: "pi", trustProjectFolders: true)),
      to: handler
    )
    #expect(try written(added).profile.trustProjectFolders == true)
    #expect(settings.agentProfiles.last?.trustsProjectFolders == true)
  }

  @Test(.dependencies) func updateRefusesBadInputAndStoresNothing() async throws {
    let stored = AgentProfile(name: "Reviewer", runtime: .claude)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [stored] }
    let revision = try signer.revision(of: stored)
    let handler = makeHandler()
    let id = stored.id.uuidString

    for input in [
      ProfilesUpdateInput(id: "Reviewer", baseRevision: revision, model: "opus"),
      ProfilesUpdateInput(id: id, baseRevision: revision),
      ProfilesUpdateInput(id: id, baseRevision: revision, name: "  "),
      ProfilesUpdateInput(id: id, baseRevision: revision, executionMode: "yolo"),
      ProfilesUpdateInput(id: id, baseRevision: revision, model: "a\u{0}b"),
    ] {
      let response = await send(.profilesUpdate(input), to: handler)
      #expect(response.error?.code == "INVALID_ARGUMENT", "\(input)")
    }
    let missing = await send(
      .profilesUpdate(ProfilesUpdateInput(id: UUID().uuidString, baseRevision: revision, model: "opus")),
      to: handler)
    #expect(missing.error?.code == "PROFILE_NOT_FOUND")
    #expect(settings.agentProfiles == [stored])
  }

  @Test func aWriteThatCannotBeSavedFailsAndLeavesNothingBehind() async throws {
    let disk = SettingsTestStorage()
    let diskFails = LockIsolated(false)
    struct DiskFull: Error {}
    let storage = SettingsFileStorage(
      load: disk.storage.load,
      save: { data, url in
        if diskFails.value { throw DiskFull() }
        try disk.storage.save(data, url)
      }
    )
    try await withDependencies {
      $0.settingsFileStorage = storage
    } operation: {
      let stored = AgentProfile(name: "Reviewer", runtime: .claude)
      @Shared(.userGlobalSettings) var settings
      $settings.withLock {
        $0.agentProfiles = [stored]
        $0.disabledWorkflowIDs = ["user/review"]
      }
      let handler = makeHandler()
      let id = UUID()
      let add = ProfilesAddInput(id: id.uuidString, name: "Deep", runtime: "claude", model: "opus")
      let update = ProfilesUpdateInput(
        id: stored.id.uuidString, baseRevision: try signer.revision(of: stored), model: "opus")

      diskFails.setValue(true)
      let failedAdd = await send(.profilesAdd(add), to: handler)
      let failedUpdate = await send(.profilesUpdate(update), to: handler)

      #expect(failedAdd.error?.code == "PROFILES_FAILED")
      #expect(failedUpdate.error?.code == "PROFILES_FAILED")
      // Nothing stays in memory that a later read or a repeat would take as stored.
      #expect(settings.agentProfiles == [stored])
      #expect(settings.disabledWorkflowIDs == ["user/review"])

      // The disk works again: the same requests are stored, and the add is a real add.
      diskFails.setValue(false)
      let retriedAdd = try written(await send(.profilesAdd(add), to: handler))
      let retriedUpdate = try written(await send(.profilesUpdate(update), to: handler))

      #expect(retriedAdd.created == true)
      #expect(retriedUpdate.profile.model == "opus")
      var expected = stored
      expected.model = "opus"
      #expect(
        settings.agentProfiles
          == [expected, AgentProfile(id: id, name: "Deep", runtime: .claude, model: "opus")])
      #expect(settings.disabledWorkflowIDs == ["user/review"])
      let saved = try storedUserGlobalSettings(anchoredAt: ProwlPaths.userGlobalSettingsURL, in: disk.storage)
      #expect(saved == settings)
    }
  }

  @Test(.dependencies) func aWriteShowsInAnOpenEditorAndKeepsItsLaterEdit() async throws {
    let stored = AgentProfile(name: "Reviewer", runtime: .claude)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [stored] }
    var editor = AgentProfileEditorFeature.State(profile: stored)

    let response = await send(
      .profilesUpdate(
        ProfilesUpdateInput(id: stored.id.uuidString, baseRevision: try signer.revision(of: stored), model: "opus")),
      to: makeHandler()
    )

    #expect(response.ok)
    #expect(editor.profile.model == "opus")
    editor.profile.name = "Deep"
    #expect(settings.agentProfiles.first?.model == "opus")
    #expect(settings.agentProfiles.first?.name == "Deep")
  }
}
