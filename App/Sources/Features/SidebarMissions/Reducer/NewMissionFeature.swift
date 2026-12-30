import ComposableArchitecture
import Foundation

/// A place for the work of a coordinator.
nonisolated struct NewMissionRepository: Equatable, Identifiable, Sendable {
  /// Its root.
  let id: String
  let name: String
}

/// The form of New Mission: one text of the person starts a coordinator (docs-ai 103.045).
@Reducer
struct NewMissionFeature {
  @ObservableState
  struct State: Equatable {
    var text = ""
    /// The Profile that the person chose here. It can go away while the form is open.
    var chosenProfileID: UUID?
    let repositories: [NewMissionRepository]
    var excluded: Set<String> = []
    /// The row whose start failed. Its new agent replaces the failed one.
    let retryID: String?
    /// The failed start had a limit, so a repository that is gone since then must not open each other one.
    private let hadLimit: Bool
    var showsOptions = false
    var asksTrust = false
    var lacksNetwork = false
    /// Not nil while all Missions are paused.
    var endOfPause: MissionPauseCommand?
    var failure: String?
    /// From Start until the row is saved or the start is refused.
    var isStarting = false

    @SharedReader(.userGlobalSettings) var settings
    @Shared(.appStorage("newMissionProfileID")) var lastProfileID: String?

    init(repositories: [NewMissionRepository], text: String = "") {
      (self.repositories, self.text, retryID, hadLimit) = (repositories, text, nil, false)
    }

    /// The form of a failed start.
    init(repositories: [NewMissionRepository], retrying id: String, _ request: NewMissionRequest) {
      (self.repositories, text, retryID) = (repositories, request.text, id)
      chosenProfileID = UUID(uuidString: request.profileID)
      hadLimit = request.repositories != nil
      if let limit = request.repositories {
        excluded = Set(repositories.map(\.id)).subtracting(limit.map(PathPolicy.trimmingTrailingSlashes))
      }
      showsOptions = hasNoRepository
    }

    /// Prowl must be able to continue the session of a coordinator, because it is the parent of its Missions.
    var profiles: [AgentProfile] {
      settings.agentProfiles.filter { $0.isEnabled && AgentRuntimeAdapterRegistry.canResume($0.runtime) }
    }

    var profile: AgentProfile? {
      let profiles = profiles
      return profiles.first { $0.id == chosenProfileID } ?? profiles.first { $0.id.uuidString == lastProfileID }
        ?? profiles.first
    }

    /// With a limit and no repository, the coordinator could work nowhere.
    var hasNoRepository: Bool { excluded.count == repositories.count && (hadLimit || !repositories.isEmpty) }

    /// A Mission can use each of them, not only the chosen Profile.
    var codexProfiles: [AgentProfile] { settings.agentProfiles.filter { $0.isEnabled && $0.runtime == .codex } }

    var request: NewMissionRequest? {
      guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !hasNoRepository, let profile
      else { return nil }
      let selected = repositories.map(\.id).filter { !excluded.contains($0) }
      return .init(
        text: text, profileID: profile.id.uuidString, repositories: excluded.isEmpty && !hadLimit ? nil : selected)
    }

    var canStart: Bool { request != nil && endOfPause == nil && !isStarting }
  }

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    case profileChosen(UUID?)
    /// The form is open, or it has a different Profile now.
    case profileShown
    /// The form is open, or Settings has different Profiles of Codex now.
    case codexProfilesShown
    case networkChecked(isMissing: Bool)
    case checked(asksTrust: Bool, endOfPause: MissionPauseCommand?)
    case repositoryToggled(String)
    case resumeAllTapped
    case resumeAllFailed
    case startTapped
    case refused(String, needsProfile: Bool)
    case settingsTapped
    case cancelTapped
    case delegate(Delegate)
  }

  @CasePathable
  enum Delegate: Equatable {
    case start(NewMissionRequest, retrying: String?)
    case openProfileSettings
  }

  @Dependency(TerminalClient.self) private var terminalClient
  @Dependency(\.dismiss) private var dismiss

  var body: some Reducer<State, Action> {
    BindingReducer()
    Reduce { state, action in
      switch action {
      case .binding, .delegate:
        return .none

      case .profileChosen(let id):
        state.chosenProfileID = id
        return .none

      case .profileShown:
        return check(state)

      case .codexProfilesShown:
        return .run { [profiles = state.codexProfiles] send in
          await send(.networkChecked(isMissing: await terminalClient.lacksNetwork(profiles)))
        }

      case .networkChecked(let isMissing):
        state.lacksNetwork = isMissing
        return .none

      case .checked(let asksTrust, let endOfPause):
        (state.asksTrust, state.endOfPause) = (asksTrust, endOfPause)
        // The line with Resume All says the same.
        if endOfPause != nil { state.failure = nil }
        return .none

      case .repositoryToggled(let id):
        if state.excluded.remove(id) == nil { state.excluded.insert(id) }
        return .none

      case .resumeAllTapped:
        guard let command = state.endOfPause else { return .none }
        return .run { send in
          guard await terminalClient.setMissionPause(command) else {
            return await send(.resumeAllFailed)
          }
          await send(.profileShown)
        }

      case .resumeAllFailed:
        state.failure = String(localized: "Couldn’t end the pause. Try again.")
        return .none

      case .startTapped:
        guard state.canStart, let request = state.request else { return .none }
        (state.failure, state.isStarting) = (nil, true)
        state.$lastProfileID.withLock { $0 = request.profileID }
        return .send(.delegate(.start(request, retrying: state.retryID)))

      case .refused(let message, let needsProfile):
        (state.failure, state.isStarting) = (message, false)
        // The person chooses a different Profile there.
        if needsProfile { state.showsOptions = true }
        // A pause that began while the form was open.
        return check(state)

      case .settingsTapped:
        return .send(.delegate(.openProfileSettings))

      case .cancelTapped:
        guard !state.isStarting else { return .none }
        return .run { _ in await dismiss() }
      }
    }
  }

  private func check(_ state: State) -> Effect<Action> {
    .run { [profile = state.profile] send in
      var asksTrust = false
      if let profile { asksTrust = await terminalClient.asksCoordinatorTrust(profile) }
      await send(.checked(asksTrust: asksTrust, endOfPause: await terminalClient.endOfFullPause()))
    }
  }
}
