import ComposableArchitecture
import Foundation
import Sharing
import SwiftUI

/// Settings → Agents → Profiles → drill-in editor for one profile (docs-ai 053). Owns
/// every profile-scoped mutation gate (unrestricted confirmation, removal
/// confirmation) and its own alert: the presentation state lives inside the
/// pushed page's state, so an alert can only ever fire while the page that
/// hosts its modifier is mounted.
///
/// The page keeps no copy of the Profile (docs-ai 099 A1). `State.profile` reads the stored
/// Profile and writes to it, so each edit changes one field of the value that is stored at
/// that moment, and a change from another writer shows on the open page.
@Reducer
struct AgentProfileEditorFeature {
  @ObservableState
  struct State: Equatable {
    @Shared(.userGlobalSettings) var settings
    let profileID: AgentProfile.ID
    /// The Profile as it was when the page opened. `profile` falls back to it when the
    /// stored Profile is gone, which happens only while a removal dismisses the page.
    private let opened: AgentProfile
    /// The text of the name field after the last edit on this page, with the name that was
    /// stored for it. The stored name is trimmed and never blank, so the field shows this
    /// text while that name is still the stored one: the person can clear the field or type
    /// a space without the text changing under the cursor. A name from another writer
    /// replaces it.
    private var nameDraft: AgentProfileNameDraft?
    /// Passive filesystem check for the bound profile's home; never invokes a
    /// CLI (docs-ai 053: no login-status probing).
    var homeInitialized = false
    @Presents var alert: AlertState<Alert>?

    init(profile: AgentProfile) {
      profileID = profile.id
      opened = profile
    }

    /// The stored Profile. A write goes through the write layer in the same synchronous
    /// step as the read, so it replaces only what the caller changed. The setter never
    /// stores a new unrestricted mode: `executionModeChanged` asks first, and
    /// `confirmUnrestricted()` stores it.
    var profile: AgentProfile {
      get {
        var profile = storedProfile ?? opened
        if let nameDraft, nameDraft.storedName == profile.name {
          profile.name = nameDraft.text
        }
        return profile
      }
      set {
        let stored = $settings.withLock { settings in
          settings.updateAgentProfile(profileID) { profile in
            let storedMode = profile.executionMode
            profile = newValue
            if newValue.executionMode == .unrestricted, storedMode != .unrestricted {
              profile.executionMode = storedMode
            }
          }
        }
        nameDraft = stored.map { AgentProfileNameDraft(text: newValue.name, storedName: $0.name) }
      }
    }

    mutating func confirmUnrestricted() {
      $settings.withLock { settings in
        _ = settings.updateAgentProfile(profileID) { $0.executionMode = .unrestricted }
      }
    }

    private var storedProfile: AgentProfile? {
      settings.agentProfiles.first { $0.id == profileID }
    }
  }

  enum Action: BindableAction {
    case task
    case runtimeChanged(AgentProfileRuntime)
    case executionModeChanged(AgentExecutionMode)
    case setIcon(RepositoryIconSource?)
    case setColor(RepositoryColorChoice?)
    case importIconImage(URL)
    case iconImageImportFailed(String)
    case addEnvironmentOverride
    case removeEnvironmentOverride(AgentProfileEnvironmentOverride.ID)
    case binding(BindingAction<State>)
    case removeTapped
    case revealProfileFiles
    case homeStatusRefreshed(Bool)
    case alert(PresentationAction<Alert>)
    case delegate(Delegate)
  }

  enum Alert: Equatable {
    case confirmUnrestricted
    case removeKeepingFiles
    case removeTrashingFiles
  }

  @CasePathable
  enum Delegate: Equatable {
    /// Removal is delegated to the parent: it survives this page's dismissal,
    /// so the trash effect cannot be cancelled mid-flight.
    case removeProfile(AgentProfile.ID, trashFiles: Bool)
  }

  private nonisolated enum CancelID { case iconImageImport }

  @Dependency(AgentProfileHomeClient.self) var homeClient
  @Dependency(AgentProfileIconStore.self) var iconStore
  @Dependency(\.uuid) var uuid

  var body: some Reducer<State, Action> {
    BindingReducer()
    Reduce { state, action in
      switch action {
      case .task:
        refreshHomeStatus(&state)
        return .none

      case .runtimeChanged(let runtime):
        state.profile.changeRuntime(to: runtime)
        refreshHomeStatus(&state)
        return .none

      case .executionModeChanged(let mode):
        // `.unrestricted` is never applied silently: nothing is stored until
        // the user explicitly confirms it (docs-ai 053).
        if mode == .unrestricted, state.profile.executionMode != .unrestricted {
          state.alert = Self.unrestrictedAlert()
          return .none
        }
        state.profile.executionMode = mode
        return .none

      case .setIcon(let icon):
        if state.profile.icon != icon {
          state.profile.icon = icon
          Self.removeReplacedImages(of: state.profileID, in: state.$settings, store: iconStore)
        }
        // The later choice wins over an import that did not finish.
        return .cancel(id: CancelID.iconImageImport)

      case .setColor(let color):
        guard state.profile.color != color else { return .none }
        state.profile.color = color
        return .none

      case .importIconImage(let sourceURL):
        return importIconImage(from: sourceURL, state: state)

      case .iconImageImportFailed(let message):
        state.alert = Self.iconImageImportAlert(message: message)
        return .none

      case .addEnvironmentOverride:
        state.profile.environmentOverrides.append(AgentProfileEnvironmentOverride(id: uuid()))
        return .none

      case .removeEnvironmentOverride(let id):
        state.profile.environmentOverrides.removeAll { $0.id == id }
        return .none

      case .binding:
        refreshHomeStatus(&state)
        return .none

      case .removeTapped:
        // A previously bound profile can still own credentials on disk after
        // being unbound, so its removal must preserve the trash choice.
        let hasProfileHome = state.profile.bindsDedicatedHome || homeClient.homeExists(state.profile.id)
        state.alert = Self.removalAlert(profile: state.profile, hasProfileHome: hasProfileHome)
        return .none

      case .revealProfileFiles:
        guard state.profile.bindsDedicatedHome else { return .none }
        let id = state.profile.id
        let client = homeClient
        return .run { send in
          // Reveal provisions the home when missing; report the fresh status
          // so the passive indicator doesn't keep saying "Not initialized".
          client.revealHome(id)
          await send(.homeStatusRefreshed(client.homeExists(id)))
        }

      case .homeStatusRefreshed(let initialized):
        state.homeInitialized = initialized
        return .none

      case .alert(.presented(.confirmUnrestricted)):
        state.confirmUnrestricted()
        return .none

      case .alert(.presented(.removeKeepingFiles)):
        return .send(.delegate(.removeProfile(state.profile.id, trashFiles: false)))

      case .alert(.presented(.removeTrashingFiles)):
        return .send(.delegate(.removeProfile(state.profile.id, trashFiles: true)))

      case .alert:
        return .none

      case .delegate:
        return .none
      }
    }
    .ifLet(\.$alert, action: \.alert)
  }

  /// Copies the image off the main actor, then stores it in the same main-actor step as the test
  /// for cancellation. A cancelled import (a later choice, or a closed page) stores nothing.
  private func importIconImage(from sourceURL: URL, state: State) -> Effect<Action> {
    let profileID = state.profileID
    let settings = state.$settings
    let store = iconStore
    return .run { send in
      let filename: String
      do {
        filename = try store.importImage(sourceURL, profileID)
      } catch {
        await send(.iconImageImportFailed(error.localizedDescription))
        return
      }
      await MainActor.run {
        // Only its own file: a later import can have a file that is not stored in the profile yet.
        guard !Task.isCancelled, settings.wrappedValue.agentProfiles.contains(where: { $0.id == profileID }) else {
          store.removeImage(filename, profileID)
          return
        }
        settings.withLock { settings in
          _ = settings.updateAgentProfile(profileID) { $0.icon = .userImage(filename: filename) }
        }
        Self.removeReplacedImages(of: profileID, in: settings, store: store)
      }
    }
    .cancellable(id: CancelID.iconImageImport, cancelInFlight: true)
  }

  /// A change that was not saved leaves the old image in use on disk, so the files stay.
  private static func removeReplacedImages(
    of profileID: AgentProfile.ID,
    in settings: Shared<UserGlobalSettings>,
    store: AgentProfileIconStore
  ) {
    guard settings.saveError == nil,
      let profile = settings.wrappedValue.agentProfiles.first(where: { $0.id == profileID })
    else { return }
    store.removeImages(profileID, profile.icon?.storedImageFilename)
  }

  private func refreshHomeStatus(_ state: inout State) {
    guard state.profile.bindsDedicatedHome else {
      state.homeInitialized = false
      return
    }
    state.homeInitialized = homeClient.homeExists(state.profile.id)
  }

  static func iconImageImportAlert(message: String) -> AlertState<Alert> {
    AlertState {
      TextState(String(localized: "Unable to Use This Image"))
    } actions: {
      ButtonState(role: .cancel) {
        TextState(String(localized: "OK"))
      }
    } message: {
      TextState(message)
    }
  }

  static func unrestrictedAlert() -> AlertState<Alert> {
    AlertState {
      TextState(String(localized: "Allow Unrestricted Execution?"))
    } actions: {
      ButtonState(role: .destructive, action: .confirmUnrestricted) {
        TextState(String(localized: "Allow Unrestricted"))
      }
      ButtonState(role: .cancel) {
        TextState(String(localized: "Cancel"))
      }
    } message: {
      TextState(
        String(
          localized: """
            The agent will use the runtime's least-restricted mode. It may execute commands and modify files \
            without prompting; managed or user-defined runtime policies can still apply.
            """
        )
      )
    }
  }

  static func removalAlert(profile: AgentProfile, hasProfileHome: Bool) -> AlertState<Alert> {
    AlertState {
      TextState(String(localized: "Remove “\(profile.name)”?"))
    } actions: {
      ButtonState(role: .destructive, action: .removeKeepingFiles) {
        TextState(String(localized: "Remove Profile"))
      }
      if hasProfileHome {
        ButtonState(role: .destructive, action: .removeTrashingFiles) {
          TextState(String(localized: "Remove and Trash Files"))
        }
      }
      ButtonState(role: .cancel) {
        TextState(String(localized: "Cancel"))
      }
    } message: {
      TextState(
        hasProfileHome
          ? String(
            localized:
              "“Remove Profile” keeps the profile folder on disk; “Remove and Trash Files” moves it to the Trash.")
          : String(localized: "This removes the profile from Prowl. No files will be deleted.")
      )
    }
  }
}

private struct AgentProfileNameDraft: Equatable {
  var text: String
  var storedName: String
}
