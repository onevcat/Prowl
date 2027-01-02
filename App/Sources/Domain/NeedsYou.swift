import Foundation
import ProwlCLIShared

/// Something that only the person can settle. It is not stored: it is there while the question or the result is open.
nonisolated struct NeedsYouItem: Equatable, Identifiable, Sendable {
  enum Kind: Equatable, Sendable {
    case question(MissionQuestionKind)
    /// The result of a Mission that the person started. `id` is the task.
    case result(DispatchCompletionOutcome)
    /// A Mission of the person has no lead and no result. `id` is the Mission, and `event` is the loss of the lead.
    case leadGone(event: Int, [MissionRecovery])
    /// The workflow of a gate waits for the person. `isPrompt`: a prompt in the pane of a role is the reason.
    case gate(String, isPrompt: Bool)
    /// Prowl paused the Mission, because its agents woke each other without progress.
    case paused
  }

  let id: String
  let kind: Kind
  let time: Date
  let missionID: String?
  /// The agent that made the item. The person can open its pane.
  let agentID: String?
  /// The version that an answer must name.
  let task: InboxItem.TaskVersion?
  let text: String
  var missionName: String?
  /// The row of the coordinator that asked. The item is then in no Mission, and `missionName` names it.
  var coordinatorID: String?
  /// The outcome of the submission that waits for a decision. Nil when a text is the answer.
  var outcome: DispatchCompletionOutcome?
  /// The gate attempt of the submission. An answer must name it too. Nil when the submission has no gate.
  var attempt: Int?
  /// The pane that needs the person. Nil when it is the pane of `agentID`.
  var surfaceID: UUID?
  /// A result whose reminder had its time. It stays open, and it calls the person no more.
  var isQuiet = false

  /// A new submission of the same task is a new item for the person, and so are a new gate attempt and a new loss of
  /// the lead. A resume that fails again is not a new loss, so it shows its failure in the same item.
  var version: String {
    if case .leadGone(let event, _) = kind { return "\(id).\(event)" }
    if let attempt { return "\(id).gate-\(attempt)" }
    guard case .result = kind, let task else { return id }
    return "\(id).\(task.assignment).\(task.submission ?? 0)"
  }

  /// The pane that needs the person, or the one of the agent when that pane is closed.
  @MainActor func pane(at pane: (UUID) -> AgentPane?, ofAgent agentPane: (String) -> AgentPane?) -> AgentPane? {
    surfaceID.flatMap(pane) ?? agentID.flatMap(agentPane)
  }

  var takesText: Bool {
    switch kind {
    case .question, .result: true
    case .leadGone, .gate, .paused: false
    }
  }

  /// The person settles it in a pane, not in the list.
  var isInPane: Bool { if case .gate = kind { true } else { false } }

  /// The answers, with the usual one last.
  var answers: [NeedsYouAnswer] {
    switch kind {
    case .leadGone(_, let recoveries): recoveries.map(NeedsYouAnswer.recover)
    case .question(.judgment): [.reply]
    case .question(.approval): [.decline, .approve]
    case .question(.returnLimit): outcome == .succeeded ? [.cancel, .return, .accept] : [.cancel, .return]
    case .result(.succeeded): [.return, .accept]
    // Nobody can accept a failed result, so the person needs a way to end the work.
    case .result(.failed): [.cancel, .return]
    case .gate: []
    case .paused: [.continueMission]
    }
  }
}

/// How long Prowl reminded the person of one version of a result (docs-ai 103.050).
nonisolated struct ResultReminder: Codable, Equatable, Sendable {
  static let limit: TimeInterval = 24 * 60 * 60
  /// The version of the item.
  let version: String
  var shown: TimeInterval
}

nonisolated enum NeedsYouAnswer: Equatable, Hashable, Sendable {
  case reply, approve, decline
  case accept, `return`, cancel
  case recover(MissionRecovery)
  case continueMission

  /// A reply is only its text, and an agent cannot act on a return without a reason.
  var needsText: Bool { self == .reply || self == .return }
}

/// What the app sends for an answer.
nonisolated enum NeedsYouDecision: Equatable, Sendable {
  /// Why the person decides about a task. The giver can ask again about the same version for a different reason, so
  /// the version does not identify the question.
  enum Subject: Equatable, Sendable {
    case result
    case question(String)
  }

  case text(question: String, String)
  case task(TaskInput.Action, InboxItem.TaskVersion, attempt: Int?, Subject, reason: String?)
  /// `event` is the loss of the lead that the person saw.
  case recover(mission: String, event: Int, MissionRecovery)
  case continueMission(String, pause: String)

  init?(_ answer: NeedsYouAnswer, to item: NeedsYouItem, text: String) {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard item.answers.contains(answer), !answer.needsText || !text.isEmpty else { return nil }
    func words(_ start: String) -> Self { .text(question: item.id, text.isEmpty ? start : start + "\n" + text) }
    func decide(_ action: TaskInput.Action) -> Self? {
      let subject: Subject = if case .result = item.kind { .result } else { .question(item.id) }
      let acceptsGate = action == .accept && item.attempt != nil
      let reason = (action == .return || acceptsGate) && !text.isEmpty ? text : nil
      return item.task.map { .task(action, $0, attempt: item.attempt, subject, reason: reason) }
    }
    let decision: Self? =
      switch answer {
      case .reply: .text(question: item.id, text)
      case .approve: words("Approved.")
      case .decline: words("Not approved.")
      case .accept: decide(.accept)
      case .return: decide(.return)
      case .cancel: decide(.cancel)
      case .recover(let recovery):
        if case .leadGone(let event, _) = item.kind { .recover(mission: item.id, event: event, recovery) } else { nil }
      case .continueMission: item.missionID.map { .continueMission($0, pause: item.id) }
      }
    guard let decision else { return nil }
    self = decision
  }
}

/// Why an answer of the person changed nothing.
nonisolated enum NeedsYouFailure: Error, Equatable, Sendable {
  /// The item ended, or it has a new version.
  case changed
  case openWork([String])
  case holderGone
  case gateReason(TaskGateReview.Verdict?)
  case queueFull
  /// The text breaks a limit of the command that sends it.
  case invalidText
  /// The lead did not come back. The command says why.
  case recovery(String)
  case other

  init(_ error: any Error) {
    self =
      switch error {
      case let failure as MissionReportFailure:
        if case .unsettled(let items) = failure { .openWork(items.map(\.text)) } else { .other }
      case TaskReviewFailure.holderGone: .holderGone
      case TaskReviewFailure.full: .queueFull
      case TaskReviewFailure.unverified(let review, let current):
        .gateReason(review?.covers(current) == true ? review?.verdict : nil)
      case is TaskReviewFailure, is QuestionFailure, AgentDispatchStoreError.notFound,
        AgentDispatchStoreError.sourceMismatch:
        .changed
      default: .other
      }
  }

  var message: String {
    switch self {
    case .changed: String(localized: "This item changed. Read it again before you answer.")
    case .openWork(let items):
      String(localized: "The Mission still has open work: \(items.formatted(.list(type: .and))).")
    case .holderGone: String(localized: "The agent that did this work is gone, so it cannot continue.")
    case .gateReason(.notClean):
      String(localized: "The gate found issues. Explain why you want to accept this version.")
    case .gateReason(.decision):
      String(localized: "The gate needs your decision. Explain why you want to accept this version.")
    case .gateReason:
      String(localized: "Prowl could not verify that the gate reviewed this version. Enter a reason to accept it.")
    case .queueFull: String(localized: "Too many messages wait for this agent. Try again later.")
    case .invalidText:
      String(localized: "Your text is too long, or it has control characters. Change it and try again.")
    case .recovery(let message): message
    case .other: String(localized: "Prowl could not save your answer. Try again.")
    }
  }
}

nonisolated struct AgentPane: Equatable, Sendable {
  let worktreeID: Worktree.ID
  let tabID: TerminalTabID
  let surfaceID: UUID
}

/// A Mission of the person stopped, and nothing waits for an answer. The person gets it one time.
nonisolated struct MissionNotice: Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    case noResult
  }

  let kind: Kind
  let missionName: String
  let agentID: String?
}

// MARK: - Text

nonisolated extension NeedsYouItem {
  var title: String {
    let name = missionName ?? String(localized: "An agent")
    return switch kind {
    case .question(.judgment): String(localized: "\(name) has a question")
    case .question(.approval): String(localized: "\(name) needs your approval")
    case .question(.returnLimit): String(localized: "\(name) needs your decision about a task")
    case .result(.succeeded): String(localized: "\(name) has a result")
    case .result(.failed): String(localized: "\(name) could not do its work")
    case .leadGone: String(localized: "The lead of \(name) is gone")
    case .gate(let workflow, _): String(localized: "\(name): the gate \(workflow) needs your attention")
    case .paused: String(localized: "Prowl paused \(name)")
    }
  }

  /// For a draft or an answer about the version before this one.
  var renewal: String {
    let change =
      if let attempt {
        String(localized: "The gate ran again, and this is the result of attempt \(attempt).")
      } else if let number = task?.submission {
        String(localized: "The work was submitted again, and this is result \(number).")
      } else {
        String(localized: "This item changed.")
      }
    return change + " " + String(localized: "Nothing was sent. Read it again before you answer.")
  }

  var lostAnswer: String {
    guard coordinatorID != nil else {
      return String(localized: "This item ended or changed before your answer. Nothing was sent.")
    }
    // Such a question can still be open, because it only goes away with the pane.
    return String(localized: "This question ended, or the pane of its coordinator closed. Nothing was sent.") + " "
      + String(localized: "If only the pane closed, the question comes back when you resume the coordinator.")
  }

  var notification: (title: String, body: String) { (title, String(text.prefix(300))) }
}

nonisolated extension MissionNotice {
  var notification: (title: String, body: String) {
    switch kind {
    case .noResult:
      (
        String(localized: "\(missionName) stopped without a result"),
        String(localized: "The lead ended its turn, and its work is still open. Look at its pane.")
      )
    }
  }
}
