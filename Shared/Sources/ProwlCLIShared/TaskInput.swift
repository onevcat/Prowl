import Foundation

public struct TaskInput: Codable, Sendable {
  public enum Action: String, Codable, Sendable {
    case read, done, fail
  }

  public let action: Action
  public let id: String
  public let assignment: Int?
  public let summary: String?

  public init(action: Action, id: String, assignment: Int? = nil, summary: String? = nil) {
    self.action = action
    self.id = id
    self.assignment = assignment
    self.summary = summary
  }

  public var validationErrorMessage: String? {
    guard !id.isEmpty, !id.contains("\0") else { return "A task ID is required." }
    if action == .read {
      return assignment == nil && summary == nil ? nil : "Read takes only a task ID."
    }
    guard let assignment, assignment > 0, let summary else {
      return "Supply a positive --assignment and a --summary."
    }
    return DispatchCompleteInput(dispatchID: nil, outcome: action == .done ? .succeeded : .failed, summary: summary)
      .validationErrorMessage
  }
}

public struct TaskReadPayload: Codable, Sendable {
  public let id: String
  public let assignment: Int
  public let giver: String
  public let target: TabTarget
  public let prompt: String
  public let state: DispatchRecordState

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
