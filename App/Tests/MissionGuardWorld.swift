import Foundation
import ProwlCLIShared

@testable import Prowl

/// A root Mission with a lead and a developer, an agent in no Mission, and shells.
@MainActor
final class MissionGuardWorld {
  static let caller: pid_t = 42
  let lead = UUID(), dev = UUID(), outsider = UUID(), shell = UUID()
  let devShell = UUID(), outsiderShell = UUID()
  /// A pane that Prowl opened for the Mission, for example a role of a gate.
  let gate = UUID()
  var members: [UUID: MissionParty] = [:]
  var agents: [UUID: String] = [:]
  var makers: [UUID: PaneMaker] = [:]
  var tabs: [[UUID]] = []
  /// The pane of the caller. Nil for a caller that Prowl cannot identify.
  var pane: UUID?
  /// The pane that the member token of the caller names.
  var tokenPane: UUID?

  init() {
    let mission = "mission"
    members = [
      lead: .init(agentID: "lead", membership: .init(missionID: mission, isLead: true)),
      dev: .init(agentID: "dev", membership: .init(missionID: mission)),
      gate: .init(agentID: nil, membership: .init(missionID: mission)),
    ]
    agents = [lead: "lead", dev: "dev", outsider: "outsider"]
    makers = [
      devShell: .init(surfaceID: dev, agentID: "dev"),
      outsiderShell: .init(surfaceID: outsider, agentID: "outsider"),
    ]
    tabs = [[shell, dev]]
  }

  var commandGuard: MissionCommandGuard {
    MissionCommandGuard(
      resolveCaller: { [self] context in
        guard context.callerProcessID == Self.caller, let pane else { return nil }
        return CallerPane(worktreeID: "wt", surfaceID: pane)
      },
      tokenPane: { [self] context in context.callerProcessID == Self.caller ? tokenPane : nil },
      place: { [self] pane in members[pane].map { MissionPanePlace(party: $0, isItself: pane != gate) } },
      memberWithID: { [self] id in members.values.first { $0.agentID == id } },
      agentID: { [self] in agents[$0] },
      hasAgent: { [self] in agents[$0] != nil },
      maker: { [self] in makers[$0] },
      resolve: { [self] selector in
        guard case .pane(let value) = selector, let pane = UUID(uuidString: value) else { return nil }
        return (pane, tabs.first { $0.contains(pane) } ?? [pane])
      },
      resolveClose: { selector in
        guard case .pane(let value) = selector, let pane = UUID(uuidString: value) else { return [] }
        return [pane]
      })
  }

  func refusal(_ command: Command, from pane: UUID?) -> String? {
    self.pane = pane
    return commandGuard.refusal(for: command, context: CLICommandContext(callerProcessID: Self.caller))?.message
  }

  func caller(at pane: UUID?) throws -> MissionCaller {
    self.pane = pane
    return try commandGuard.caller(CLICommandContext(callerProcessID: Self.caller))
  }
}
