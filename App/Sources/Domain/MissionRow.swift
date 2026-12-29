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

/// A member, or the agent of a workflow role.
nonisolated struct MissionRowAgent: Equatable, Identifiable, Sendable {
  enum State: Equatable, Sendable {
    case starting, working, blocked, idle, gone
  }

  let id: String
  let name: String
  /// Nil for a role.
  var profileID: String?
  var runtime: String?
  let state: State
  /// Nil when no pane is open.
  var pane: AgentPane?
}

nonisolated extension MissionRowAgent {
  /// The facts of the summary decide who starts, so the row and the reason agree.
  init(member: MissionMember, in facts: MissionFacts, profileID: String?, runtime: String?, pane: AgentPane?) {
    let fact = facts.members.first { $0.party == (member.isLead ? .lead : .member(member.name)) }
    let state: State =
      if member.state == .gone {
        .gone
      } else {
        .init(fact?.activity ?? .init(), isStarting: fact.map(facts.isStarting) ?? false)
      }
    self.init(id: member.id, name: member.name, profileID: profileID, runtime: runtime, state: state, pane: pane)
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
