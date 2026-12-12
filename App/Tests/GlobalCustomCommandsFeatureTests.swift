import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import Testing

@testable import Prowl

@MainActor
struct GlobalCustomCommandsFeatureTests {
  @Test(.dependencies) func taskLoadsPersistedGlobalSettings() async throws {
    let storage = UserGlobalSettingsTestStorage()
    let url = URL(fileURLWithPath: "/tmp/prowl-global-settings-\(UUID().uuidString).json")
    let persisted = UserGlobalSettings(customCommands: [makeCommand()])
    let encoder = JSONEncoder()
    try storage.storage.save(try encoder.encode(persisted), url)

    let store = TestStore(initialState: GlobalCustomCommandsFeature.State()) {
      GlobalCustomCommandsFeature()
    } withDependencies: {
      $0.settingsFileStorage = storage.storage
      $0.userGlobalSettingsURL = url
    }

    await store.send(.task)
    await store.receive(\.settingsLoaded) {
      $0.settings = persisted
      $0.syncedCommands = persisted.customCommands
    }
  }

  @Test(.dependencies) func bindingNormalizesPersistsAndNotifiesDelegate() async throws {
    let storage = UserGlobalSettingsTestStorage()
    let url = URL(fileURLWithPath: "/tmp/prowl-global-settings-\(UUID().uuidString).json")
    let command = makeCommand(
      shortcut: UserCustomShortcut(key: " B ", modifiers: .init(command: true, shift: true))
    )
    let expected = UserGlobalSettings(customCommands: [command])

    let store = TestStore(initialState: GlobalCustomCommandsFeature.State()) {
      GlobalCustomCommandsFeature()
    } withDependencies: {
      $0.settingsFileStorage = storage.storage
      $0.userGlobalSettingsURL = url
    }

    await store.send(.binding(.set(\.settings, UserGlobalSettings(customCommands: [command])))) {
      $0.settings = expected
      $0.syncedCommands = expected.customCommands
    }
    await store.receive(\.delegate.settingsChanged)

    let saved = try storedUserGlobalSettings(anchoredAt: url, in: storage.storage)
    #expect(saved == expected)
    #expect(saved.customCommands.first?.shortcut?.key == "b")
  }

  @Test(.dependencies) func bindingPersistsInsideTheReducer() throws {
    // Reduce without running the returned effect: the shared write must
    // already be visible, so a Settings sidebar switch that tears this pane
    // down can never drop the edit.
    let storage = UserGlobalSettingsTestStorage()
    let url = URL(fileURLWithPath: "/tmp/prowl-global-settings-\(UUID().uuidString).json")
    let edited = UserGlobalSettings(customCommands: [makeCommand()])
    withDependencies {
      $0.settingsFileStorage = storage.storage
      $0.userGlobalSettingsURL = url
    } operation: {
      var state = GlobalCustomCommandsFeature.State()
      _ = GlobalCustomCommandsFeature()._reduce(into: &state, action: .binding(.set(\.settings, edited)))
      @Shared(.userGlobalSettings) var stored
      #expect(stored == edited)
    }
  }

  @Test(.dependencies) func editOnAnOldCopyDoesNotRemoveCommandsThatCameInTheMeantime() throws {
    // A pull of the config folder adds a command while the page is open.
    let storage = UserGlobalSettingsTestStorage()
    let url = URL(fileURLWithPath: "/tmp/prowl-global-settings-\(UUID().uuidString).json")
    var first = makeCommand()
    first.id = "first"
    var pulled = makeCommand()
    pulled.id = "pulled"
    withDependencies {
      $0.settingsFileStorage = storage.storage
      $0.userGlobalSettingsURL = url
    } operation: {
      @Shared(.userGlobalSettings) var stored
      $stored.withLock { $0.customCommands = [first] }
      var state = GlobalCustomCommandsFeature.State()
      _ = GlobalCustomCommandsFeature()._reduce(into: &state, action: .settingsLoaded(stored, .empty))
      $stored.withLock { $0.customCommands = [first, pulled] }

      var edited = state.settings
      edited.customCommands[0].title = "Edited"
      _ = GlobalCustomCommandsFeature()._reduce(into: &state, action: .binding(.set(\.settings, edited)))

      // The page takes the stored list and drops the one edit; the next edit is stored.
      #expect(stored.customCommands.map(\.id) == ["first", "pulled"])
      #expect(state.settings.customCommands.map(\.id) == ["first", "pulled"])
      edited = state.settings
      edited.customCommands[0].title = "Edited"
      _ = GlobalCustomCommandsFeature()._reduce(into: &state, action: .binding(.set(\.settings, edited)))
      #expect(stored.customCommands.map(\.title).first == "Edited")
      #expect(stored.customCommands.count == 2)
    }
  }

  @Test(.dependencies) func bindingKeepsFieldsWrittenElsewhereWhileOpen() throws {
    // The pane's settings are a load-time snapshot; agent profiles saved
    // by another pane in the meantime must survive a custom-command edit.
    let storage = UserGlobalSettingsTestStorage()
    let url = URL(fileURLWithPath: "/tmp/prowl-global-settings-\(UUID().uuidString).json")
    let profile = AgentProfile(name: "Codex", runtime: .codex)
    withDependencies {
      $0.settingsFileStorage = storage.storage
      $0.userGlobalSettingsURL = url
    } operation: {
      var state = GlobalCustomCommandsFeature.State()
      @Shared(.userGlobalSettings) var stored
      $stored.withLock { $0.agentProfiles = [profile] }
      _ = GlobalCustomCommandsFeature()._reduce(
        into: &state,
        action: .binding(.set(\.settings, UserGlobalSettings(customCommands: [makeCommand()])))
      )
      #expect(stored.customCommands == [makeCommand()])
      #expect(stored.agentProfiles == [profile])
    }
  }

  private func makeCommand(shortcut: UserCustomShortcut? = nil) -> UserCustomCommand {
    UserCustomCommand(
      id: "global-build",
      title: "Build Everywhere",
      systemImage: "globe",
      command: "make build",
      execution: .shellScript,
      shortcut: shortcut
    )
  }
}
