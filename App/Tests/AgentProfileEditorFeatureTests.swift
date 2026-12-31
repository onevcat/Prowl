import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import Sharing
import Testing

@testable import Prowl

@MainActor
struct AgentProfileEditorFeatureTests {
  @Test(.dependencies) func anEditChangesOneFieldOfTheStoredProfile() async {
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    }

    await store.send(.binding(.set(\.profile.name, "Codex · Deep"))) {
      $0.profile.name = "Codex · Deep"
    }
    #expect(settings.agentProfiles.first?.name == "Codex · Deep")
  }

  @Test(.dependencies) func theOpenEditorShowsAChangeFromAnotherWriterAndKeepsItOnTheNextEdit() async {
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    }

    // The phone changes the model while the page is open (docs-ai 099).
    $settings.withLock { settings in
      _ = settings.updateAgentProfile(profile.id) { $0.model = "gpt-5.6-sol" }
    }
    #expect(store.state.profile.model == "gpt-5.6-sol")

    // The next edit on the Mac changes only its own field.
    await store.send(.binding(.set(\.profile.name, "Codex · Deep"))) {
      $0.profile.name = "Codex · Deep"
    }
    var expected = profile
    expected.name = "Codex · Deep"
    expected.model = "gpt-5.6-sol"
    #expect(settings.agentProfiles == [expected])
  }

  @Test(.dependencies) func theNameFieldKeepsWhatThePersonTypesWhileTheStoredNameStaysValid() async {
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    }

    // A blank name never reaches the disk: decode-time normalization would drop the
    // Profile. The field stays blank and the stored Profile keeps its last name.
    await store.send(.binding(.set(\.profile.name, "   "))) {
      $0.profile.name = "   "
    }
    #expect(store.state.profile.name == "   ")
    #expect(settings.agentProfiles.first?.name == "Codex")

    // A space at the end stays in the field, so the next word can follow it.
    await store.send(.binding(.set(\.profile.name, "Codex "))) {
      $0.profile.name = "Codex "
    }
    #expect(store.state.profile.name == "Codex ")
    #expect(settings.agentProfiles.first?.name == "Codex")

    await store.send(.binding(.set(\.profile.name, "Codex · Deep"))) {
      $0.profile.name = "Codex · Deep"
    }
    #expect(settings.agentProfiles.first?.name == "Codex · Deep")

    // A name from another writer replaces text that no longer stands for the stored name.
    $settings.withLock { settings in
      _ = settings.updateAgentProfile(profile.id) { $0.name = "Renamed" }
    }
    #expect(store.state.profile.name == "Renamed")
  }

  @Test(.dependencies) func aNameFromAnotherWriterReplacesAClearedNameField() async {
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    }

    await store.send(.binding(.set(\.profile.name, ""))) {
      $0.profile.name = ""
    }
    #expect(store.state.profile.name.isEmpty)

    // The phone renames the Profile while the field on the Mac is empty.
    $settings.withLock { settings in
      _ = settings.updateAgentProfile(profile.id) { $0.name = "Renamed" }
    }
    #expect(store.state.profile.name == "Renamed")

    // An edit of another field on the Mac keeps the new name, in the field and on disk.
    await store.send(.binding(.set(\.profile.model, "gpt-5.6-sol"))) {
      $0.profile.model = "gpt-5.6-sol"
    }
    #expect(store.state.profile.name == "Renamed")
    var expected = profile
    expected.name = "Renamed"
    expected.model = "gpt-5.6-sol"
    #expect(settings.agentProfiles == [expected])
  }

  @Test(.dependencies) func changingRuntimeClearsRuntimeSpecificConfiguration() async {
    var profile = AgentProfile(name: "Codex", runtime: .codex)
    profile.model = "gpt-5.6-sol"
    profile.reasoningEffort = "xhigh"
    profile.extraArguments = "--search"
    profile.environmentOverrides = [
      AgentProfileEnvironmentOverride(name: "OPENAI_BASE_URL", value: "https://api.deepseek.com/v1")
    ]
    profile.executionMode = .unrestricted
    profile.icon = .sfSymbol("wand.and.stars")
    profile.description = "Reviews a change."
    profile.placement = .split
    profile.splitDirection = .left
    profile.bindsDedicatedHome = true
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    }

    await store.send(.runtimeChanged(.claude)) {
      $0.profile.runtime = .claude
      $0.profile.model = nil
      $0.profile.reasoningEffort = nil
      $0.profile.extraArguments = ""
      $0.profile.environmentOverrides = []
      $0.profile.executionMode = .standard
      $0.profile.icon = .sfSymbol("wand.and.stars")
      $0.profile.description = "Reviews a change."
      $0.profile.placement = .split
      $0.profile.splitDirection = .left
      $0.profile.bindsDedicatedHome = true
    }
  }

  @Test(.dependencies) func changingToRuntimeWithoutIsolationClearsDedicatedHomeBinding() async {
    var profile = AgentProfile(name: "Codex", runtime: .codex)
    profile.bindsDedicatedHome = true
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    }

    await store.send(.runtimeChanged(.cursor)) {
      $0.profile.runtime = .cursor
      $0.profile.bindsDedicatedHome = false
    }
  }

  @Test(.dependencies) func changingToRuntimeWithoutExecutionSelectionClearsUnrestrictedMode() async {
    var profile = AgentProfile(name: "Codex", runtime: .codex)
    profile.executionMode = .unrestricted
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    }

    await store.send(.runtimeChanged(.pi)) {
      $0.profile.runtime = .pi
      $0.profile.executionMode = .standard
    }
  }

  @Test func suggestionSelectionDistinguishesCustomValuesFromRuntimeDefault() {
    let suggestions = ["low", "medium", "high"]

    #expect(AgentProfileSuggestionSelection(value: nil, suggestions: suggestions) == .runtimeDefault)
    #expect(AgentProfileSuggestionSelection(value: "medium", suggestions: suggestions) == .suggestion("medium"))
    #expect(
      AgentProfileSuggestionSelection(value: "gateway-specific", suggestions: suggestions)
        == .custom("gateway-specific"))
    #expect(AgentProfileSuggestionSelection.custom("gateway-specific").value == "gateway-specific")
  }

  @Test(.dependencies) func settingProfileIconChangesTheStoredProfile() async {
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    }

    await store.send(.setIcon(.sfSymbol("wand.and.stars"))) {
      $0.profile.icon = .sfSymbol("wand.and.stars")
    }

    await store.send(.setIcon(nil)) {
      $0.profile.icon = nil
    }
  }

  @Test(.dependencies) func settingAndClearingTheColorChangesOnlyTheColor() async {
    var profile = AgentProfile(name: "Codex", runtime: .codex)
    profile.icon = .sfSymbol("wand.and.stars")
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    }

    await store.send(.setColor(.purple)) { $0.profile.color = .purple }
    #expect(settings.agentProfiles.first?.icon == .sfSymbol("wand.and.stars"))
    await store.send(.setColor(nil)) { $0.profile.color = nil }
  }

  @Test(.dependencies) func anImportedImageReplacesTheOldImageAndClearingRemovesIt() async throws {
    let folder = try TemporaryProfileFolder()
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    } withDependencies: {
      $0[AgentProfileIconStore.self] = folder.store
    }
    store.exhaustivity = .off
    let source = try folder.writeSVG()

    await store.send(.importIconImage(source)).finish()
    let first = try #require(settings.agentProfiles.first?.icon?.storedImageFilename)
    #expect(folder.files(of: profile.id) == [first])

    await store.send(.importIconImage(source)).finish()
    let second = try #require(settings.agentProfiles.first?.icon?.storedImageFilename)
    #expect(second != first)
    #expect(folder.files(of: profile.id) == [second])

    await store.send(.setIcon(nil)).finish()
    #expect(settings.agentProfiles.first?.icon == nil)
    #expect(folder.files(of: profile.id).isEmpty)
  }

  @Test(.dependencies) func anImageThatCannotBeReadShowsAnAlertAndKeepsTheIcon() async throws {
    let folder = try TemporaryProfileFolder()
    let profile = AgentProfile(name: "Codex", runtime: .codex, icon: .sfSymbol("star"))
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    } withDependencies: {
      $0[AgentProfileIconStore.self] = folder.store
    }
    let source = try folder.write(Data("not an image".utf8), name: "a.png")

    let message = "Prowl cannot read this file as an image."
    await store.send(.importIconImage(source))
    await store.receive(\.iconImageImportFailed) {
      $0.alert = AgentProfileEditorFeature.iconImageImportAlert(message: message)
    }
    #expect(settings.agentProfiles == [profile])
  }

  @Test(.dependencies) func anImportForARemovedProfileLeavesNoFile() async throws {
    let folder = try TemporaryProfileFolder()
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    } withDependencies: {
      $0[AgentProfileIconStore.self] = folder.store
    }

    await store.send(.importIconImage(try folder.writeSVG())).finish()
    #expect(folder.files(of: profile.id).isEmpty)
  }

  @Test(.dependencies) func addingAndRemovingEnvironmentOverrideRows() async {
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    } withDependencies: {
      $0.uuid = .incrementing
    }

    let rowID = UUID(0)
    await store.send(.addEnvironmentOverride) {
      $0.profile.environmentOverrides = [AgentProfileEnvironmentOverride(id: rowID)]
    }

    await store.send(.removeEnvironmentOverride(rowID)) {
      $0.profile.environmentOverrides = []
    }
  }

  @Test(.dependencies) func unrestrictedRequiresExplicitConfirmation() async {
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    }

    // Nothing is stored until the person confirms.
    await store.send(.executionModeChanged(.unrestricted)) {
      $0.alert = AgentProfileEditorFeature.unrestrictedAlert()
    }
    #expect(settings.agentProfiles.first?.executionMode == .standard)

    await store.send(.alert(.presented(.confirmUnrestricted))) {
      $0.alert = nil
      $0.confirmUnrestricted()
    }
    #expect(settings.agentProfiles.first?.executionMode == .unrestricted)

    // Back to standard needs no confirmation; unrestricted asks again.
    await store.send(.executionModeChanged(.standard)) {
      $0.profile.executionMode = .standard
    }
    await store.send(.executionModeChanged(.unrestricted)) {
      $0.alert = AgentProfileEditorFeature.unrestrictedAlert()
    }
  }

  @Test(.dependencies) func aBindingCannotStoreUnrestrictedWithoutTheConfirmation() async {
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: profile)) {
      AgentProfileEditorFeature()
    }

    // A whole-Profile write that carries unrestricted stores its other fields only.
    var edited = profile
    edited.executionMode = .unrestricted
    edited.model = "gpt-5.6-sol"
    await store.send(.binding(.set(\.profile, edited))) {
      $0.profile = edited
    }
    #expect(settings.agentProfiles.first?.executionMode == .standard)
    #expect(settings.agentProfiles.first?.model == "gpt-5.6-sol")
  }

  @Test(.dependencies) func removingBoundProfileConfirmsAndDelegatesTrash() async {
    var bound = AgentProfile(name: "Codex · Work", runtime: .codex)
    bound.bindsDedicatedHome = true
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [bound] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: bound)) {
      AgentProfileEditorFeature()
    }

    await store.send(.removeTapped) {
      $0.alert = AgentProfileEditorFeature.removalAlert(profile: bound, hasProfileHome: true)
    }
    await store.send(.alert(.presented(.removeTrashingFiles))) {
      $0.alert = nil
    }
    await store.receive(\.delegate.removeProfile)
  }

  @Test(.dependencies) func unboundProfileWithHomeOnDiskStillConfirmsRemoval() async {
    // bind → launch (home created) → unbind → remove: the gate keys on the
    // disk fact, so the credentials never get orphaned silently.
    let unbound = AgentProfile(name: "Codex · Was Bound", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [unbound] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: unbound)) {
      AgentProfileEditorFeature()
    } withDependencies: {
      $0[AgentProfileHomeClient.self].homeExists = { _ in true }
    }

    await store.send(.removeTapped) {
      $0.alert = AgentProfileEditorFeature.removalAlert(profile: unbound, hasProfileHome: true)
    }
    await store.send(.alert(.presented(.removeKeepingFiles))) {
      $0.alert = nil
    }
    await store.receive(\.delegate.removeProfile)
  }

  @Test(.dependencies) func removingPurePresetRequiresConfirmation() async {
    let preset = AgentProfile(name: "Claude", runtime: .claude)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [preset] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: preset)) {
      AgentProfileEditorFeature()
    }

    await store.send(.removeTapped) {
      $0.alert = AgentProfileEditorFeature.removalAlert(profile: preset, hasProfileHome: false)
    }
    await store.send(.alert(.presented(.removeKeepingFiles))) {
      $0.alert = nil
    }
    await store.receive(\.delegate.removeProfile)
  }

  @Test(.dependencies) func revealRefreshesThePassiveHomeStatus() async {
    var bound = AgentProfile(name: "Codex · Work", runtime: .codex)
    bound.bindsDedicatedHome = true
    let homeOnDisk = LockIsolated(false)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [bound] }
    let store = TestStore(initialState: AgentProfileEditorFeature.State(profile: bound)) {
      AgentProfileEditorFeature()
    } withDependencies: {
      $0[AgentProfileHomeClient.self].homeExists = { _ in homeOnDisk.value }
      $0[AgentProfileHomeClient.self].revealHome = { _ in homeOnDisk.setValue(true) }
    }

    await store.send(.revealProfileFiles)
    await store.receive(\.homeStatusRefreshed) {
      $0.homeInitialized = true
    }
  }
}
