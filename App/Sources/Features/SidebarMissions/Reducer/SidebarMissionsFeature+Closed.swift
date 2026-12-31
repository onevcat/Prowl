import ComposableArchitecture
import Foundation

/// The section Recently Closed at the end of the Missions page. Nothing reads the history before it opens.
nonisolated struct ClosedMissionList: Equatable, Sendable {
  static let pageSize = 20

  var isOpen = false
  /// Nil before the first read, and after one that failed.
  var page: ClosedMissionPage?
  var didFail = false
  /// A list that grows is read again from its start, because a new close moves the others.
  var limit = pageSize
  /// The history changed while the pointer moved above the list.
  var isOld = false
  var reopening: Set<ClosedMission.ID> = []
  /// Why the last click did not open the Mission, by the sequence of the close. The next close is a different one.
  var failures: [Int: String] = [:]
}

/// Recently Closed (docs-ai 103.045).
extension SidebarMissionsFeature {
  @CasePathable
  enum ClosedAction: Equatable {
    case headerTapped
    case showMoreTapped
    case pageRead(ClosedMissionPage?)
    /// The check of a worktree can have a different answer now.
    case worktreesChanged
    case reopenTapped(ClosedMission.ID)
    case reopenFinished(ClosedMission, MissionReopenResult)
    case logTapped(ClosedMission.ID)
  }

  private nonisolated enum ClosedCancelID { case read }

  func reduceClosed(_ state: inout State, _ action: ClosedAction) -> Effect<Action> {
    switch action {
    case .headerTapped:
      guard !state.closed.isOpen else {
        state.closed = .init(reopening: state.closed.reopening)
        return .cancel(id: ClosedCancelID.read)
      }
      state.closed.isOpen = true
      return readClosed(&state)

    case .showMoreTapped:
      state.closed.limit += ClosedMissionList.pageSize
      return readClosed(&state)

    case .pageRead(let page):
      guard state.closed.isOpen else { return .none }
      state.closed.didFail = page == nil
      state.closed.page = page
      return .none

    case .worktreesChanged:
      return readClosedAtRest(&state)

    case .reopenTapped(let id):
      guard let row = state.closed.page?.rows.first(where: { $0.id == id }), row.blocker == nil,
        state.closed.reopening.insert(id).inserted
      else { return .none }
      state.closed.failures[row.mission.sequence] = nil
      state.arriving.insert(id)
      return .run { send in
        await send(.closed(.reopenFinished(row.mission, await terminalClient.reopenMission(row.mission))))
      }

    case .reopenFinished(let mission, let result):
      state.closed.reopening.remove(mission.id)
      switch result {
      case .reopened(let warnings):
        state.note(warnings.isEmpty ? nil : warnings.joined(separator: "\n"), on: mission.id)
      case .interrupted(let cause):
        state.note(cause, on: mission.id)
      case .failed(let cause):
        state.arriving.remove(mission.id)
        if state.closed.isOpen { state.closed.failures[mission.sequence] = cause }
      }
      return readClosed(&state)

    case .logTapped(let id):
      guard let row = state.closed.page?.rows.first(where: { $0.id == id }) else { return .none }
      state.closedLog = .init(mission: row.mission)
      return .none
    }
  }

  /// After the rows changed: shows a Mission that a click opened, and keeps the section current.
  func followClosed(_ state: inout State, from old: Set<MissionRow.ID>) -> Effect<Action> {
    let ids = Set(state.rows.map(\.id))
    guard ids != old else { return .none }
    let arrived = state.arriving.intersection(ids)
    state.arriving.subtract(arrived)
    for id in arrived where state.reopenNotes[id] != nil { state.expandedIDs.insert(id) }
    // The person waits for this change, so the pointer does not hold it back.
    guard let id = arrived.first else { return readClosedAtRest(&state) }
    return .merge(reveal(id, state: &state), readClosed(&state))
  }

  /// The pointer rests again or left the list.
  func readOldClosed(_ state: inout State) -> Effect<Action> {
    state.closed.isOld ? readClosed(&state) : .none
  }

  /// A change that the person did not ask for waits for the pointer.
  private func readClosedAtRest(_ state: inout State) -> Effect<Action> {
    guard state.closed.isOpen, state.isOrderHeld else { return readClosed(&state) }
    state.closed.isOld = true
    return .none
  }

  private func readClosed(_ state: inout State) -> Effect<Action> {
    guard state.closed.isOpen else { return .none }
    state.closed.isOld = false
    return .run { [limit = state.closed.limit] send in
      await send(.closed(.pageRead(await terminalClient.closedMissions(limit))))
    }
    .cancellable(id: ClosedCancelID.read, cancelInFlight: true)
  }
}

extension SidebarMissionsFeature.State {
  /// The result can come before the row.
  fileprivate mutating func note(_ text: String?, on id: MissionRow.ID) {
    reopenNotes[id] = text
    if text != nil, rows.contains(where: { $0.id == id }) { expandedIDs.insert(id) }
  }

  /// Drops the notes of the Missions that closed, and of those whose lead is back.
  mutating func dropReopenNotes(from old: [MissionRow]) {
    reopenNotes = reopenNotes.filter { id, _ in
      guard let row = rows.first(where: { $0.id == id }) else { return arriving.contains(id) }
      return !row.recoveries.isEmpty || old.first { $0.id == id }?.recoveries.isEmpty != false
    }
  }
}
