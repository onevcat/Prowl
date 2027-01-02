import Foundation

/// The agent that a different field refers to, with the same fields in each output. An absent field is not known.
public struct AgentIdentity: Codable, Sendable, Equatable {
  /// The ID of the agent record. It stays the same when the agent resumes in a new pane.
  public let agentID: String?
  /// The pane where the agent is now. Absent while it has none. In the log of a Mission, the pane at the event.
  public let paneID: String?
  /// As `prowl agents` shows it.
  public let name: String?

  public init(agentID: String? = nil, paneID: String? = nil, name: String? = nil) {
    self.agentID = agentID
    self.paneID = paneID
    self.name = name
  }

  enum CodingKeys: String, CodingKey {
    case name
    case agentID = "agent_id"
    case paneID = "pane_id"
  }
}
