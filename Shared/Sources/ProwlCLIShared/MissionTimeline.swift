import Foundation

/// No selector lists accessible histories. An agent can have more than one history after a failed launch.
public struct MissionTimelineInput: Codable, Sendable, Equatable {
  public let coordinatorID: String?
  public let agentID: String?
  public let after: Int
  public let limit: Int

  public init(coordinatorID: String? = nil, agentID: String? = nil, after: Int = 0, limit: Int = 100) {
    self.coordinatorID = coordinatorID
    self.agentID = agentID
    self.after = after
    self.limit = limit
  }

  public var validationErrorMessage: String? {
    if coordinatorID != nil && agentID != nil { return "Use either --coordinator or --agent." }
    if let id = coordinatorID ?? agentID, id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return "Give a nonempty ID."
    }
    guard EventsExportInput(after: after, limit: limit).isValid else {
      return "--after must not be negative and --limit must be from 1 to 5000."
    }
    return nil
  }

  enum CodingKeys: String, CodingKey {
    case coordinatorID = "coordinator_id"
    case agentID = "agent_id"
    case after, limit
  }
}

public struct MissionTimelinePayload: Codable, Sendable, Equatable {
  public let coordinators: [Coordinator]?
  public let coordinatorID: String?
  public let events: [Event]?
  /// The sequence of the last entry on this page. Absent when the page is the last one.
  public let next: Int?
  public let missingOwnership: Int?

  public init(coordinators: [Coordinator], next: Int?, missingOwnership: Int? = nil) {
    self.coordinators = coordinators
    self.missingOwnership = missingOwnership
    self.next = next
    coordinatorID = nil
    events = nil
  }

  public init(coordinatorID: String, events: [Event], next: Int?) {
    self.coordinatorID = coordinatorID
    self.events = events
    self.next = next
    coordinators = nil
    missingOwnership = nil
  }

  enum CodingKeys: String, CodingKey {
    case coordinatorID = "coordinator_id"
    case coordinators, events, next
    case missingOwnership = "missing_ownership"
  }

  public struct Coordinator: Codable, Sendable, Equatable {
    public let coordinatorID: String
    public let sequence: Int
    public let time: String
    public let agent: AgentIdentity?
    public let lastEvent: String
    public let requestPreview: String

    public init(
      coordinatorID: String, sequence: Int, time: String, agent: AgentIdentity?, lastEvent: String,
      requestPreview: String
    ) {
      self.coordinatorID = coordinatorID
      self.sequence = sequence
      self.time = time
      self.agent = agent
      self.lastEvent = lastEvent
      self.requestPreview = requestPreview
    }
  }

  public struct Event: Codable, Sendable, Equatable {
    public let sequence: Int
    public let time: String
    public let kind: String
    public let actor: String
    public var actorAgent: AgentIdentity?
    /// The agent that acquired or lost a session or became the coordinator.
    public var agent: AgentIdentity?
    public var missionID: String?
    public var missionName: String?
    public var direction: String?
    public var otherAgent: AgentIdentity?
    public var taskID: String?
    public var submission: Int?
    public var outcome: String?
    public var questionID: String?
    public var replyID: String?
    public var text: String?
    public var reason: String?
    public var textUnavailable: Bool?
    public var missingRequest: Bool?
    public var missingFailure: Bool?
    public var missingBrief: Bool?
    public var noRequest: Bool?

    public init(sequence: Int, time: String, kind: String, actor: String) {
      self.sequence = sequence
      self.time = time
      self.kind = kind
      self.actor = actor
    }
  }
}

extension MissionTimelinePayload.Coordinator {
  enum CodingKeys: String, CodingKey {
    case coordinatorID = "coordinator_id"
    case lastEvent = "last_event"
    case requestPreview = "request_preview"
    case sequence, time, agent
  }
}

extension MissionTimelinePayload.Event {
  enum CodingKeys: String, CodingKey {
    case sequence, time, kind, actor, agent, direction, text, reason
    case actorAgent = "actor_agent"
    case missionID = "mission_id"
    case missionName = "mission_name"
    case otherAgent = "other_agent"
    case taskID = "task_id"
    case submission, outcome
    case questionID = "question_id"
    case replyID = "reply_id"
    case textUnavailable = "text_unavailable"
    case missingRequest = "missing_request"
    case missingFailure = "missing_failure"
    case missingBrief = "missing_brief"
    case noRequest = "no_request"
  }
}
