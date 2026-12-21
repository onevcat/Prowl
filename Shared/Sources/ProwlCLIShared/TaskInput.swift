import Foundation

public struct TaskInput: Codable, Sendable {
  public enum Action: String, Codable, Sendable {
    case read, done, fail, accept, `return`, cancel
  }

  public let action: Action
  public let id: String
  public let assignment: Int?
  public let summary: String?
  public let submission: Int?
  public let reason: String?

  public init(
    action: Action, id: String, assignment: Int? = nil, summary: String? = nil, submission: Int? = nil,
    reason: String? = nil
  ) {
    self.action = action
    self.id = id
    self.assignment = assignment
    self.summary = summary
    self.submission = submission
    self.reason = reason
  }

  public var validationErrorMessage: String? {
    guard !id.isEmpty, !id.contains("\0") else { return "A task ID is required." }
    switch action {
    case .read:
      return assignment == nil && summary == nil && submission == nil && reason == nil
        ? nil : "Read takes only a task ID."
    case .done, .fail:
      guard let assignment, assignment > 0, let summary, submission == nil, reason == nil else {
        return "Supply a positive --assignment and a --summary."
      }
      return DispatchCompleteInput(dispatchID: nil, outcome: action == .done ? .succeeded : .failed, summary: summary)
        .validationErrorMessage
    case .accept, .return, .cancel:
      guard let assignment, assignment > 0, summary == nil else { return "Supply a positive --assignment." }
      guard submission.map({ $0 > 0 }) ?? (action == .cancel) else { return "Supply a positive --submission." }
      if action == .return {
        guard let reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          reason.utf8.count <= 32768, !reason.contains("\0")
        else { return "Supply a reason of up to 32768 bytes." }
      } else if reason != nil {
        return "Only return takes a reason."
      }
      return nil
    }
  }
}

public struct TaskFacts: Codable, Equatable, Sendable {
  public let head: String?
  public let changedFiles: Int?
  enum CodingKeys: String, CodingKey {
    case head
    case changedFiles = "changed_files"
  }
  public init(head: String? = nil, changedFiles: Int? = nil) {
    self.head = head
    self.changedFiles = changedFiles
  }
}

public enum TaskDecision: String, Codable, Sendable {
  case accepted, cancelled
}

public struct TaskReadPayload: Codable, Sendable {
  public let id: String
  public let assignment: Int
  public let giver: String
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
