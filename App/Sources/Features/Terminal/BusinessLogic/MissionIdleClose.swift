import Foundation
import ProwlCLIShared

/// Store the cause, not localized text. A person can change the language between checks.
nonisolated enum MissionIdleHold: String, Codable, Error {
  case unpushed, changes, noRemote, checkout, protectedPane, work, unavailable

  var text: String {
    switch self {
    case .unpushed: String(localized: "The worktree or a submodule has unpushed commits.")
    case .changes: String(localized: "The worktree or a submodule has uncommitted changes.")
    case .noRemote: String(localized: "There is no remote branch to compare with this worktree.")
    case .checkout: String(localized: "Prowl couldn’t verify the worktree or its revision.")
    case .protectedPane: String(localized: "A pane still needs your attention before it can close.")
    case .work: String(localized: "The Mission still has unfinished work.")
    case .unavailable: String(localized: "Prowl couldn’t complete the checks to close this Mission.")
    }
  }
}

@MainActor
final class MissionIdleClose {
  private let inspect: (MissionWorktree) async throws -> MissionIdleHold?
  private let closer: () -> MissionCloser?
  private(set) var checks: [String: Task<Void, Never>] = [:]

  init(inspect: @escaping (MissionWorktree) async throws -> MissionIdleHold?, closer: @escaping () -> MissionCloser?) {
    self.inspect = inspect
    self.closer = closer
  }

  func check(
    _ id: String, timerID: UUID, in store: CoordinationStore, timers: MissionCloseTimers,
    retryRead: @escaping () -> Void
  ) {
    guard checks[id] == nil else { return }
    checks[id] = Task { [weak self] in
      guard let self else { return }
      defer { checks[id] = nil }
      do {
        guard let version = try store.missionActivityVersion(of: id), let mission = try store.mission(id: id) else {
          timers.retry(id)
          retryRead()
          return
        }
        let plan = Plan(id: id, timerID: timerID, activity: version, store: store, timers: timers)
        guard try plan.stillDue() else { return }
        do {
          guard store.worktreeRefusal(mission.worktree) == nil else { throw MissionIdleHold.checkout }
          if let reason = try await inspect(mission.worktree) { throw reason }
          guard let live = closer() else { throw MissionIdleHold.unavailable }
          try live.closeIfIdle(id, activity: version, reason: .init(kind: "inactive"), stillDue: plan.stillDue)
        } catch {
          // A postponement invalidates a late failure as well as a late success.
          guard try plan.stillDue() else { return }
          let reason: MissionIdleHold
          switch error {
          case let hold as MissionIdleHold: reason = hold
          case MissionMergeReason.protectedPane: reason = .protectedPane
          case MissionMergeReason.checkout: reason = .checkout
          case MissionMergeReason.work, MissionMergeReason.busy: reason = .work
          default: reason = .unavailable
          }
          // The due timer has no scheduled wake. Notify the list to show the reason and arm the next check.
          try store.database.transaction {
            try store.updateCloseTimer(of: id) { timer, _ in
              timer?.retry = .init(date: timers.now().date.addingTimeInterval(MissionCloseTimer.day), reason: reason)
            }
          }
        }
      } catch {
        timers.retry(id)
        retryRead()
        ProwlLogger("MissionIdleClose").warning("Could not check the close timer.", error: error)
      }
    }
  }

  @MainActor
  private struct Plan {
    let id: String
    let timerID: UUID
    let activity: UUID
    let store: CoordinationStore
    let timers: MissionCloseTimers

    func stillDue() throws -> Bool {
      guard timers.offersNotices, timers.due.contains(id), let mission = try store.mission(id: id),
        try store.missionActivityVersion(of: id) == activity,
        try store.missionFacts(of: mission, needsYou: store.needsYouWithoutText(in: id)).isIdleAfterAccept
      else { return false }
      var due = false
      try store.updateCloseTimer(of: id) { timer, _ in
        guard let timer, timer.id == timerID, timer.activity == activity else { return }
        due = timer.isDue(at: timers.now().date)
      }
      return due
    }
  }
}
