import ComposableArchitecture
import Foundation

/// The rows of Missions under the worktrees of the sidebar (docs-ai 103.036).
@Reducer
struct SidebarMissionsFeature {
  @ObservableState
  struct State: Equatable {
    /// Nil while the switch of Missions is off. Then the sidebar has no sign of them.
    var rows: [MissionRow]?
    var coordinators: [MissionCoordinator] = []
    /// The setting of the person.
    var showsRows = true
    var expandedIDs: Set<MissionRow.ID> = []
    /// The Missions whose lead starts because of a click.
    var recovering: Set<MissionRow.ID> = []
    /// Why the last click did not bring the lead back.
    var failures: [MissionRow.ID: String] = [:]
    @Presents var adoption: MissionAdoptionFeature.State?

    var isVisible: Bool { rows != nil && showsRows }

    var page: MissionPage { .init(missions: rows ?? [], coordinators: coordinators) }

    func rows(in worktreeID: Worktree.ID) -> [MissionRow] {
      guard showsRows, let rows, !rows.isEmpty else { return [] }
      let id = PathPolicy.trimmingTrailingSlashes(worktreeID)
      return rows.filter { $0.worktreeID == id }
    }

    /// The most urgent state that needs the person, for the mark of the worktree.
    func alert(in worktreeID: Worktree.ID) -> MissionSummary.Attention? {
      let found = rows(in: worktreeID).compactMap(\.summary.attention)
      return [.needsYou, .problem].first(where: found.contains)
    }

    /// The panes that belong to a Mission, also to one of a different worktree.
    var missionPanes: Set<UUID> { Set((rows ?? []).flatMap(\.agents).compactMap { $0.pane?.surfaceID }) }
  }

  enum Action: Equatable {
    case rowsChanged([MissionRow], coordinators: [MissionCoordinator] = [])
    case rowTapped(MissionRow.ID)
    case agentTapped(AgentPane)
    case recoveryTapped(MissionRow.ID, MissionRecovery)
    case recoveryFinished(MissionRow.ID, failure: String?)
    case newParentTapped(MissionRow.ID)
    case adoptionOffered(MissionAdoptionOffer)
    case adoption(PresentationAction<MissionAdoptionFeature.Action>)
    case delegate(Delegate)
  }

  @CasePathable
  enum Delegate: Equatable {
    case openPane(AgentPane)
  }

  @Dependency(TerminalClient.self) private var terminalClient

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .rowsChanged(let rows, let coordinators):
        state.rows = rows
        state.coordinators = coordinators
        state.expandedIDs.formIntersection(rows.map(\.id))
        // The next loss of the lead has nothing to do with this failure.
        state.failures = state.failures.filter { id, _ in rows.contains { $0.id == id && !$0.recoveries.isEmpty } }
        return .none

      case .rowTapped(let id):
        guard let row = state.rows?.first(where: { $0.id == id }) else { return .none }
        guard state.expandedIDs.remove(id) == nil else { return .none }
        state.expandedIDs.insert(id)
        guard row.summary.isSeen == false else { return .none }
        return .run { _ in await terminalClient.markMissionSeen(id) }

      case .agentTapped(let pane):
        return .send(.delegate(.openPane(pane)))

      case .recoveryTapped(let id, let recovery):
        guard state.rows?.first(where: { $0.id == id })?.recoveries.contains(recovery) == true,
          state.recovering.insert(id).inserted
        else { return .none }
        state.failures[id] = nil
        return .run { send in
          await send(.recoveryFinished(id, failure: await terminalClient.recoverMission(id, recovery)))
        }

      case .recoveryFinished(let id, let failure):
        state.recovering.remove(id)
        guard state.rows?.contains(where: { $0.id == id }) == true else { return .none }
        state.failures[id] = failure
        return .none

      case .newParentTapped(let id):
        guard state.rows?.first(where: { $0.id == id })?.isParentGone == true else { return .none }
        return .run { send in
          guard let offer = await terminalClient.missionAdoption(id) else { return }
          await send(.adoptionOffered(offer))
        }

      case .adoptionOffered(let offer):
        state.adoption = .init(offer: offer)
        return .none

      case .adoption, .delegate:
        return .none
      }
    }
    .ifLet(\.$adoption, action: \.adoption) { MissionAdoptionFeature() }
  }
}
