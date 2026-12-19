import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import Sharing
import Testing

@testable import Prowl

@MainActor
struct AgentProfilesFeatureTests {
  @Test(.dependencies) func theListShowsAProfileThatAnotherWriterAdds() {
    let store = TestStore(initialState: AgentProfilesFeature.State()) {
      AgentProfilesFeature()
    }
    #expect(store.state.settings.agentProfiles.isEmpty)

    // Another writer (a CLI command, docs-ai 099) adds a Profile while the pane is open.
    let added = AgentProfile(name: "Codex · Phone", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.addAgentProfile(added) }

    #expect(store.state.settings.agentProfiles == [added])
    #expect(store.state.path.isEmpty)
  }

  @Test(.dependencies) func aWriteFromTheListKeepsWhatOtherWritersChanged() async {
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfilesFeature.State()) {
      AgentProfilesFeature()
    }
    store.exhaustivity = .off

    // While the pane is open, other writers add a Profile, change a field of the listed
    // Profile, and change another setting.
    let added = AgentProfile(name: "Claude · Phone", runtime: .claude)
    $settings.withLock {
      $0.addAgentProfile(added)
      $0.updateAgentProfile(profile.id) { $0.model = "gpt-5.6-sol" }
      $0.disabledWorkflowIDs = ["user/review"]
    }

    await store.send(.setProfileEnabled(profile.id, false))

    var expected = profile
    expected.model = "gpt-5.6-sol"
    expected.isEnabled = false
    #expect(settings.agentProfiles == [expected, added])
    #expect(settings.disabledWorkflowIDs == ["user/review"])
  }

  @Test(.dependencies) func addProfileAppendsOpensEditorAndPersists() async {
    let store = TestStore(initialState: AgentProfilesFeature.State()) {
      AgentProfilesFeature()
    } withDependencies: {
      $0.uuid = .incrementing
    }

    let expected = AgentProfile(
      id: UUID(0),
      name: "Claude Code",
      runtime: .claude
    )
    await store.send(.addProfile(.claude)) {
      $0.$settings.withLock { $0.agentProfiles = [expected] }
      $0.path.append(AgentProfileEditorFeature.State(profile: expected))
    }
  }

  @Test(.dependencies) func systemBackPopsTheEditorPath() async {
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfilesFeature.State()) {
      AgentProfilesFeature()
    }

    await store.send(
      .path(.push(id: 0, state: AgentProfileEditorFeature.State(profile: profile)))
    ) {
      $0.path.append(AgentProfileEditorFeature.State(profile: profile))
    }
    await store.send(.path(.popFrom(id: 0))) {
      $0.path.removeAll()
    }
  }

  @Test(.dependencies) func anEditInTheEditorChangesTheStoredProfile() async {
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    var initial = AgentProfilesFeature.State()
    initial.path.append(AgentProfileEditorFeature.State(profile: profile))
    let store = TestStore(initialState: initial) {
      AgentProfilesFeature()
    }

    await store.send(.path(.element(id: 0, action: .binding(.set(\.profile.model, "gpt-5.6-sol"))))) {
      $0.path[id: 0]?.profile.model = "gpt-5.6-sol"
    }
    #expect(settings.agentProfiles.first?.model == "gpt-5.6-sol")
    #expect(store.state.settings.agentProfiles.first?.model == "gpt-5.6-sol")
  }

  @Test(.dependencies) func editorRemovalDelegatePopsAndTrashesTheHome() async {
    var bound = AgentProfile(name: "Codex · Work", runtime: .codex)
    bound.bindsDedicatedHome = true
    let trashed = LockIsolated<[AgentProfile.ID]>([])
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [bound] }
    var initial = AgentProfilesFeature.State()
    initial.path.append(AgentProfileEditorFeature.State(profile: bound))
    let store = TestStore(initialState: initial) {
      AgentProfilesFeature()
    } withDependencies: {
      $0[AgentProfileHomeClient.self].trashHome = { id in
        trashed.withValue { $0.append(id) }
      }
    }

    // Removal pops the editor path back to the list and trashes in the parent, so
    // the dismissal cannot cancel the file operation.
    await store.send(
      .path(.element(id: 0, action: .delegate(.removeProfile(bound.id, trashFiles: true))))
    ) {
      $0.$settings.withLock { $0.agentProfiles = [] }
      $0.path.removeAll()
    }
    await store.finish()
    #expect(trashed.value == [bound.id])
  }

  @Test(.dependencies) func removalThatIsNotSavedDoesNotTrashTheHome() async {
    var bound = AgentProfile(name: "Codex · Work", runtime: .codex)
    bound.bindsDedicatedHome = true
    let trashed = LockIsolated<[AgentProfile.ID]>([])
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
    await withDependencies {
      $0.settingsFileStorage = storage
    } operation: {
      @Shared(.userGlobalSettings) var settings
      $settings.withLock { $0.agentProfiles = [bound] }
      var initial = AgentProfilesFeature.State()
      initial.path.append(AgentProfileEditorFeature.State(profile: bound))
      let store = TestStore(initialState: initial) {
        AgentProfilesFeature()
      } withDependencies: {
        $0[AgentProfileHomeClient.self].trashHome = { id in
          trashed.withValue { $0.append(id) }
        }
        $0[AgentProfileIconStore.self].removeImages = { _, _ in Issue.record("The icon is still in use") }
      }

      diskFails.setValue(true)
      await store.send(
        .path(.element(id: 0, action: .delegate(.removeProfile(bound.id, trashFiles: true))))
      ) {
        $0.$settings.withLock { $0.agentProfiles = [] }
        $0.path.removeAll()
      }
      await store.finish()
      // The profile is still stored, so its home must stay.
      #expect(trashed.value.isEmpty)
    }
  }

  @Test(.dependencies) func editorRemovalDelegateCanKeepFilesOnDisk() async {
    let preset = AgentProfile(name: "Claude", runtime: .claude)
    let trashed = LockIsolated<[AgentProfile.ID]>([])
    let iconsRemoved = LockIsolated<[AgentProfile.ID]>([])
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [preset] }
    var initial = AgentProfilesFeature.State()
    initial.path.append(AgentProfileEditorFeature.State(profile: preset))
    let store = TestStore(initialState: initial) {
      AgentProfilesFeature()
    } withDependencies: {
      $0[AgentProfileHomeClient.self].trashHome = { id in
        trashed.withValue { $0.append(id) }
      }
      $0[AgentProfileIconStore.self].removeImages = { id, keeping in
        #expect(keeping == nil)
        iconsRemoved.withValue { $0.append(id) }
      }
    }

    await store.send(
      .path(.element(id: 0, action: .delegate(.removeProfile(preset.id, trashFiles: false))))
    ) {
      $0.$settings.withLock { $0.agentProfiles = [] }
      $0.path.removeAll()
    }
    await store.finish()
    #expect(trashed.value.isEmpty)
    // The icon is a part of the profile, not of the files that stay.
    #expect(iconsRemoved.value == [preset.id])
  }

  @Test(.dependencies) func togglingEnabledPersistsFromTheList() async {
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [profile] }
    let store = TestStore(initialState: AgentProfilesFeature.State()) {
      AgentProfilesFeature()
    }

    await store.send(.setProfileEnabled(profile.id, false)) {
      $0.$settings.withLock { $0.agentProfiles[0].isEnabled = false }
    }
    #expect(settings.agentProfiles.first?.isEnabled == false)
  }

  @Test func launchConfigRootOnlyAppliesToTheLaunchedRuntime() {
    let home = URL(fileURLWithPath: "/base/agent-profiles/ABC", isDirectory: true)
    let identity = WorktreeTerminalState.SurfaceLaunchProfile(
      profileID: UUID(),
      name: "Codex · Work",
      runtime: .codex,
      dedicatedHome: home
    )
    #expect(identity.configRoot(forDetected: .codex) == home)
    // A different agent started manually in the same pane uses its default
    // home; handing it the profile home would break session attribution.
    #expect(identity.configRoot(forDetected: .claude) == nil)

    let geminiRoot = home.appending(path: ".gemini", directoryHint: .isDirectory)
    let nestedIdentity = WorktreeTerminalState.SurfaceLaunchProfile(
      profileID: UUID(),
      name: "Gemini · Work",
      runtime: .gemini,
      dedicatedHome: home,
      sessionConfigRoot: geminiRoot
    )
    #expect(nestedIdentity.configRoot(forDetected: .gemini) == geminiRoot)
  }

  @Test(.dependencies) func moveReordersFallbackPriority() async {
    let first = AgentProfile(name: "First", runtime: .codex)
    let second = AgentProfile(name: "Second", runtime: .claude)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [first, second] }
    let store = TestStore(initialState: AgentProfilesFeature.State()) {
      AgentProfilesFeature()
    }

    await store.send(.moveProfiles(IndexSet(integer: 1), 0)) {
      $0.$settings.withLock { $0.agentProfiles = [second, first] }
    }
  }

  @Test(.dependencies) func repositoryDefaultAgentProfilePersistsThroughDedicatedAction() async throws {
    let rootURL = URL(fileURLWithPath: "/tmp/repo-\(UUID().uuidString)")
    let localStorage = RepositoryLocalSettingsTestStorage()
    let profileID = UUID()
    let store = TestStore(
      initialState: RepositorySettingsFeature.State(
        location: .local(rootURL),
        repositoryKind: .plain,
        settings: .default,
        userSettings: .default
      )
    ) {
      RepositorySettingsFeature()
    } withDependencies: {
      $0.repositoryLocalSettingsStorage = localStorage.storage
    }

    await store.send(.setDefaultAgentProfileID(profileID)) {
      $0.userSettings.defaultAgentProfileID = profileID
    }
    await store.receive(\.delegate.settingsChanged)

    let persisted = try JSONDecoder().decode(
      UserRepositorySettings.self,
      from: #require(localStorage.data(at: ProwlPaths.userRepositorySettingsURL(for: rootURL)))
    )
    #expect(persisted.defaultAgentProfileID == profileID)

    await store.send(.setDefaultAgentProfileID(nil)) {
      $0.userSettings.defaultAgentProfileID = nil
    }
    await store.receive(\.delegate.settingsChanged)
  }

  @Test(.dependencies) func repositorySettingsWritebacksPreserveExternalLaunchMemory() async {
    let rootURL = URL(fileURLWithPath: "/tmp/repo-\(UUID().uuidString)")
    let localStorage = RepositoryLocalSettingsTestStorage()
    let launched = UUID()
    let designated = UUID()
    let (store, shared) = withDependencies {
      $0.repositoryLocalSettingsStorage = localStorage.storage
    } operation: {
      let store = TestStore(
        initialState: RepositorySettingsFeature.State(
          location: .local(rootURL),
          repositoryKind: .plain,
          settings: .default,
          userSettings: .default
        )
      ) {
        RepositorySettingsFeature()
      }
      @Shared(.userRepositorySettings(rootURL)) var userRepositorySettings
      // A profile launch writes the memory while Settings stays open with a
      // stale snapshot.
      $userRepositorySettings.withLock { $0.lastLaunchedAgentProfileID = launched }
      return (store, $userRepositorySettings)
    }

    await store.send(.setDefaultAgentProfileID(designated)) {
      $0.userSettings.defaultAgentProfileID = designated
    }
    await store.receive(\.delegate.settingsChanged)
    #expect(shared.wrappedValue.lastLaunchedAgentProfileID == launched)
    #expect(shared.wrappedValue.defaultAgentProfileID == designated)

    // The whole-struct binding writeback must also preserve (and refresh) it.
    var user = store.state.userSettings
    user.disabledGlobalCommandIDs = ["global-build"]
    await store.send(.binding(.set(\.userSettings, user))) {
      $0.userSettings.disabledGlobalCommandIDs = ["global-build"]
      $0.userSettings.lastLaunchedAgentProfileID = launched
    }
    await store.receive(\.delegate.settingsChanged)
    #expect(shared.wrappedValue.lastLaunchedAgentProfileID == launched)
  }
}
