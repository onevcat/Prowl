import Foundation

/// A question can remain open after its inbox item has been read.
public struct QuestionReceipt: Codable, Sendable, Equatable {
  public enum State: String, Codable, Sendable {
    case open
    case answered
    case withdrawn
    case noAnswer = "no_answer"
  }

  public let id: String
  public let state: State

  public let parentID: String?
  public let sentAsMessage: Bool?

  enum CodingKeys: String, CodingKey {
    case id, state
    case parentID = "parent_id"
    case sentAsMessage = "sent_as_message"
  }

  public init(id: String, state: State, parentID: String? = nil, sentAsMessage: Bool? = nil) {
    self.sentAsMessage = sentAsMessage
    self.parentID = parentID
    self.id = id
    self.state = state
  }
}

public enum InboxInput: Codable, Sendable, Equatable {
  case list
  case read(String)
}

/// A list entry never includes a message body.
public struct InboxItem: Codable, Sendable, Equatable {
  public enum Kind: String, Codable, Sendable {
    case message
    case question
    case reply
    case withdrawal
    case reminder
    case noAnswer = "no_answer"
    /// To the party above: the holder of the task ended its turns and did not act.
    case noAction = "no_action"
    case submission
    case accepted
    case moved
    /// A member of a Mission is gone, and it still held tasks of the recipient.
    case memberGone = "member_gone"
    /// A member waits for the person to answer a permission request.
    case memberBlocked = "member_blocked"
    /// The last session of a member could not continue after a quit, so it works on in a new one.
    case memberNewSession = "member_new_session"
    /// The Mission got new work after its result, so the result needs no decision. A new one follows.
    case resultVoid = "result_void"
    /// From the lead of a Mission to its parent. It needs no action.
    case progress
    /// To the parent agent: the person closed the Mission in the app.
    case missionClosed = "mission_closed"
    /// To the new parent agent: the person gave it a Mission whose parent is gone.
    case missionAdopted = "mission_adopted"
    /// To the former parent agent: the person gave its Mission to a different agent.
    case missionReassigned = "mission_reassigned"
    /// Prowl paused a child Mission. Only the person can resume it.
    case missionPaused = "mission_paused"
  }

  public enum State: String, Codable, Sendable {
    case queued
    case delivered
    case read
  }

  public struct TaskVersion: Codable, Sendable, Equatable {
    public let id: String
    public let assignment: Int
    public let submission: Int?

    public init(id: String, assignment: Int, submission: Int?) {
      self.id = id
      self.assignment = assignment
      self.submission = submission
    }
  }

  public let id: String
  public let kind: Kind
  public let sender: String
  public let senderAgentID: String?
  /// The agent in `senderAgentID`. Only an output has it.
  public var senderAgent: AgentIdentity?
  public let wake: Bool
  public let task: TaskVersion?
  /// The submission that has no decision, when a `noAction` notice is about one. `task` is then
  /// the task that it serves.
  public var undecided: TaskVersion?
  /// The submission or the notice about a member is no longer current.
  public var historical: Bool?
  public var question: QuestionReceipt?
  /// The Mission whose lead sent this report or passed this question on.
  public var missionID: String?
  public var questionKind: MissionQuestionKind?
  public var state: State

  public init(
    id: String, kind: Kind, sender: String, senderAgentID: String? = nil, wake: Bool, task: TaskVersion? = nil
  ) {
    self.id = id
    self.kind = kind
    self.sender = sender
    self.senderAgentID = senderAgentID
    self.wake = wake
    self.task = task
    self.state = .queued
  }

  enum CodingKeys: String, CodingKey {
    case id, kind, sender, wake, task, undecided, state, question, historical
    case senderAgentID = "sender_agent_id"
    case senderAgent = "sender_agent"
    case missionID = "mission"
    case questionKind = "question_kind"
  }
}

public struct InboxListPayload: Codable, Sendable, Equatable {
  public let items: [InboxItem]

  public init(items: [InboxItem]) {
    self.items = items
  }
}

public struct InboxReadPayload: Codable, Sendable, Equatable {
  public let item: InboxItem
  public let body: String

  public init(item: InboxItem, body: String) {
    self.item = item
    self.body = body
  }
}
