import ComposableArchitecture
import Foundation

extension AppFeature {
  /// The popover of the bell shows the item, but the window can be without a bell. Then the pane that asks brings it,
  /// or the worktree of the Mission when that pane is closed.
  func bringBell(for version: String, state: State) -> Effect<Action> {
    let repositories = state.repositories
    guard !repositories.showsNotificationsBell, let item = state.needsYou.items.first(where: { $0.version == version })
    else { return .none }
    let worktree = repositories.missions.rows.first { $0.id == item.missionID }
      .flatMap { repositories.terminalWorktree(ofMission: $0) }
    return .run { @MainActor send in
      if let pane = terminalClient.pane(of: item), repositories.canShowTerminal(of: pane.worktreeID) {
        send(.repositories(.showPane(pane)))
      } else if let worktree, repositories.canShowTerminal(of: worktree.id) {
        let isFolder = repositories.worktree(for: worktree.id) == nil
        send(.repositories(isFolder ? .selectRepository(worktree.id) : .selectWorktree(worktree.id)))
      } else {
        // A request that stays would open the popover at the next selection of a terminal.
        send(.needsYou(.showEnded))
        send(.repositories(.showToast(.warning(String(localized: "Select a worktree to answer this question.")))))
      }
    }
  }
}
