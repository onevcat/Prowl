import Foundation
import ProwlCLIShared

/// What brings the lead of a Mission back (docs-ai 103.037). Each one is the command of `prowl mission` for the person.
nonisolated enum MissionRecovery: Equatable, Hashable, Sendable {
  /// The sessions of the Mission and of the Missions below it.
  case resumeMission
  /// The last session of the lead.
  case resumeLead
  /// A lead that starts again from the brief and the worktree.
  case newSession
}

nonisolated extension MissionFacts {
  private var isLeadStarting: Bool { members.contains { $0.party == .lead && $0.state == .starting } }

  /// Nobody leads the Mission, and a quit of Prowl is not the only cause.
  var isLeadGone: Bool {
    switch state {
    case .running: members.contains { $0.party == .lead && $0.state == .gone }
    case .interrupted: !isLeadStarting && (interruption != .quit || wasLeadGone || didLeadFail)
    case .starting, .completed, .closed: false
    }
  }

  /// The ways to continue, with the usual one last. They do not depend on the reason: a result that waits hides that
  /// the lead is gone, but nobody can return it then.
  var recoveries: [MissionRecovery] {
    guard state == .running || state == .interrupted, !isLeadStarting else { return [] }
    // The other members went with the quit too.
    let resume: MissionRecovery = state == .interrupted && interruption != .reopen ? .resumeMission : .resumeLead
    if isLeadGone { return [.newSession, resume] }
    return state == .interrupted ? [resume] : []
  }
}

nonisolated extension MissionRecovery {
  var label: String {
    switch self {
    case .resumeMission: String(localized: "Resume Mission")
    case .resumeLead: String(localized: "Resume Lead")
    case .newSession: String(localized: "New Session")
    }
  }

  var help: String {
    switch self {
    case .resumeMission: String(localized: "Continue the sessions of this Mission and of the Missions below it")
    case .resumeLead: String(localized: "Continue the last session of the lead")
    case .newSession: String(localized: "Start the lead again without its last session")
    }
  }
}
