import Foundation
import ProwlCLIShared

/// What a Mission needs now: one state and one line. Each surface shows this one and computes no other
/// (docs-ai 103.036).
nonisolated struct MissionSummary: Equatable, Sendable {
  let state: MissionSummaryState
  let reason: Reason
  /// Only for a completed Mission.
  var isSeen: Bool?

  /// An agent or a Mission that somebody waits for.
  enum Party: Equatable, Sendable {
    case lead
    case member(String)
    /// A member of a different Mission.
    case outside(member: String, mission: String)
    /// A different Mission, as the holder of its brief.
    case mission(String)
    /// The agent that started the Mission, when it is in no Mission.
    case parent
    case person
    case other
  }

  enum Reason: Equatable, Sendable {
    // Needs you
    case item(NeedsYouItem.Kind, others: Int)
    case prompt([Party])
    // Problem
    case interrupted
    case leadGone
    case memberGone(Party, tasks: Int)
    case memberGoneWithQuestion(Party, asker: Party)
    case taskInterrupted(Party)
    // Running
    case starting([Party])
    case working([Party], accepted: Int, tasks: Int)
    case background([Party])
    // Waiting
    case held(Party, messages: Int)
    case answer(asker: Party, receiver: Party)
    case returnLimit(Party)
    case decision(holder: Party, giver: Party, DispatchCompletionOutcome)
    case child(Party, mission: Party)
    case result(Party)
    case resultDecision(Party, DispatchCompletionOutcome)
    case noTask(Party)
    // Completed
    case accepted
  }

  /// Nil for a closed Mission: nothing of it can change.
  init?(_ facts: MissionFacts) {
    guard facts.state != .closed else { return nil }
    if let reason = facts.needsYou {
      (state, self.reason) = (.needsYou, reason)
    } else if facts.state == .completed {
      (state, self.reason, isSeen) = (.completed, .accepted, facts.isSeen)
    } else if let reason = facts.problem {
      (state, self.reason) = (.problem, reason)
    } else if let reason = facts.running {
      (state, self.reason) = (.running, reason)
    } else {
      (state, self.reason) = (.waiting, facts.waiting)
    }
  }
}

/// A Mission at one moment, from the store and from the live panes.
nonisolated struct MissionFacts: Equatable, Sendable {
  typealias Party = MissionSummary.Party

  struct Member: Equatable, Sendable {
    let party: Party
    var state = MissionMemberState.live
    var activity = MemberActivity()
  }

  enum TaskState: Equatable, Sendable {
    case open
    /// Its holder lost it with its pane.
    case interrupted
    /// It has a result with no decision. A failed one cannot be accepted.
    case submitted(DispatchCompletionOutcome)
    case accepted
  }

  /// The brief, a task of a member, or the brief of a child Mission.
  struct Task: Equatable, Sendable {
    var isBrief = false
    let holder: Party
    var giver = Party.lead
    var state = TaskState.open

    fileprivate var isOfChildMission: Bool { if case .mission = holder { true } else { false } }
    fileprivate var outcome: DispatchCompletionOutcome? {
      if case .submitted(let outcome) = state { outcome } else { nil }
    }
  }

  /// An open question that a member asked, passed on, or got. The receiver is the party that must answer now.
  struct Question: Equatable, Sendable {
    let asker: Party
    let receiver: Party
    var isReturnLimit = false
  }

  var state = MissionState.running
  var parent = Party.person
  var isSeen = false
  var members: [Member] = []
  /// Without the cancelled ones. A task of an earlier brief is not here.
  var tasks: [Task] = []
  var questions: [Question] = []
  /// The items of this Mission for the person, the oldest first.
  var items: [NeedsYouItem.Kind] = []
}

nonisolated extension MissionFacts {
  typealias Reason = MissionSummary.Reason

  private var brief: Task? { tasks.last(where: \.isBrief) }
  private var parts: [Task] { tasks.filter { !$0.isBrief && !$0.isOfChildMission } }

  private func parties(where condition: (MemberActivity) -> Bool) -> [Party] {
    members.filter { $0.state == .live && condition($0.activity) }.map(\.party)
  }

  fileprivate var needsYou: Reason? {
    if let item = items.first { return .item(item, others: items.count - 1) }
    let blocked = parties(where: \.isBlocked)
    return blocked.isEmpty ? nil : .prompt(blocked)
  }

  fileprivate var problem: Reason? {
    if state == .interrupted { return .interrupted }
    let gone = members.filter { $0.state == .gone }.map(\.party)
    // The party above can still accept a result that is there.
    if gone.contains(.lead), brief?.outcome == nil { return .leadGone }
    for party in gone {
      let open = parts.count { $0.holder == party && [.open, .interrupted].contains($0.state) }
      if open > 0 { return .memberGone(party, tasks: open) }
      if let question = questions.first(where: { $0.receiver == party }) {
        return .memberGoneWithQuestion(party, asker: question.asker)
      }
    }
    return tasks.first { !$0.isOfChildMission && $0.state == .interrupted }.map { .taskInterrupted($0.holder) }
  }

  fileprivate var running: Reason? {
    let working = parties(where: \.isWorking)
    if !working.isEmpty {
      return .working(working, accepted: parts.count { $0.state == .accepted }, tasks: parts.count)
    }
    let starting = members.filter { $0.state == .starting }.map(\.party)
    if !starting.isEmpty { return .starting(starting) }
    let background = parties(where: \.hasBackgroundWork)
    return background.isEmpty ? nil : .background(background)
  }

  /// Nobody works. The first cause is the one that stops the others: a member that waits for an answer cannot send
  /// its result, and the lead cannot send its own before that.
  fileprivate var waiting: Reason {
    if let member = members.first(where: { $0.state == .live && $0.activity.heldMessages > 0 }) {
      return .held(member.party, messages: member.activity.heldMessages)
    }
    if let question = questions.first {
      return question.isReturnLimit
        ? .returnLimit(question.receiver) : .answer(asker: question.asker, receiver: question.receiver)
    }
    for task in tasks where !task.isBrief {
      if let outcome = task.outcome { return .decision(holder: task.holder, giver: task.giver, outcome) }
    }
    if let task = parts.first(where: { $0.state == .open }) { return .result(task.holder) }
    if let task = tasks.first(where: \.isOfChildMission) { return .child(task.giver, mission: task.holder) }
    switch brief?.state {
    case .submitted(let outcome): return .resultDecision(parent, outcome)
    case .open, .interrupted: return .result(.lead)
    case .accepted, nil: return .noTask(parent)
    }
  }
}

// MARK: - Text

nonisolated extension MissionSummary.Party {
  var name: String {
    switch self {
    case .lead: String(localized: "the lead")
    case .member(let name): name
    case .outside(MissionSeat.lead, let mission): String(localized: "the lead of the Mission “\(mission)”")
    case .outside(let member, let mission): String(localized: "\(member) of the Mission “\(mission)”")
    case .mission(let name): String(localized: "the Mission “\(name)”")
    case .parent: String(localized: "the agent that started this Mission")
    case .person: String(localized: "you")
    case .other: String(localized: "an agent outside this Mission")
    }
  }

  /// The name of a member stays as it is, because commands use it.
  fileprivate var start: String {
    switch self {
    case .member(let name): name
    case .outside(let member, _) where member != MissionSeat.lead: name
    default: name.prefix(1).uppercased() + name.dropFirst()
    }
  }
}

nonisolated extension MissionSummary {
  /// A person that did not read any documentation must understand this line. An agent reads it too, but must not
  /// parse it.
  var text: String { reason.text }
}

nonisolated extension MissionSummary.Reason {
  var text: String {
    switch self {
    case .item(let kind, let others): Self.text(kind) + Self.more(others)
    case .prompt(let members):
      if members.count == 1 {
        String(localized: "\(members[0].start) shows a prompt in its pane and waits for your answer.")
      } else {
        String(localized: "\(Self.list(members)) show prompts in their panes and wait for your answers.")
      }
    case .interrupted, .leadGone, .memberGone, .memberGoneWithQuestion, .taskInterrupted: problemText
    case .starting(let members):
      if members.count == 1 {
        String(localized: "\(members[0].start) starts.")
      } else {
        String(localized: "\(Self.list(members)) start.")
      }
    case .working(let members, let accepted, let tasks):
      (members.count == 1
        ? String(localized: "\(members[0].start) works.") : String(localized: "\(Self.list(members)) work."))
        + (tasks == 0 ? "" : " " + Self.progress(accepted, of: tasks))
    case .background(let members):
      if members.count == 1 {
        String(localized: "\(members[0].start) waits for its background job.")
      } else {
        String(localized: "\(Self.list(members)) wait for their background jobs.")
      }
    case .accepted: String(localized: "The result is accepted.")
    default: waitingText
    }
  }

  private var problemText: String {
    switch self {
    case .interrupted: String(localized: "Prowl quit while the Mission ran, and the lead is not back yet.")
    case .memberGone(let member, let tasks):
      if tasks == 1 {
        String(localized: "\(member.start) is gone and did not finish its task.")
      } else {
        String(localized: "\(member.start) is gone and did not finish its \(tasks) tasks.")
      }
    case .memberGoneWithQuestion(let member, let asker):
      String(localized: "\(member.start) is gone, and \(asker.name) waits for an answer from it.")
    case .taskInterrupted(let member):
      String(localized: "The task of \(member.name) was interrupted, and nobody works on it.")
    default: String(localized: "The lead is gone, and its work is not finished.")
    }
  }

  private var waitingText: String {
    switch self {
    // The usual cause is a draft that somebody forgot.
    case .held(let member, let messages):
      (messages == 1
        ? String(localized: "1 message for \(member.name) waits.")
        : String(localized: "\(messages) messages for \(member.name) wait.")) + " "
        + String(localized: "If its input field has text, send or delete that text.")
    case .answer(let asker, .person): String(localized: "\(asker.start) asked a question and waits for your answer.")
    case .answer(let asker, let receiver):
      String(localized: "\(asker.start) asked a question and waits for the answer of \(receiver.name).")
    case .returnLimit(let party):
      String(localized: "A task was returned too many times. \(party.start) must decide what to do with it.")
    case .decision(let holder, let giver, .failed):
      String(localized: "\(holder.start) could not do its task. \(giver.start) must return or cancel it.")
    case .decision(let holder, let giver, .succeeded):
      String(localized: "\(holder.start) sent its result. \(giver.start) must accept or return it.")
    case .child(let party, let mission):
      String(localized: "\(party.start) waits for the result of \(mission.name).")
    case .result(let party):
      String(localized: "\(party.start) stopped and did not send its result. The Mission waits for it.")
    case .resultDecision(let party, .failed):
      String(localized: "The lead could not do the work. \(party.start) must return or cancel it.")
    case .resultDecision(let party, .succeeded):
      String(localized: "The lead sent the result. \(party.start) must accept or return it.")
    case .noTask(.person): String(localized: "The lead has no task. Type your request into its pane.")
    case .noTask(let party): String(localized: "The lead has no task. It waits for work from \(party.name).")
    default: ""
    }
  }

  private static func text(_ kind: NeedsYouItem.Kind) -> String {
    switch kind {
    case .question(.judgment): String(localized: "A question waits for your answer.")
    case .question(.approval): String(localized: "The lead asks for your approval.")
    case .question(.returnLimit):
      String(localized: "A task was returned too many times. You must decide what to do with it.")
    case .result(.succeeded): String(localized: "The lead sent the result. You must accept or return it.")
    case .result(.failed): String(localized: "The lead could not do the work. You must return or cancel it.")
    }
  }

  private static func more(_ count: Int) -> String {
    switch count {
    case 0: ""
    case 1: " " + String(localized: "1 more item waits for you.")
    default: " " + String(localized: "\(count) more items wait for you.")
    }
  }

  private static func progress(_ accepted: Int, of tasks: Int) -> String {
    tasks == 1
      ? String(localized: "\(accepted) of 1 task is accepted.")
      : String(localized: "\(accepted) of \(tasks) tasks are accepted.")
  }

  private static func list(_ parties: [MissionSummary.Party]) -> String {
    let names = parties.map(\.name).formatted(.list(type: .and))
    return parties.first.map { $0.start + names.dropFirst($0.name.count) } ?? names
  }
}
