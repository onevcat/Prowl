import ComposableArchitecture
import Foundation
import ProwlCLIShared

/// A place for the work of a coordinator.
nonisolated struct NewMissionRepository: Equatable, Identifiable, Sendable {
  /// Its root.
  let id: String
  let name: String
}

/// The worktree that the person looks at.
nonisolated struct NewMissionWorktree: Equatable, Sendable {
  let id: Worktree.ID
  let name: String
  let path: String
  let root: String

  /// For the menu, which does not cut a long branch.
  var shortName: String { name.count > 40 ? "\(name.prefix(24))…\(name.suffix(15))" : name }
}

/// One Mission in the worktree that the person looks at. Its lead gets the text, and no coordinator starts.
nonisolated struct NewMissionLead: Equatable, Sendable {
  let text: String
  let profileID: String
  let worktreeID: Worktree.ID

  /// The first line of the text, as for a coordinator.
  var name: String? {
    let line = text.split(whereSeparator: \.isNewline).lazy
      .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
    return line.map { line in
      String(line.replacing("\t", with: " ").prefix(MissionStartInput.maximumNameLength))
    }
  }
}

/// The form of New Mission: one text of the person starts a coordinator or one lead (docs-ai 103.045).
@Reducer
struct NewMissionFeature {
  @ObservableState
  struct State: Equatable {
    var text = ""
    /// The Profile that the person chose here. It can go away while the form is open.
    var chosenProfileID: UUID?
    let repositories: [NewMissionRepository]
    var excluded: Set<String> = []
    /// The Profiles that the Missions can use. Nil: each enabled one, also one that the person adds later.
    var permittedProfiles: Set<UUID>?
    /// Nil when Prowl shows no worktree in which a Mission can work, and for a retry.
    let currentWorktree: NewMissionWorktree?
    var usesCurrentWorktree = false
    /// The Mission that uses the current worktree now.
    var worktreeUser: String?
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

    init(repositories: [NewMissionRepository], currentWorktree: NewMissionWorktree? = nil, text: String = "") {
      (self.repositories, self.text, retryID, hadLimit) = (repositories, text, nil, false)
      self.currentWorktree = currentWorktree
    }

    /// The form of a failed start.
    init(repositories: [NewMissionRepository], retrying id: String, _ request: NewMissionRequest) {
      (self.repositories, text, retryID, currentWorktree) = (repositories, request.text, id, nil)
      chosenProfileID = UUID(uuidString: request.profileID)
      hadLimit = request.repositories != nil
      if let limit = request.repositories {
        excluded = Set(repositories.map(\.id)).subtracting(limit.map(PathPolicy.trimmingTrailingSlashes))
      }
      permittedProfiles = request.profiles.map { Set($0.compactMap(UUID.init(uuidString:))) }
      showsOptions = hasNoRepository || hasNoProfile
    }

    /// Where the lead works. Nil while a coordinator decides.
    var leadWorktree: NewMissionWorktree? { usesCurrentWorktree ? currentWorktree : nil }

    /// Prowl must be able to continue the session of a coordinator, because it is the parent of its Missions.
    var profiles: [AgentProfile] {
      settings.agentProfiles.filter {
        $0.isEnabled && (leadWorktree != nil || AgentRuntimeAdapterRegistry.canResume($0.runtime))
      }
    }

    var profile: AgentProfile? {
      let profiles = profiles
      return profiles.first { $0.id == chosenProfileID } ?? profiles.first { $0.id.uuidString == lastProfileID }
        ?? profiles.first
    }

    /// With a limit and no repository, the coordinator could work nowhere.
    var hasNoRepository: Bool { excluded.count == repositories.count && (hadLimit || !repositories.isEmpty) }

    /// The Profiles that the person can permit for the Missions of a coordinator.
    var missionProfiles: [AgentProfile] { settings.agentProfiles.filter(\.isEnabled) }

    func isPermitted(_ profile: AgentProfile) -> Bool { permittedProfiles?.contains(profile.id) ?? true }

    /// The Profile of the coordinator when its Missions cannot use it. A person can think that it is not used at all.
    var coordinatorOutsideLimit: AgentProfile? {
      guard leadWorktree == nil, !hasNoProfile, let profile, !isPermitted(profile) else { return nil }
      return profile
    }

    /// Without a Profile, the coordinator could start no Mission.
    var hasNoProfile: Bool { permittedProfiles != nil && !missionProfiles.contains(where: isPermitted) }

    /// Those that this start can use: the chosen one, and for a coordinator also each one that its Missions can use.
    var codexProfiles: [AgentProfile] {
      let chosen = profile?.id
      return missionProfiles.filter {
        $0.runtime == .codex && ($0.id == chosen || leadWorktree == nil && isPermitted($0))
      }
    }

    var request: NewMissionRequest? {
      guard hasText, leadWorktree == nil, !hasNoRepository, !hasNoProfile, let profile else { return nil }
      let selected = repositories.map(\.id).filter { !excluded.contains($0) }
      return .init(
        text: text, profileID: profile.id.uuidString, repositories: excluded.isEmpty && !hadLimit ? nil : selected,
        // Also one that is not enabled now, because the person permitted it.
        profiles: permittedProfiles?.map(\.uuidString).sorted())
    }

    var lead: NewMissionLead? {
      guard hasText, let leadWorktree, worktreeUser == nil, let profile else { return nil }
      return .init(text: text, profileID: profile.id.uuidString, worktreeID: leadWorktree.id)
    }

    var canStart: Bool { (request != nil || lead != nil) && endOfPause == nil && !isStarting }

    private var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  }

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    case profileChosen(UUID?)
    /// The form is open, or it has a different Profile now.
    case profileShown
    /// The form is open, or Settings has different Profiles of Codex now.
    case codexProfilesShown
    case networkChecked(isMissing: Bool)
    case checked(asksTrust: Bool, worktreeUser: String?, endOfPause: MissionPauseCommand?)
    case repositoryToggled(String)
    case missionProfileToggled(UUID)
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
    case startLead(NewMissionLead)
    case openProfileSettings
  }

  private nonisolated enum CancelID { case check, network }

  @Dependency(TerminalClient.self) private var terminalClient
  @Dependency(\.dismiss) private var dismiss

  var body: some Reducer<State, Action> {
    BindingReducer()
    Reduce { state, action in
      switch action {
      case .binding(\.usesCurrentWorktree):
        // The answers for the other place are not true here.
        (state.failure, state.asksTrust, state.worktreeUser, state.lacksNetwork) = (nil, false, nil, false)
        // Without a Profile for a coordinator, the choice was outside of the options.
        state.showsOptions = true
        return .merge(check(state), checkNetwork(state))

      case .binding, .delegate:
        return .none

      case .profileChosen(let id):
        state.chosenProfileID = id
        return .none

      case .profileShown:
        return check(state)

      case .codexProfilesShown:
        return checkNetwork(state)

      case .networkChecked(let isMissing):
        state.lacksNetwork = isMissing
        return .none

      case .checked(let asksTrust, let worktreeUser, let endOfPause):
        (state.asksTrust, state.worktreeUser, state.endOfPause) = (asksTrust, worktreeUser, endOfPause)
        // The line with Resume All and the line of a used worktree say the same, for a person.
        if endOfPause != nil || worktreeUser != nil { state.failure = nil }
        return .none

      case .repositoryToggled(let id):
        if state.excluded.remove(id) == nil { state.excluded.insert(id) }
        return .none

      case .missionProfileToggled(let id):
        let enabled = Set(state.missionProfiles.map(\.id))
        var permitted = state.permittedProfiles ?? enabled
        if permitted.remove(id) == nil { permitted.insert(id) }
        // All of them are the same as no limit.
        state.permittedProfiles = permitted.isSuperset(of: enabled) ? nil : permitted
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
        guard state.canStart, let profile = state.profile else { return .none }
        (state.failure, state.isStarting) = (nil, true)
        state.$lastProfileID.withLock { $0 = profile.id.uuidString }
        if let lead = state.lead { return .send(.delegate(.startLead(lead))) }
        guard let request = state.request else { return .none }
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
    .run { [profile = state.profile, worktree = state.leadWorktree] send in
      var asksTrust = false
      if let profile { asksTrust = await terminalClient.asksNewMissionTrust(profile, worktree) }
      var user: String?
      if let worktree { user = await terminalClient.missionUsing(worktree.id) }
      await send(
        .checked(asksTrust: asksTrust, worktreeUser: user, endOfPause: await terminalClient.endOfFullPause()))
    }
    .cancellable(id: CancelID.check, cancelInFlight: true)
  }

  private func checkNetwork(_ state: State) -> Effect<Action> {
    .run { [profiles = state.codexProfiles, worktree = state.leadWorktree] send in
      await send(.networkChecked(isMissing: await terminalClient.lacksNetwork(profiles, worktree)))
    }
    .cancellable(id: CancelID.network, cancelInFlight: true)
  }
}
