import Foundation
import ProwlCLIShared

/// What a Mission needs now: one state and one line. Each surface shows this one and computes no other
/// (docs-ai 103.036).
nonisolated struct MissionSummary: Equatable, Sendable {
  let state: MissionSummaryState
  let reason: Reason
  let mergeCloseReason: String?
  private let pause: MissionStatusPause?
  private let ownPause: String?
  /// Only for a completed Mission.
  var isSeen: Bool?
  /// The Mission has no other problem than a pause that the person made.
  private(set) var isOnlyPausedByPerson = false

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

  indirect enum Reason: Equatable, Sendable {
    // Needs you
    case gateAttention(String)
    case question(String, from: Party, isGone: Bool = false)
    case approval(String, from: Party, isGone: Bool = false)
    case prompt([Party])
    case rolePrompt(MissionFacts.Role)
    case several(Reason, others: Int)
    // Problem
    case interrupted
    /// A reopen that did not bring the lead back.
    case leadNotStarted
    /// The lead started again and left before the end of the resume.
    case leadLeftResume
    /// With the usual way to continue.
    case leadGone(MissionRecovery)
    case leadGoneWithNoTask(MissionRecovery)
    case memberGone(Party, tasks: Int)
    case memberGoneWithQuestion(Party, asker: Party)
    case taskInterrupted(Party)
    case runtimeError(Party)
    case roleError(MissionFacts.Role)
    case unseen(Party)
    case unseenRole(MissionFacts.Role)
    // Running
    case gatePending(String)
    case gateMemberGone(String, String)
    case starting([Party])
    case working([Party], accepted: Int, tasks: Int)
    case background([Party])
    // Waiting
    case pausedMember(Party)
    case held(Party, messages: Int)
    case answer(asker: Party, receiver: Party)
    case returnLimit(MissionFacts.ReturnedTask, receiver: Party)
    /// `wasAsked`: the question about one more return ended with no decision.
    case decision(holder: Party, giver: Party, MissionFacts.Result, wasAsked: Bool = false)
    case unread(Party)
    case child(Party, mission: Party)
    case pausedChild(Party, mission: Party, cause: MissionStatusPause.Individual)
    case result(Party)
    /// The agent of a workflow role stopped, and the member that started the workflow waits for it.
    case role(MissionFacts.Role, startedBy: Party)
    /// `blocker` is the open work that stops the accept.
    case resultDecision(Party, MissionFacts.Result, blocker: Reason? = nil)
    /// Only as a blocker: a different member asked.
    case unanswered(Party)
    case noTask(Party)
    /// The parent agent cannot give the next brief.
    case noTaskAndParentGone
    // Completed
    case accepted
  }

  /// The question or the request for an approval that the reason names.
  var questionID: String? {
    switch reason {
    case .question(let id, _, _), .approval(let id, _, _), .several(.question(let id, _, _), _),
      .several(.approval(let id, _, _), _):
      id
    default: nil
    }
  }

  /// Nil for a closed Mission: nothing of it can change.
  init?(_ facts: MissionFacts) {
    guard facts.state != .closed else { return nil }
    (pause, ownPause) = (facts.pause, facts.ownPause)
    mergeCloseReason = facts.mergeCloseReason
    if let reason = facts.needsYou {
      (state, self.reason) = (.needsYou, reason)
    } else if facts.state == .completed {
      (state, self.reason, isSeen) = (.completed, .accepted, facts.isSeen)
    } else if let reason = facts.problem {
      (state, self.reason) = (.problem, reason)
    } else if let reason = facts.running {
      (state, self.reason) = (pause == nil ? .running : .problem, reason)
    } else {
      (state, self.reason) = (pause == nil ? .waiting : .problem, facts.waiting)
    }
    let isOnlyPaused = state == .problem && facts.problem == nil
    isOnlyPausedByPerson = isOnlyPaused && pause?.individual != .automatic
  }
}

/// A Mission at one moment, from the store and from the live panes.
nonisolated struct MissionFacts: Equatable, Sendable {
  typealias Party = MissionSummary.Party

  struct Member: Equatable, Sendable {
    var agentID: String?
    let party: Party
    var state = MissionMemberState.live
    var activity = MemberActivity()

    fileprivate var isUnseen: Bool { state == .live && activity.launch == .unseen }
  }

  /// A result with no decision.
  enum Result: Equatable, Sendable {
    case acceptable
    /// Prowl refuses the accept while the Mission has open work.
    case blocked
    /// Its giver can only return or cancel it.
    case failed
  }

  enum TaskState: Equatable, Sendable {
    case open
    /// Its holder lost it with its pane.
    case interrupted
    case submitted(Result)
    case accepted
  }

  /// The brief, a task of a member, or the brief of a child Mission.
  struct Task: Equatable, Sendable {
    var id = ""
    var isBrief = false
    let holder: Party
    var giver = Party.lead
    var state = TaskState.open
    /// The question about one more return of this result ended with no decision.
    var wasAsked = false
    var childPause: MissionStatusPause.Individual?
    /// The workflow that checks this result now. Its giver gets the result at the end of the workflow.
    var gate: String?

    fileprivate var isOfChildMission: Bool { if case .mission = holder { true } else { false } }
    fileprivate var result: Result? { if case .submitted(let result) = state { result } else { nil } }
  }

  /// The agent of a workflow role. Two runs of a Mission can have a role with the same name, so only the pane tells
  /// which one it is.
  struct Role: Equatable, Sendable {
    let name: String
    /// Nil while its pane is not there yet.
    var surfaceID: UUID?
  }

  /// A role of an open workflow run in which nobody works.
  struct StoppedRole: Equatable, Sendable {
    let role: Role
    let startedBy: Party
  }

  struct ReturnedTask: Equatable, Sendable {
    let id: String
    let holder: Party
  }

  /// An open question that a member asked, passed on, or got. The receiver is the party that must answer now.
  struct Question: Equatable, Sendable {
    let asker: Party
    let receiver: Party
    /// Only for a question at the return limit.
    var returned: ReturnedTask?
  }

  /// Something that only the person can settle. It has no text of the question, because any caller can read the line.
  enum Item: Equatable, Sendable {
    case question(String, from: Party)
    case approval(String, from: Party)
    case returnLimit(ReturnedTask)
    /// The result of the brief.
    case result
  }

  enum Interruption: Equatable, Sendable {
    case quit
    /// A reopen or a resume that ended without the lead.
    case reopen, resume
  }

  var state = MissionState.running
  var parent = Party.person
  /// The parent is an agent with no session.
  var isParentGone = false
  var isSeen = false
  var pause: MissionStatusPause?
  /// What the pause of only this Mission says.
  var ownPause: String?
  var mergeCloseReason: String?
  /// Why an interrupted Mission is so.
  var interruption = Interruption.quit
  var members: [Member] = []
  /// Without the cancelled ones. A task of an earlier brief is here only while it is not finished.
  var tasks: [Task] = []
  var questions: [Question] = []
  /// The items of this Mission for the person, the oldest first.
  var items: [Item] = []
  var gateAttention: String?
  var gatePending: String?
  var gateMemberGone: String?
  /// The roles of open workflow runs whose agent Prowl did not see in time.
  var unseenRoles: [Role] = []
  /// The workflow roles whose agent shows a prompt.
  var blockedRoles: [Role] = []
  var failedRoles: [Role] = []
  var stoppedRoles: [StoppedRole] = []
  /// Prowl quit while the Mission ran, but its lead was gone before that.
  var wasLeadGone = false
  /// The lead did not start since the last quit, although somebody tried it.
  var didLeadFail = false
  /// What stops the result of this Mission, and its accept.
  var openWork: [MissionOpenWork] = []
}

nonisolated extension MissionFacts {
  typealias Reason = MissionSummary.Reason

  private var brief: Task? { tasks.last(where: \.isBrief) }
  /// The accept stays in force if the lead works again, but the idle interval does not.
  var isIdleAfterAccept: Bool {
    state == .completed && brief?.state == .accepted && pause == nil && running == nil && openWork.isEmpty
      && questions.isEmpty && items.isEmpty && !members.contains { $0.activity.isBlocked }
  }

  private var parts: [Task] { tasks.filter { !$0.isBrief && !$0.isOfChildMission } }

  private func parties(where condition: (MemberActivity) -> Bool) -> [Party] {
    members.filter { $0.state == .live && condition($0.activity) }.map(\.party)
  }

  /// A pane is there before Prowl sees its agent, and an agent with a task before its first turn. An agent with no task
  /// can rest from the start.
  func isStarting(_ member: Member) -> Bool {
    guard member.state == .live else { return member.state == .starting }
    return switch member.activity.launch {
    case .opening: true
    case .ready: pause == nil && tasks.contains { $0.holder == member.party && $0.state == .open }
    case .unseen, nil: false
    }
  }

  /// What a member that ended its turn waits for. Nil when the next step is its own, or when it has nothing to do.
  func wait(of party: Party) -> Reason? {
    if let question = questions.first(where: { $0.asker == party }) {
      return question.returned.map { .returnLimit($0, receiver: question.receiver) }
        ?? .answer(asker: party, receiver: question.receiver)
    }
    // A pause holds the result of a child Mission, and a gate the one of a member. Its giver has nothing to decide.
    let mine = tasks.filter { !$0.isBrief && $0.giver == party }
    let held = mine.first { $0.childPause != nil } ?? mine.first { $0.gate != nil }
    let given = mine.filter { $0.childPause == nil && $0.gate == nil }
    guard !given.contains(where: { $0.result == .acceptable || $0.result == .failed }) else { return nil }
    if let task = given.first(where: { $0.state == .open && !isGone($0.holder) }) {
      return .child(party, mission: task.holder)
    }
    if let held { return missing(held) }
    // The roles of a gate are background work of the member, so the gate comes first.
    if let task = tasks.first(where: { $0.holder == party && $0.gate != nil }) { return missing(task) }
    if members.first(where: { $0.party == party })?.activity.hasBackgroundWork == true { return .background([party]) }
    guard let task = tasks.first(where: { $0.holder == party && $0.result != nil }) else { return nil }
    return task.result.map { task.isBrief ? resultDecision(of: parent, $0) : missing(task) }
  }

  /// The agent that started this Mission waits for its result, until something here needs that agent.
  var isParentWaiting: Bool {
    parent == .parent && brief?.state == .open && !questions.contains { $0.receiver == .parent }
  }

  /// The agent that started this Mission has the next step: an answer, or the decision about the result.
  var needsParent: Bool {
    parent == .parent && (brief?.result != nil || questions.contains { $0.receiver == .parent })
  }

  /// Nil when no work stops the accept of a result.
  var resultBlocker: Reason? { brief?.result == .blocked ? openWork.first.map(blocker) : nil }

  private var acceptedCount: Int { parts.count { $0.state == .accepted } }

  fileprivate var needsYou: Reason? {
    if let gateAttention { return .gateAttention(gateAttention) }
    // The person cannot accept a result with open work yet, and other items can end now.
    let isBlocked = brief?.result == .blocked
    guard let item = items.first(where: { $0 != .result || !isBlocked }) ?? items.first else {
      let blocked = parties(where: \.isBlocked)
      return blocked.isEmpty ? blockedRoles.first.map(Reason.rolePrompt) : .prompt(blocked)
    }
    let reason: Reason =
      switch item {
      case .question(let id, let asker): .question(id, from: asker, isGone: isGone(asker))
      case .approval(let id, let asker): .approval(id, from: asker, isGone: isGone(asker))
      case .returnLimit(let task): .returnLimit(task, receiver: .person)
      case .result: resultDecision(of: .person, brief?.result ?? .acceptable)
      }
    return items.count == 1 ? reason : .several(reason, others: items.count - 1)
  }

  private func resultDecision(of party: Party, _ result: Result) -> Reason {
    .resultDecision(party, result, blocker: resultBlocker)
  }

  private func blocker(_ work: MissionOpenWork) -> Reason {
    func party(_ agentID: String) -> Party { members.first { $0.agentID == agentID }?.party ?? .other }
    switch work {
    case .task(let id, _, _): return tasks.first { $0.id == id }.map(missing) ?? .result(.other)
    case .question(_, let receiver): return .unanswered(party(receiver))
    case .unread(_, let agentID): return .unread(party(agentID))
    case .working(let agentID): return .working([party(agentID)], accepted: acceptedCount, tasks: parts.count)
    case .background(let agentID): return .background([party(agentID)])
    }
  }

  /// Why this task is not accepted.
  private func missing(_ task: Task) -> Reason {
    if let pause = task.childPause { return .pausedChild(task.giver, mission: task.holder, cause: pause) }
    if let gate = task.gate { return .gatePending(gate) }
    if let result = task.result {
      return .decision(holder: task.holder, giver: task.giver, result, wasAsked: task.wasAsked)
    }
    if task.isOfChildMission { return .child(task.giver, mission: task.holder) }
    if let gone = gone(task.holder) { return gone }
    if task.state == .interrupted { return .taskInterrupted(task.holder) }
    let member = members.first { $0.party == task.holder }
    if let member, member.isUnseen { return .unseen(member.party) }
    if let member, isStarting(member) { return .starting([task.holder]) }
    if member?.activity.isWorking == true {
      return .working([task.holder], accepted: acceptedCount, tasks: parts.count)
    }
    return member?.activity.hasBackgroundWork == true ? .background([task.holder]) : stopped(task.holder)
  }

  private func stopped(_ party: Party) -> Reason {
    stoppedRoles.first { $0.startedBy == party }.map { .role($0.role, startedBy: party) } ?? .result(party)
  }

  private func isGone(_ party: Party) -> Bool { members.contains { $0.party == party && $0.state == .gone } }

  private func gone(_ party: Party) -> Reason? {
    guard isGone(party) else { return nil }
    let open = parts.count { $0.holder == party && [.open, .interrupted].contains($0.state) }
    return open > 0 ? .memberGone(party, tasks: open) : nil
  }

  fileprivate var problem: Reason? {
    if state == .interrupted {
      // A reopen or a resume still starts the lead.
      if members.contains(where: { $0.party == .lead && $0.state == .starting }) { return nil }
      switch interruption {
      case .reopen: return .leadNotStarted
      case .resume: return .leadLeftResume
      case .quit: if !wasLeadGone || brief?.result != nil { return .interrupted }
      }
    }
    let gone = members.filter { $0.state == .gone }.map(\.party)
    // The party above can still accept a result that is there.
    if gone.contains(.lead), brief?.result == nil {
      let recovery = recoveries.last ?? .resumeLead
      return brief == nil || brief?.state == .accepted ? .leadGoneWithNoTask(recovery) : .leadGone(recovery)
    }
    if let gateMemberGone, let gatePending { return .gateMemberGone(gateMemberGone, gatePending) }
    for party in gone {
      if let reason = self.gone(party) { return reason }
      if let question = questions.first(where: { $0.receiver == party }) {
        return .memberGoneWithQuestion(party, asker: question.asker)
      }
    }
    if let role = failedRoles.first { return .roleError(role) }
    if let party = parties(where: \.failed).first { return .runtimeError(party) }
    if let member = members.first(where: \.isUnseen) { return .unseen(member.party) }
    if let role = unseenRoles.first { return .unseenRole(role) }
    // A member that starts again continues its task.
    let starting = members.filter(isStarting).map(\.party)
    let interrupted = tasks.first {
      !$0.isOfChildMission && $0.state == .interrupted && !starting.contains($0.holder)
    }
    return interrupted.map { .taskInterrupted($0.holder) }
  }

  fileprivate var running: Reason? {
    if let gatePending { return .gatePending(gatePending) }
    let working = parties(where: \.isWorking)
    if !working.isEmpty {
      return .working(working, accepted: acceptedCount, tasks: parts.count)
    }
    let starting = members.filter(isStarting).map(\.party)
    if !starting.isEmpty { return .starting(starting) }
    let background = parties(where: \.hasBackgroundWork)
    return background.isEmpty ? nil : .background(background)
  }

  /// Nobody works. The first cause is the one that stops the others: a member that waits for an answer cannot send
  /// its result, and the lead cannot send its own before that.
  fileprivate var waiting: Reason {
    // A queued report from a paused child does not mean the parent has a draft.
    if let task = tasks.first(where: { $0.childPause != nil }) { return missing(task) }
    if pause != nil,
      let member = members.first(where: { member in
        member.state == .live
          && (member.activity.heldMessages > 0
            || member.activity.launch == .ready && tasks.contains { $0.holder == member.party && $0.state == .open })
      })
    {
      return .pausedMember(member.party)
    }
    if let member = members.first(where: { $0.state == .live && $0.activity.heldMessages > 0 }) {
      return .held(member.party, messages: member.activity.heldMessages)
    }
    if let question = questions.first {
      return question.returned.map { .returnLimit($0, receiver: question.receiver) }
        ?? .answer(asker: question.asker, receiver: question.receiver)
    }
    if let task = tasks.first(where: { !$0.isBrief && $0.result != nil }) { return missing(task) }
    let unread = openWork.first { if case .unread = $0 { true } else { false } }
    if let unread { return blocker(unread) }
    if let task = parts.first(where: { $0.state == .open }) { return stopped(task.holder) }
    if let task = tasks.first(where: \.isOfChildMission) { return .child(task.giver, mission: task.holder) }
    switch brief?.state {
    case .submitted(let result): return resultDecision(of: parent, result)
    case .open, .interrupted: return stopped(.lead)
    case .accepted, nil: return isParentGone ? .noTaskAndParentGone : .noTask(parent)
    }
  }
}

nonisolated extension MissionSummary {
  /// What the person must look at. Nil while a Mission needs nobody.
  enum Attention: Equatable, Sendable {
    case needsYou
    case problem
    /// The Mission is completed, and the person did not see that.
    case completed
  }

  var attention: Attention? {
    switch state {
    case .needsYou: .needsYou
    case .problem: .problem
    case .completed: isSeen == false ? .completed : nil
    case .running, .waiting: nil
    }
  }
}

// MARK: - Text

nonisolated extension MissionSummary.Attention {
  var label: String {
    switch self {
    case .needsYou: String(localized: "Needs you")
    case .problem: String(localized: "Problem")
    case .completed: String(localized: "Completed")
    }
  }
}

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
  var text: String { (pause.map { $0.reason + " " } ?? "") + reason.text }

  /// The Missions page itself says that all Missions are paused, and it has the buttons that end a pause.
  var pageText: String { [ownPause, reason.text].compactMap(\.self).joined(separator: " ") }
}

nonisolated extension MissionSummary.Reason {
  var text: String {
    switch self {
    case .question(_, let asker, let isGone):
      String(localized: "\(asker.start) asks you a question. Read it in Needs You.")
        + (isGone ? Self.gone(asker) : "")
    case .approval(_, let asker, let isGone):
      String(localized: "\(asker.start) asks for your approval. Read it in Needs You.")
        + (isGone ? Self.gone(asker) : "")
    case .several(let reason, let others): reason.text + Self.more(others)
    case .prompt(let members):
      if members.count == 1 {
        String(localized: "\(members[0].start) shows a prompt in its pane and waits for your answer.")
      } else {
        String(localized: "\(Self.list(members)) show prompts in their panes and wait for your answers.")
      }
    case .interrupted, .leadNotStarted, .leadLeftResume, .leadGone, .leadGoneWithNoTask, .memberGone,
      .memberGoneWithQuestion, .taskInterrupted, .unseen, .unseenRole:
      problemText
    case .rolePrompt(let role):
      String(
        localized: "The agent of the workflow role “\(role.name)” shows a prompt in its pane and waits for your answer."
      )
    case .roleError(let role):
      String(localized: "The workflow role “\(role.name)” stopped with an error. Check its pane before you try again.")
    case .runtimeError(let member):
      String(localized: "\(member.start) stopped with an error. Check its pane before you try again.")
    case .gateAttention(let workflow): String(localized: "The gate \(workflow) needs your attention.")
    case .gateMemberGone(let member, let workflow):
      String(
        localized:
          "Gate \(workflow) waits for \(member). Resume the member with prowl mission assign \(member) --resume.")
    case .gatePending(let workflow): String(localized: "Waiting for the gate \(workflow).")
    case .starting(let members):
      if members.count == 1 {
        String(localized: "\(members[0].start) is starting.")
      } else {
        String(localized: "\(Self.list(members)) are starting.")
      }
    case .working(let members, let accepted, let tasks):
      (members.count == 1
        ? String(localized: "\(members[0].start) is working.")
        : String(localized: "\(Self.list(members)) are working."))
        + (tasks == 0 ? "" : " " + String(localized: "\(accepted) of \(tasks) tasks accepted."))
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
    case .interrupted:
      String(localized: "Prowl quit while the Mission ran.") + " " + Self.resume(.resumeMission)
    case .leadNotStarted:
      String(localized: "The Mission opened again, but its lead did not start.") + " " + Self.resume(.resumeLead)
    case .leadLeftResume:
      String(localized: "The lead started again, but its pane closed or its agent ended.") + " "
        + Self.resume(.resumeMission)
    case .leadGoneWithNoTask(let recovery): String(localized: "The lead is gone.") + " " + Self.resume(recovery)
    case .leadGone(let recovery):
      String(localized: "The lead is gone, and its work is not finished.") + " " + Self.resume(recovery)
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
    case .unseen(let member):
      String(localized: "Prowl has not detected the agent of \(member.name). Check its pane.")
    case .unseenRole(let role):
      String(localized: "Prowl has not detected the agent of the workflow role “\(role.name)”. Check its pane.")
    default: ""
    }
  }

  private static func resume(_ recovery: MissionRecovery) -> String {
    recovery == .resumeMission
      ? String(localized: "Resume the Mission to continue.") : String(localized: "Resume the lead to continue.")
  }

  private var waitingText: String {
    switch self {
    case .pausedMember(let member): String(localized: "\(member.start) waits for the pause to end.")
    // The usual cause is a draft that somebody forgot.
    case .held(let member, let messages):
      (messages == 1
        ? String(localized: "1 message for \(member.name) waits.")
        : String(localized: "\(messages) messages for \(member.name) wait.")) + " "
        + String(localized: "If its input field has text, send or delete that text.")
    case .answer(let asker, .person):
      String(localized: "\(asker.start) asked a question and waits for your answer.")
    case .answer(let asker, let receiver):
      String(localized: "\(asker.start) asked a question and waits for the answer of \(receiver.name).")
    case .returnLimit(let task, let receiver):
      String(localized: "The task \(task.id) of \(task.holder.name) was returned too many times.") + " "
        + String(localized: "\(receiver.start) must decide what to do with it.")
    case .decision(let holder, let giver, let result, wasAsked: true):
      Self.decision(holder: holder, giver: giver, result).text + " "
        + String(localized: "Its question about one more return got no decision.")
    case .decision(let holder, let giver, .failed, _):
      String(localized: "\(holder.start) could not do its task. \(giver.start) must return or cancel it.")
    case .decision(let holder, let giver, .blocked, _):
      String(localized: "\(holder.start) sent its result, but \(giver.name) cannot accept it yet.") + " "
        + String(localized: "That Mission has open work.")
    case .unread(let member): String(localized: "\(member.start) did not read a message.")
    case .unanswered(let member):
      String(localized: "\(member.start) did not answer a question of another member.")
    case .decision(let holder, let giver, .acceptable, _):
      String(localized: "\(holder.start) sent its result. \(giver.start) must accept or return it.")
    case .pausedChild(let party, let mission, .automatic):
      String(localized: "\(party.start) waits for \(mission.name), which Prowl paused automatically.")
    case .pausedChild(let party, let mission, .person):
      String(localized: "\(party.start) waits for \(mission.name), which you paused.")
    case .child(let party, let mission):
      String(localized: "\(party.start) waits for the result of \(mission.name).")
    case .result(let party):
      String(localized: "\(party.start) stopped and did not send its result. The Mission waits for it.")
    case .role(let role, let starter):
      String(
        localized: """
          The agent of the workflow role “\(role.name)” stopped, and \(starter.name) waits for its workflow. \
          Check its pane.
          """)
    case .resultDecision(let party, .failed, _):
      String(localized: "The lead could not do the work. \(party.start) must return or cancel it.")
    case .resultDecision(let party, .blocked, let blocker):
      String(localized: "The lead sent the result, but \(party.name) cannot accept it yet.") + " "
        + (blocker?.text ?? String(localized: "The Mission has open work."))
    case .resultDecision(let party, .acceptable, _):
      String(localized: "The lead sent the result. \(party.start) must accept or return it.")
    case .noTask(.person): String(localized: "The lead has no task. Type your request into its pane.")
    case .noTaskAndParentGone:
      String(localized: "The lead has no task, and the agent that started this Mission is gone.") + " "
        + String(localized: "Type your request into the pane of the lead.")
    case .noTask(let party): String(localized: "The lead has no task. It waits for work from \(party.name).")
    default: ""
    }
  }

  private static func gone(_ asker: MissionSummary.Party) -> String {
    " " + String(localized: "\(asker.start) is gone, and gets your answer when it is back.")
  }

  private static func more(_ count: Int) -> String {
    switch count {
    case 0: ""
    case 1: " " + String(localized: "1 more item waits for you.")
    default: " " + String(localized: "\(count) more items wait for you.")
    }
  }

  private static func list(_ parties: [MissionSummary.Party]) -> String {
    let names = parties.map(\.name).formatted(.list(type: .and))
    return parties.first.map { $0.start + names.dropFirst($0.name.count) } ?? names
  }
}
