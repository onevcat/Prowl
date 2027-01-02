import ComposableArchitecture
import Foundation

/// New Mission, and what the person can do in the row of a coordinator (docs-ai 103.045).
extension SidebarMissionsFeature {
  @CasePathable
  enum RemovalAlert: Equatable {
    case confirmed(MissionCoordinator.ID)
  }

  /// The form and the start.
  func reduceNewMission(_ state: inout State, _ action: Action) -> Effect<Action> {
    switch action {
    case .newMissionTapped:
      return .send(.delegate(.newMissionRequested(retrying: nil)))

    case .newMissionOffered(let repositories, let worktree, let retryID):
      if let retryID {
        return .run { send in
          guard let request = await terminalClient.newMissionRequest(retryID) else {
            return await send(.coordinatorActFinished(retryID, failure: NeedsYouFailure.other.message))
          }
          await send(.retryOffered(retryID, request, repositories))
        }
      }
      guard state.newMission == nil else { return .none }
      state.newMission = .init(repositories: repositories, currentWorktree: worktree, text: state.newMissionDraft)
      return .none

    case .retryOffered(let id, let request, let repositories):
      guard state.newMission == nil else { return .none }
      state.newMission = .init(repositories: repositories, retrying: id, request)
      let text = state.retryDrafts[id] ?? request.text
      state.newMission?.text = text
      return .none

    case .newMission(.presented(.binding(\.text))):
      state.keepDraft()
      return .none

    case .newMission(.presented(.delegate(.openProfileSettings))):
      return .send(.delegate(.openProfileSettings))

    case .newMission(.presented(.delegate(.start(let request, let retryID)))):
      state.newMissionStart += 1
      return .run { [start = state.newMissionStart, clock] send in
        async let shown: Void? = Self.showForm(clock)
        switch await terminalClient.startCoordinator(request, retryID) {
        case .refused(let message, let needsProfile):
          await send(.newMission(.presented(.refused(message, needsProfile: needsProfile))))
        case .saved(let launch):
          _ = await shown
          await send(.newMissionSaved(request, retrying: retryID, start: start))
          guard let pane = await launch() else { return }
          await send(.delegate(.newMissionOpened(pane, start: start)))
        }
      }

    case .newMissionSaved(let request, let retryID, let start):
      state.newMission = nil
      state.dropDraft(request.text, retrying: retryID)
      state.select(.missions)
      return .send(.delegate(.newMissionSaved(start: start)))

    default:
      return reduceNewLead(&state, action)
    }
  }

  /// From Start. The second Command-Return of a quick double press must reach the form, not the terminal behind it.
  private nonisolated static func showForm(_ clock: any Clock<Duration>) async -> Void? {
    try? await clock.sleep(for: .milliseconds(300))
  }

  /// One Mission in the current worktree, without a coordinator.
  func reduceNewLead(_ state: inout State, _ action: Action) -> Effect<Action> {
    switch action {
    case .newMission(.presented(.delegate(.startLead(let lead)))):
      // The pane of an earlier coordinator does not open over this one.
      state.newMissionStart += 1
      return .run { [clock] send in
        async let shown: Void? = Self.showForm(clock)
        switch await terminalClient.startMission(lead) {
        case .refused(let message, let needsProfile):
          await send(.newMission(.presented(.refused(message, needsProfile: needsProfile))))
        case .started(let pane):
          _ = await shown
          await send(.newMissionStarted(lead, pane))
        }
      }

    case .newMissionStarted(let lead, let pane):
      state.newMission = nil
      state.dropDraft(lead.text, retrying: nil)
      state.select(.missions)
      return pane.map { .send(.delegate(.openPane($0))) } ?? .none

    default:
      return .none
    }
  }

  /// The buttons in the row.
  func reduceCoordinatorActs(_ state: inout State, _ action: Action) -> Effect<Action> {
    switch action {
    case .coordinatorActTapped(let id, let act):
      return start(act, in: id, state: &state)

    case .removal(.presented(.confirmed(let id))):
      return .run { send in
        await send(.coordinatorActFinished(id, failure: await terminalClient.removeCoordinator(id)))
      }

    case .coordinatorActFinished(let id, let failure, let isResume):
      if isResume { state.recovering.remove(id) }
      guard let row = state.coordinators.first(where: { $0.id == id }) else { return .none }
      // An undo of the close can bring the agent back while the resume waits for it to end.
      let message = isResume && !row.isGone ? nil : failure
      state.failures[id] = message
      if isResume, message != nil { state.resumeFailures.insert(id) } else { state.resumeFailures.remove(id) }
      return .none

    default:
      return .none
    }
  }

  private func start(
    _ act: MissionCoordinatorAction, in id: MissionCoordinator.ID, state: inout State
  ) -> Effect<Action> {
    guard let row = state.coordinators.first(where: { $0.id == id }), row.actions.contains(act) else { return .none }
    state.failures[id] = nil
    state.resumeFailures.remove(id)
    switch act {
    case .retry:
      return .send(.delegate(.newMissionRequested(retrying: id)))
    case .resume(let agentID):
      guard state.recovering.insert(id).inserted else { return .none }
      // As a start: the new pane opens when the person stayed in the same place.
      state.newMissionStart += 1
      return .run { [start = state.newMissionStart] send in
        await send(.delegate(.newMissionSaved(start: start)))
        let failure = await terminalClient.resumeAgent(agentID)
        await send(.coordinatorActFinished(id, failure: failure?.coordinatorMessage, isResume: true))
        guard failure == nil, let pane = await terminalClient.agentPane(agentID) else { return }
        await send(.delegate(.newMissionOpened(pane, start: start)))
      }
    case .remove:
      state.removal = .removal(of: row)
      return .none
    }
  }
}

extension SidebarMissionsFeature.State {
  fileprivate mutating func keepDraft() {
    guard let form = newMission else { return }
    if let id = form.retryID { retryDrafts[id] = form.text } else { newMissionDraft = form.text }
  }

  /// The person can type until the form closes. That text stays for the next form.
  fileprivate mutating func dropDraft(_ sent: String, retrying id: MissionCoordinator.ID?) {
    if let id {
      if retryDrafts[id] == sent { retryDrafts[id] = nil }
    } else if newMissionDraft == sent {
      newMissionDraft = ""
    }
  }
}

extension AgentResumeFailure {
  /// A coordinator has no worktree of its own.
  var coordinatorMessage: String {
    switch self {
    case .worktreeMissing, .worktreeChanged:
      String(localized: "Prowl can’t show the folder of the coordinators. Restart Prowl and try again.")
    default: message
    }
  }
}

extension AlertState where Action == SidebarMissionsFeature.RemovalAlert {
  static func removal(of row: MissionCoordinator) -> Self {
    AlertState {
      if let title = row.title.map(NewMissionRequest.shortTitle) {
        TextState("Remove “\(title)”?")
      } else {
        TextState("Remove this coordinator?")
      }
    } actions: {
      ButtonState(role: .destructive, action: .confirmed(row.id)) { TextState("Remove") }
      ButtonState(role: .cancel) { TextState("Cancel") }
    } message: {
      TextState(removalEffect(of: row))
    }
  }

  private static func removalEffect(of row: MissionCoordinator) -> String {
    let effect = String(localized: "Its pane closes, and its request goes away. The worktrees of its Missions stay.")
    return switch row.questionCount {
    case 0: effect
    case 1: effect + " " + String(localized: "It has 1 question without an answer, which is withdrawn.")
    default:
      effect + " "
        + String(localized: "It has \(row.questionCount) questions without an answer, which are withdrawn.")
    }
  }
}
