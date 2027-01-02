import Foundation

public struct TaskInput: Codable, Sendable {
  public enum Action: String, Codable, Sendable {
    case read, done, fail, accept, `return`, cancel, move, gate
  }

  public let action: Action
  public let id: String
  public let assignment: Int?
  public let summary: String?
  public let submission: Int?
  public let reason: String?
  public let destination: String?
  public enum GateAction: String, Codable, Sendable { case retry, cancel }
  public let gate: GateAction?
  public let attempt: Int?
  /// The lead of a Mission passes on the decision that the person typed in its pane.
  public let fromPerson: Bool?

  public init(
    action: Action, id: String, assignment: Int? = nil, summary: String? = nil, submission: Int? = nil,
    reason: String? = nil, destination: String? = nil, gate: GateAction? = nil, attempt: Int? = nil,
    fromPerson: Bool? = nil
  ) {
    self.action = action
    self.id = id
    self.assignment = assignment
    self.summary = summary
    self.submission = submission
    self.reason = reason
    self.destination = destination
    self.gate = gate
    self.attempt = attempt
    self.fromPerson = fromPerson
  }

  public static func isPane(_ value: String) -> Bool {
    if UUID(uuidString: value) != nil { return true }
    let normalized = value.lowercased()
    guard normalized.hasPrefix("p") else { return false }
    let digits = normalized.dropFirst()
    return !digits.isEmpty
      && digits.allSatisfy { $0.isASCII && $0.isNumber }
      && Int(digits).map({ $0 > 0 }) == true
  }

  /// A seat or a member of a Mission, such as `dev` or `dev-1`. A name that is also a pane handle means the pane.
  public static func isMember(_ value: String) -> Bool {
    !isPane(value) && value.wholeMatch(of: /[a-z][a-z0-9-]*/) != nil
  }

  public var validationErrorMessage: String? {
    guard !id.isEmpty, !id.contains("\0") else { return "A task ID is required." }
    if action == .move {
      guard let destination, Self.isPane(destination) || Self.isMember(destination) else {
        return "Supply --to with a pane handle (pN), a pane UUID, or a seat or member of the Mission."
      }
    } else if destination != nil {
      return "Only move takes a destination."
    }
    if action != .gate, gate != nil { return "Only gate takes a gate action." }
    if fromPerson == true, action != .accept, action != .return {
      return "Only accept and return take --from-person."
    }
    if let attempt {
      guard [.gate, .accept, .return, .move, .cancel].contains(action), attempt > 0, submission != nil else {
        return "Supply a positive --attempt with --submission only for a gated decision."
      }
    }
    switch action {
    case .gate:
      guard gate != nil, (attempt ?? 0) > 0, (assignment ?? 0) > 0, (submission ?? 0) > 0,
        summary == nil, reason == nil
      else { return "Supply --retry or --cancel and positive --assignment, --submission and --attempt." }
      return nil
    case .read:
      return assignment == nil && summary == nil && submission == nil && reason == nil
        ? nil : "Read takes only a task ID."
    case .done, .fail:
      guard let assignment, assignment > 0, let summary, submission == nil, reason == nil else {
        return "Supply a positive --assignment and a --summary."
      }
      return DispatchCompleteInput(dispatchID: nil, outcome: action == .done ? .succeeded : .failed, summary: summary)
        .validationErrorMessage
    case .accept, .return, .cancel, .move:
      guard let assignment, assignment > 0, summary == nil else { return "Supply a positive --assignment." }
      guard submission.map({ $0 > 0 }) ?? (action == .cancel || action == .move) else {
        return "Supply a positive --submission."
      }
      if action == .accept, reason != nil, attempt == nil { return "Supply --attempt when accepting with a reason." }
      if action == .return || (action == .accept && reason != nil) {
        guard let reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          reason.utf8.count <= 32768, !reason.contains("\0")
        else { return "Supply a reason of up to 32768 bytes." }
      } else if reason != nil {
        return "Only accept and return take a reason."
      }
      return nil
    }
  }
}

public struct TaskFacts: Codable, Equatable, Sendable {
  public let head: String?
  /// Files with changes that have no commit, also untracked ones, in the whole checkout.
  public let changedFiles: Int?
  /// The committed work of the Mission. Only the result of a brief has these two.
  public var sinceStart: TaskCommitRange?
  public var sinceLastResult: TaskCommitRange?
  /// The members of the Mission that worked at the submission, without the holder. Nil outside a Mission.
  public var working: [String]?
  /// What was open when the lead forced its report.
  public var openWork: [MissionOpenWorkItem]?
  enum CodingKeys: String, CodingKey {
    case head, working
    case changedFiles = "changed_files"
    case openWork = "open_work"
    case sinceStart = "since_start"
    case sinceLastResult = "since_last_result"
  }
  public init(head: String? = nil, changedFiles: Int? = nil) {
    self.head = head
    self.changedFiles = changedFiles
  }
}

public enum TaskDecision: String, Codable, Sendable {
  case accepted, cancelled
  /// The linked pull request settled the result without a human decision.
  case merged
}

/// An open task that the calling pane holds.
public struct HeldTask: Codable, Equatable, Sendable {
  public let id: String
  /// Nil for a dispatch without task metadata.
  public let assignment: Int?
  /// True for the brief of a Mission, which only `mission report` submits.
  public let brief: Bool?

  public init(id: String, assignment: Int?, brief: Bool? = nil) {
    self.id = id
    self.assignment = assignment
    self.brief = brief
  }
}

public struct TaskReadPayload: Codable, Sendable {
  public enum Viewer: String, Codable, Sendable {
    case giver, holder
  }

  public var viewer: Viewer?
  public var awaitingDecision: Bool?
  public var gate: TaskGatePayload?
  public let id: String
  public let assignment: Int
  public let giver: String
  /// The agent in `giver`. Absent when the person gave the task.
  public var giverAgent: AgentIdentity?
  /// The agent that holds the task. `target` is its pane at the assignment.
  public var holderAgent: AgentIdentity?
  public let target: TabTarget
  public let prompt: String
  public let state: DispatchRecordState
  public var submission: Int?
  public var summary: String?
  public var outcome: DispatchCompletionOutcome?
  public var facts: TaskFacts?
  public var decision: TaskDecision?
  public var reason: String?
  public var replayed: Bool?
  public var serves: String?
  /// The task that this one serves, when the giver accepted this one and still has to answer that one.
  public var stillHeld: HeldTask?
  /// The Mission of the task. `brief` is true for the task that the parent gave to its lead.
  public var mission: String?
  public var brief: Bool?
  public var status: MessageDeliveryStatus?
  public var queueReason: DeliveryQueueReason?
  /// The return limit is reached, so this question asks the party above. The task did not change.
  public var question: QuestionReceipt?

  enum CodingKeys: String, CodingKey {
    case id, assignment, giver, target, prompt, state, submission, summary, outcome, facts, question
    case decision, reason, replayed, serves, status, viewer, mission, brief, gate
    case awaitingDecision = "awaiting_decision"
    case queueReason = "queue_reason"
    case stillHeld = "still_held"
    case giverAgent = "giver_agent"
    case holderAgent = "holder_agent"
  }

  public init(
    id: String, assignment: Int, giver: String, target: TabTarget, prompt: String, state: DispatchRecordState
  ) {
    self.id = id
    self.assignment = assignment
    self.giver = giver
    self.target = target
    self.prompt = prompt
    self.state = state
  }
}

/// The newest gate of this submission. Older attempts remain in the Mission record.
public struct TaskGatePayload: Codable, Sendable, Equatable {
  public enum State: String, Codable, Sendable {
    case queued, running, completed, refused, failed, cancelled, interrupted
    case missing = "not_saved"
  }

  public let workflow: String
  public let attempt: Int
  public let state: State
  public let run: UUID?
  public var attention: String?
  public var detail: String?
  public var review: TaskGateReview?
  public var acceptance: TaskGateReview.Decision?

  public init(workflow: String, attempt: Int, state: State, run: UUID?) {
    self.workflow = workflow
    self.attempt = attempt
    self.state = state
    self.run = run
  }

  public var isOpen: Bool { state == .queued || state == .running }

  public var description: String {
    if let review {
      return "\(review.headline(at: acceptance?.facts ?? review.end)). Gate \(workflow), attempt \(attempt)."
        + (run.map { " Run \($0.uuidString)." } ?? "")
        + "\n" + review.report(acceptance: acceptance)
    }
    if let attention { return "Gate \(workflow), attempt \(attempt) needs attention. \(attention)" }
    let explanation: String? =
      switch state {
      case .cancelled: "The gate was cancelled before it returned a verdict."
      case .interrupted: "Prowl stopped before the gate finished."
      case .missing: "The saved workflow result could not be read."
      case .failed: detail ?? "The workflow stopped with an error."
      default: detail
      }
    let outcome =
      isOpen || state == .completed
      ? state.rawValue
      : "no verdict: " + state.rawValue.replacingOccurrences(of: "_", with: " ")
    return "Gate \(workflow), attempt \(attempt): \(outcome)." + (run.map { " Run \($0.uuidString)." } ?? "")
      + (explanation.map { " " + $0 } ?? "")
      + (acceptance.map { "\n" + $0.description } ?? "")
  }
}
