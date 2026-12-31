import Foundation

/// The close event identifies a particular close, even when the same team closes twice.
nonisolated struct ClosedMission: Identifiable, Equatable, Sendable {
  let id: String
  let name: String
  let worktree: MissionWorktree
  let sequence: Int
  let time: Date
  let reason: MissionCloseReason?
}

/// Stored by close sequence in the Mission body. Older apps may not have written a reason.
nonisolated struct MissionCloseReason: Codable, Equatable, Sendable {
  let kind: String
  var reference: String?
  var url: String?
}

nonisolated enum MissionReopenResult: Equatable, Sendable {
  case reopened(warnings: [String])
  /// The Mission is open again, but its lead did not start.
  case interrupted(String)
  /// This click did not open the Mission.
  case failed(String)
}

/// A closed Mission in the sidebar.
nonisolated struct ClosedMissionRow: Identifiable, Equatable, Sendable {
  let mission: ClosedMission
  /// Why it cannot reopen now. The reopen checks all of it again.
  var blocker: String?

  var id: String { mission.id }
}

/// The last teams that closed, from the newest one.
nonisolated struct ClosedMissionPage: Equatable, Sendable {
  var rows: [ClosedMissionRow] = []
  var hasMore = false
}

nonisolated extension ClosedMission {
  /// A kind from a later app has no text here.
  var reasonText: String {
    switch reason?.kind {
    case "manual": String(localized: "Closed by you")
    case "command": String(localized: "Closed by a command")
    case "parent": String(localized: "Closed by its parent agent")
    case "inactive": String(localized: "Closed after three days without work")
    case "merged":
      reason?.reference.map { String(localized: "Closed when \($0) merged") }
        ?? String(localized: "Closed when its pull request merged")
    default: String(localized: "Closed")
    }
  }
}

extension MissionCloseReason {
  init?(legacyActor: String) {
    if legacyActor == TaskParty.person.stored {
      self.init(kind: "manual")
    } else if legacyActor.hasPrefix("pane:") || legacyActor.hasPrefix("cli:") {
      self.init(kind: "command")
    } else {
      return nil
    }
  }
}
