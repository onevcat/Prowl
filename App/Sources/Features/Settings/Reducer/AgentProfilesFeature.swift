import ComposableArchitecture
import Foundation
import Sharing
import SwiftUI

/// Settings → Agents → Profiles: the global agent profile list (docs-ai 053). List order
/// is the recommendation fallback order. Editing one profile is a native drill-in
/// `AgentProfileEditorFeature` represented by a stack path.
@Reducer
struct AgentProfilesFeature {
  @ObservableState
  struct State: Equatable {
    /// The stored settings, not a copy (docs-ai 099 A1): the list shows a Profile that
    /// another writer adds while the pane is open, and no write here replaces a change made
    /// elsewhere.
    @Shared(.userGlobalSettings) var settings
    var path = StackState<AgentProfileEditorFeature.State>()
  }

  enum Action {
    case addProfile(AgentProfileRuntime)
    case setProfileEnabled(AgentProfile.ID, Bool)
    case moveProfiles(IndexSet, Int)
    case path(StackActionOf<AgentProfileEditorFeature>)
  }

  @Dependency(AgentProfileHomeClient.self) var homeClient
  @Dependency(AgentProfileIconStore.self) var iconStore
  @Dependency(\.uuid) var uuid

  // Every write happens synchronously in the reducer: this pane's state is removed on every
  // Settings sidebar switch, and `forEach` cancels in-flight child effects. A write inside
  // `.run` could be cancelled and silently drop the edit (or resurrect a removed profile).
  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .addProfile(let runtime):
        let profile = AgentProfile(
          id: uuid(),
          name: AgentRuntimeAdapterRegistry.displayName(for: runtime),
          runtime: runtime
        )
        state.$settings.withLock { $0.addAgentProfile(profile) }
        state.path.append(AgentProfileEditorFeature.State(profile: profile))
        return .none

      case .setProfileEnabled(let profileID, let isEnabled):
        state.$settings.withLock { settings in
          _ = settings.updateAgentProfile(profileID) { $0.isEnabled = isEnabled }
        }
        return .none

      case .moveProfiles(let source, let destination):
        state.$settings.withLock { $0.agentProfiles.move(fromOffsets: source, toOffset: destination) }
        return .none

      case .path(.element(id: _, action: .delegate(.removeProfile(let profileID, let trashFiles)))):
        state.$settings.withLock { $0.removeAgentProfile(profileID) }
        // Dismissing returns the split view to the Agents root before the
        // trash effect runs, so it cannot be cancelled with the destination.
        state.path.removeAll()
        // Do not trash the files of a profile that is still stored: a removal that was not
        // saved comes back at the next launch, and would then have no home.
        guard state.$settings.saveError == nil else { return .none }
        iconStore.removeImages(profileID, nil)
        guard trashFiles else { return .none }
        let client = homeClient
        return .run { _ in
          do {
            try await client.trashHome(profileID)
          } catch {
            ProwlLogger("Settings").warning("Unable to trash profile home", error: error)
          }
        }

      case .path:
        return .none
      }
    }
    .forEach(\.path, action: \.path) {
      AgentProfileEditorFeature()
    }
  }
}
