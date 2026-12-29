import ComposableArchitecture
import Foundation

/// The person chooses the agent that becomes the parent of a Mission (docs-ai 103.037).
@Reducer
struct MissionAdoptionFeature {
  @ObservableState
  struct State: Equatable, Identifiable {
    var offer: MissionAdoptionOffer
    /// The ID of the agent. Nothing is chosen at the start, because the choice moves work.
    var selection: String?
    var failure: String?

    var id: String { offer.missionID }

    var canConfirm: Bool { offer.candidates.contains { $0.id == selection } }
  }

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    case confirmTapped
    case adoptionFailed(String, MissionAdoptionOffer?)
    case cancelTapped
  }

  @Dependency(TerminalClient.self) private var terminalClient
  @Dependency(\.dismiss) private var dismiss

  var body: some Reducer<State, Action> {
    BindingReducer()
    Reduce { state, action in
      switch action {
      case .binding:
        return .none

      case .confirmTapped:
        guard state.canConfirm, let agent = state.selection else { return .none }
        state.failure = nil
        return .run { [offer = state.offer] send in
          guard let failure = await terminalClient.adoptMission(offer, agent) else { return await dismiss() }
          await send(.adoptionFailed(failure, await terminalClient.missionAdoption(offer.missionID)))
        }

      case .adoptionFailed(let failure, let offer):
        state.failure = failure
        // The next try is about what the person reads now.
        if let offer { state.offer = offer }
        if !state.canConfirm { state.selection = nil }
        return .none

      case .cancelTapped:
        return .run { _ in await dismiss() }
      }
    }
  }
}
