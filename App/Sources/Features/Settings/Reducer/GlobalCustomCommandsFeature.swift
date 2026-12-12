import ComposableArchitecture
import Foundation
import Sharing

@Reducer
struct GlobalCustomCommandsFeature {
  @ObservableState
  struct State: Equatable {
    var settings: UserGlobalSettings = .default
    /// The stored commands that `settings` agrees with. When the stored commands differ, a
    /// different writer changed them (a pull of the config folder, the CLI) after this page
    /// took its copy.
    var syncedCommands: [UserCustomCommand] = []
    var keybindingUserOverrides: KeybindingUserOverrideStore = .empty
  }

  enum Action: BindableAction {
    case task
    case settingsLoaded(UserGlobalSettings, KeybindingUserOverrideStore)
    case binding(BindingAction<State>)
    case delegate(Delegate)
  }

  @CasePathable
  enum Delegate: Equatable {
    case settingsChanged(UserGlobalSettings)
  }

  var body: some Reducer<State, Action> {
    BindingReducer()
    Reduce { state, action in
      switch action {
      case .task:
        return .run { send in
          @Shared(.userGlobalSettings) var settings
          @Shared(.settingsFile) var settingsFile
          await send(.settingsLoaded(settings, settingsFile.global.keybindingUserOverrides))
        }

      case .settingsLoaded(let settings, let overrides):
        state.settings = settings.normalized()
        state.syncedCommands = state.settings.customCommands
        state.keybindingUserOverrides = overrides
        return .none

      case .binding:
        @Shared(.userGlobalSettings) var storedSettings
        guard storedSettings.customCommands == state.syncedCommands else {
          // This page has an old copy of the list. To write it would remove the commands
          // that came in the meantime: take the stored list, and drop this one edit.
          state.settings = storedSettings.normalized()
          state.syncedCommands = state.settings.customCommands
          return .none
        }
        state.settings = state.settings.normalized()
        state.syncedCommands = state.settings.customCommands
        return persist(state.settings)

      case .delegate:
        return .none
      }
    }
  }

  private func persist(_ settings: UserGlobalSettings) -> Effect<Action> {
    // The write happens synchronously in the reducer: this pane's state is
    // removed on every Settings sidebar switch, and a persist living inside
    // `.run` would outlive the pane (or be cancelled with it). Only the
    // field this pane edits is written, so other writers of the same file
    // (agent profiles, workflows) keep their changes.
    @Shared(.userGlobalSettings) var storedSettings
    $storedSettings.withLock { $0.customCommands = settings.customCommands }
    return .send(.delegate(.settingsChanged(storedSettings)))
  }
}
