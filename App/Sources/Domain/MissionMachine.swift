import Foundation
import ProwlCLIShared

/// The lifecycle of a Mission (docs-ai 103.029). The owner stores the new state; nil is a replay.
nonisolated struct MissionMachine {
  enum Event: Equatable {
    /// The lead has a pane: the start is complete.
    case leadStarted
    case restart
    /// The parent accepted the result.
    case accepted
    /// The parent or the lead gave a new task. The first brief comes before the start is complete, and the first task
    /// of a new session comes before the lead is back.
    case newTask
    case close(openChildren: [String])
    /// The places of the members are reserved. The lead then brings it to `running`.
    case reopen
    /// The lead lost its pane before the reopen was complete.
    case reopenFailed
  }

  let state: MissionState

  func apply(_ event: Event) throws -> MissionState? {
    switch (event, state) {
    case (.close, .closed): return nil
    case (.close(let children), _):
      guard children.isEmpty else { throw MissionRefusal.openChildren(children) }
      return .closed
    case (.leadStarted, .starting), (.leadStarted, .interrupted), (.newTask, .completed): return .running
    case (.restart, .running), (.reopen, .closed), (.reopenFailed, .running): return .interrupted
    // The person can accept a result while the lead is not resumed. A close stays final.
    case (.accepted, .running), (.accepted, .interrupted): return .completed
    case (.leadStarted, .running), (.leadStarted, .completed),
      (.newTask, .running), (.newTask, .starting), (.newTask, .interrupted), (.accepted, .completed),
      (.restart, .interrupted),
      (.restart, .completed),
      (.restart, .closed), (.accepted, .closed), (.reopenFailed, .interrupted),
      (.reopenFailed, .completed):
      return nil
    default: throw MissionRefusal.wrongState(state)
    }
  }

  /// A member or another pane can start. The lead of a new Mission has its place from the registration.
  func admitLaunch() throws {
    guard [.running, .interrupted, .completed].contains(state) else { throw MissionRefusal.wrongState(state) }
  }
}

/// Fixed defaults. A coordinator uses one level of the tree and is not a live member.
nonisolated enum MissionLimits {
  static let depth = 3
  /// Members that start or are live, with the lead. A member that is gone does not count.
  static let members = 6
  static let live = 20
}

/// The Mission runs, but Prowl could not read it for the answer. Nothing was refused.
nonisolated struct MissionStartUnread: CommandErrorConvertible, Equatable {
  let id: String
  /// The pane of the lead.
  var pane: UUID?

  var commandError: CommandError {
    .init(
      code: CLIErrorCode.missionFailed,
      message: "The Mission \(id) started, but Prowl could not read it. Do not start it again. "
        + "Look at it with prowl mission status \(id).")
  }
}

/// An error that knows its answer on the command line.
nonisolated protocol CommandErrorConvertible: Error {
  var commandError: CommandError { get }
}

nonisolated enum MissionRefusal: Error, Equatable {
  case worktreeInUse([MissionRecord])
  case worktreeMissing
  /// The folder of the coordinators. No team can work there.
  case coordinatorFolder
  /// The person permitted only `permitted` for this coordinator.
  case repositoryNotPermitted(String, permitted: [String])
  /// As above. All are names, but `seat` is the seat with the refused Profile.
  case profileNotPermitted(String, seat: String, permitted: [String])
  /// The path has a different worktree than at the start of the Mission.
  case worktreeChanged
  /// Something else holds the worktree, for example an archive.
  case worktreeBusy(String)
  case allPaused
  case paused(String)
  case depthLimit
  /// The Mission above this one, which is not closed, moved down while this one was closed.
  case reopenDepthLimit(parent: String)
  case memberLimit
  case liveLimit
  /// Prowl has no live record or no native session of the agent, so a restart would lose the parent.
  case parentNotDurable
  case unknownSeat(String)
  case duplicateID
  case notFound
  case wrongState(MissionState)
  case openChildren([String])
  /// The Mission of the parent agent is closed.
  case parentClosed(String)
  /// Only a Mission whose parent agent is gone gets a different one.
  case parentNotGone(String)
  /// The agent is a member of this Mission or of one below it.
  case parentInTree(String)
  /// The person gave the Mission to the agent `parent`. `pane` is nil when that agent has none now.
  case parentChanged(mission: String, parent: String, pane: UUID?)
  /// The Mission closed before its lead had a session, so a reopen has nothing to continue.
  case neverStarted
  /// The launch was released, or another launch replaced it.
  case launchEnded
  case memberNotGone
  case memberNotDurable
}

/// The worktree that a Mission started in. A path alone does not identify it: a new worktree can
/// have the path of a deleted one.
nonisolated struct MissionWorktree: Codable, Equatable {
  let id: String
  let path: String
  let root: String
  /// The branch at the start. Members can change it, so it does not identify the worktree.
  let branch: String
  /// Only the creation date of the folder, never its change date. Nil when the file system has none.
  let created: Date?

  /// Nil when Prowl cannot confirm it. Then it must not resume or act by itself.
  func isSame(as current: MissionWorktree) -> Bool? {
    guard id == current.id, path == current.path, root == current.root else { return false }
    guard let created, let now = current.created else { return nil }
    return created == now
  }
}

nonisolated struct MissionSeat: Codable, Equatable {
  /// The seat that each Mission has. Only its member speaks to the parent.
  static let lead = "lead"

  let name: String
  let profileID: String
}

nonisolated enum MissionParent: Hashable {
  case person
  /// A coordinator or a member of another Mission.
  case agent(agentID: String)
}

nonisolated struct MissionRegistration {
  let id: String
  let name: String
  let worktree: Worktree
  let parent: MissionParent
  let seats: [MissionSeat]
  var initialBrief: String?
  /// The same instructions for each member, also for one that starts later.
  var protocolText: String?
  var submitGates: [String: String]?
  /// HEAD of the worktree before the lead starts.
  var startCommit: String?
}

nonisolated struct MissionRecord: Equatable {
  let id: String
  let name: String
  let created: Date
  let state: MissionState
  let parent: MissionParent
  /// The Mission (or the coordinator) of the parent agent. Nil when the parent is the person.
  let parentMissionID: String?
  let worktree: MissionWorktree
  let seats: [MissionSeat]
  /// The name of the body with the instructions of the team.
  let protocolBody: String?
  var submitGates: [String: String]?
  /// HEAD before the lead started. Nil when Prowl could not read it, and for an older Mission.
  var startCommit: String?
  /// The person saw that the Mission is completed.
  var isSeen = false
  /// The IDs of the members that ran at the last close.
  var membersAtClose: [String] = []
  var reportLink: MissionReportLink?
  /// The IDs of the members that ran at the last quit and did not get a pane after it.
  var membersAtQuit: [String] = []
}

/// One reserved place among the live members. A new launch of a member has a new ID.
nonisolated struct MissionLaunch: Equatable {
  let id: String
  let missionID: String
  /// Nil for a pane that is not of a member.
  let memberID: String?
  /// The name of the member, such as `dev-1`.
  var memberName: String?
}

nonisolated enum MissionPlace: Equatable {
  /// A new member of this seat.
  case member(seat: String)
  /// A member whose last launch ended.
  case relaunch(memberID: String)
  /// A pane that belongs to the Mission and is not a member, such as a role of a workflow.
  case pane(detail: String)
}

nonisolated struct MissionReservation: Equatable {
  let mission: MissionRecord
  /// Nil when an earlier request with the same ID made this Mission: do not launch again.
  let lead: MissionLaunch?
}

nonisolated struct MissionMember: Equatable {
  let missionID: String
  let id: String
  let name: String
  let seat: String
  /// It never changes, also when the member gets a new session. Nil until the first launch has a pane.
  let agentID: String?
  /// The last launch in this app process.
  let launchID: String?
  /// The pane of that launch. When the member is gone, the pane can be closed or hold only a shell.
  let pane: UUID?
  let state: MissionMemberState

  var isLead: Bool { seat == MissionSeat.lead }
  /// It has no pane and no place among the live members, and can come back.
  var isAway: Bool { state == .gone || state == .dismissed }

  /// The command that gives work to it. The parent and the person must name the Mission.
  var assignCommand: String {
    "prowl mission assign \(name)" + (isLead ? " --mission \(missionID)" : "")
  }

  /// The command that continues its session after a quit. For the lead it brings back the whole team.
  var resumeCommand: String {
    isLead ? "prowl mission resume \(missionID)" : assignCommand + " --resume"
  }
}

/// What a pane is for the Missions.
nonisolated enum MissionPane: Equatable {
  case coordinator(missionID: String)
  case member(MissionMember)
  case other(missionID: String, detail: String)
  case none
}
