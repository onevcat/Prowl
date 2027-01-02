import Foundation
import ProwlCLIShared

/// A Mission in the sidebar (docs-ai 103.036). The mark, the label and the reason are the ones of its summary.
nonisolated struct MissionRow: Equatable, Identifiable, Sendable {
  let id: String
  let name: String
  let worktreeID: String
  let summary: MissionSummary
  /// The start of the question that the reason names. Only for the person.
  var question: String?
  let leadPane: AgentPane?
  let agents: [MissionRowAgent]
  /// The agent that started the Mission and waits for it. It is in no Mission itself.
  var coordinator: PaneWait?
  /// What brings the lead back, with the usual one last. Empty while the Mission has its lead.
  var recoveries: [MissionRecovery] = []
  /// The parent agent of the Mission has no session, so the person can choose a different one.
  var isParentGone = false
  /// The Mission or the coordinator that started it. Nil when the person did.
  var parentID: String?
  var lastEvent: MissionLastEvent?
  /// The turn of the lead runs. No event of the log says so.
  var isLeadWorking = false
  /// The open work that stops the accept of the result.
  var resultBlocker: String?
  /// The person started it in New Mission, and it does not run yet.
  var isNewStart = false
  /// Only a result waits, and its reminder had its time.
  var isQuiet = false
  /// A quiet line, never a reason to move the row or call the person.
  var closeNotice: MissionCloseNotice?

  /// The full line, with the start of the question.
  var help: String { [summary.text, question].compactMap(\.self).joined(separator: "\n") }

  static let questionLimit = 120

  /// The first line with text. An agent wrote it, so no character of it can change the layout or be invisible.
  static func firstLine(of text: String) -> String? {
    let lines = text.split(whereSeparator: \.isNewline).lazy.map { line in
      let scalars = line.replacing("\t", with: " ").unicodeScalars
      return String(String.UnicodeScalarView(scalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        .trimmingCharacters(in: .whitespaces)
    }
    guard let line = lines.first(where: { !$0.isEmpty }) else { return nil }
    return line.count > questionLimit ? line.prefix(questionLimit - 1) + "…" : line
  }
}

/// A pane of a Mission that shows a prompt.
nonisolated struct MissionPrompt: Equatable, Sendable {
  let surfaceID: UUID
  /// Nil for the agent that started the Mission.
  let agent: String?
}

nonisolated extension MissionRow {
  var prompts: [MissionPrompt] {
    let agents = agents.filter { $0.state == .blocked }.compactMap { agent in
      agent.pane.map { MissionPrompt(surfaceID: $0.surfaceID, agent: agent.name) }
    }
    return agents
      + [coordinator].compactMap(\.self).filter(\.showsPrompt).map { .init(surfaceID: $0.surfaceID, agent: nil) }
  }
}

nonisolated extension MissionRow {
  /// The pane that the reason tells the person to look at. Nil when it names none, or when the pane is not open.
  var reasonPane: AgentPane? {
    switch summary.reason {
    case .prompt(let parties): parties.lazy.compactMap(pane(of:)).first
    case .runtimeError(let party), .unseen(let party): pane(of: party)
    case .rolePrompt(let role), .roleError(let role), .unseenRole(let role), .role(let role, _):
      agents.lazy.compactMap(\.pane).first { $0.surfaceID == role.surfaceID }
    default: nil
    }
  }

  private func pane(of party: MissionSummary.Party) -> AgentPane? {
    if party == .lead { return leadPane }
    // The members come before the roles, and a role can have the name of a member.
    return agents.first { $0.name == party.name }?.pane
  }
}

/// Why the agent of a pane ended its turn and is not done.
nonisolated struct PaneWait: Equatable, Sendable {
  let surfaceID: UUID
  let reason: String
  var showsPrompt = false
}

/// What a pane is for the reminders of a Mission.
nonisolated enum MissionPaneRole: Equatable, Sendable {
  /// A member, or a role of its workflow.
  case agent
  /// The agent outside that started the Mission and waits for it.
  case coordinator
}

nonisolated extension [MissionRow] {
  /// The panes of the Missions. A pane that is both has the stricter role.
  var paneRoles: [UUID: MissionPaneRole] {
    let agents = flatMap(\.agents).compactMap { $0.pane?.surfaceID }.map { ($0, MissionPaneRole.agent) }
    let coordinators = compactMap(\.coordinator).map { ($0.surfaceID, MissionPaneRole.coordinator) }
    return Dictionary(agents + coordinators) { first, _ in first }
  }

  /// The reasons of all agents that wait, by pane.
  var waits: [UUID: String] {
    let members = flatMap(\.agents).compactMap { agent in
      agent.pane.flatMap { pane in agent.wait.map { PaneWait(surfaceID: pane.surfaceID, reason: $0) } }
    }
    return Dictionary((members + compactMap(\.coordinator)).map { ($0.surfaceID, $0.reason) }) { first, _ in first }
  }

  /// The panes that show a prompt.
  var prompts: Set<UUID> {
    Set(flatMap(\.prompts).map(\.surfaceID))
  }
}

/// A member, or the agent of a workflow role.
nonisolated struct MissionRowAgent: Equatable, Identifiable, Sendable {
  enum State: Equatable, Sendable {
    case starting, working, blocked, waiting, idle, gone
  }

  let id: String
  let name: String
  /// Nil for a role.
  var profileID: String?
  var runtime: String?
  let state: State
  /// Nil when no pane is open.
  var pane: AgentPane?
  /// What it waits for, only in the state `waiting`.
  var wait: String?
}

nonisolated extension MissionRowAgent {
  /// The facts of the summary decide who starts, so the row and the reason agree.
  init(member: MissionMember, in facts: MissionFacts, profileID: String?, runtime: String?, pane: AgentPane?) {
    let fact = facts.members.first { $0.party == (member.isLead ? .lead : .member(member.name)) }
    var state: State =
      if member.state == .gone {
        .gone
      } else {
        .init(fact?.activity ?? .init(), isStarting: fact.map(facts.isStarting) ?? false)
      }
    let wait = state == .idle ? fact.flatMap { facts.wait(of: $0.party)?.text } : nil
    if wait != nil { state = .waiting }
    self.init(
      id: member.id, name: member.name, profileID: profileID, runtime: runtime, state: state, pane: pane, wait: wait)
  }
}

nonisolated extension MissionRowAgent.State {
  init(_ activity: MemberActivity, isStarting: Bool) {
    self =
      if activity.isBlocked {
        .blocked
      } else if activity.isWorking {
        .working
      } else if isStarting {
        .starting
      } else {
        .idle
      }
  }
}
