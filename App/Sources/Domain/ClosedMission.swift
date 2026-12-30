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
  case failed(String)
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
