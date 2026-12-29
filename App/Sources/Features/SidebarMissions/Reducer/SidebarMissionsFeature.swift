import ComposableArchitecture
import Foundation

/// The rows of Missions under the worktrees of the sidebar (docs-ai 103.036).
@Reducer
struct SidebarMissionsFeature {
  @ObservableState
  struct State: Equatable {
    /// Nil while the switch of Missions is off. Then the sidebar has no sign of them.
    var rows: [MissionRow]?
    /// The setting of the person.
    var showsRows = true
    var expandedIDs: Set<MissionRow.ID> = []

    var isVisible: Bool { rows != nil && showsRows }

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
    case rowsChanged([MissionRow])
    case rowTapped(MissionRow.ID)
    case agentTapped(AgentPane)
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
      case .rowsChanged(let rows):
        state.rows = rows
        state.expandedIDs.formIntersection(rows.map(\.id))
        return .none

      case .rowTapped(let id):
        guard let row = state.rows?.first(where: { $0.id == id }) else { return .none }
        guard state.expandedIDs.remove(id) == nil else { return .none }
        state.expandedIDs.insert(id)
        guard row.summary.isSeen == false else { return .none }
        return .run { _ in await terminalClient.markMissionSeen(id) }

      case .agentTapped(let pane):
        return .send(.delegate(.openPane(pane)))

      case .delegate:
        return .none
      }
    }
  }
}
