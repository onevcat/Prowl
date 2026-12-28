import Foundation
import ProwlCLIShared

/// Who runs a command, for the rules of Missions (docs-ai 103.029). Only this function decides it: the pane is the
/// first evidence, so a member whose agent ended is never taken for the person.
nonisolated enum MissionCaller: Equatable {
  /// A pane of Prowl with no agent and no part in a Mission.
  case person(pane: UUID)
  /// `agentID` is nil when Prowl has no record of the agent.
  case agent(pane: UUID, agentID: String?)
  case member(MissionMember, pane: UUID)
  /// The pane belonged to a member that is gone, or it is another pane of a Mission.
  case ended
  /// Not in a pane of Prowl.
  case outside

  @MainActor
  init(pane: UUID?, store: CoordinationStore, agentID: (UUID) -> String?, hostsAgent: (UUID) -> Bool) throws {
    guard let pane else {
      self = .outside
      return
    }
    switch try store.missionPane(at: pane) {
    case .member(let member):
      self = member.state == .live && member.pane == pane ? .member(member, pane: pane) : .ended
    case .other:
      self = .ended
    case .coordinator, .none:
      if let agentID = agentID(pane) {
        self = .agent(pane: pane, agentID: agentID)
      } else {
        self = hostsAgent(pane) ? .agent(pane: pane, agentID: nil) : .person(pane: pane)
      }
    }
  }

  var agentID: String? {
    switch self {
    case .agent(_, let agentID): agentID
    case .member(let member, _): member.agentID
    case .person, .ended, .outside: nil
    }
  }
}
