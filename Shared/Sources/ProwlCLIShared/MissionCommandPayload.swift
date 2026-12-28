import Foundation

/// The experiment switch of Missions (docs-ai 103 B1a).
public enum MissionSwitch {
  public static let name = "PROWL_MISSIONS"
}

public enum MissionInput: Codable, Sendable, Equatable {
  /// Each Mission that is not closed, or the one with this ID in any state.
  case status(id: String?)
  case log(MissionLogInput)
}

public struct MissionLogInput: Codable, Sendable, Equatable {
  public let id: String
  public let after: Int
  public let limit: Int

  public init(id: String, after: Int = 0, limit: Int = EventsExportInput.defaultLimit) {
    self.id = id
    self.after = after
    self.limit = limit
  }

  public var isValid: Bool { EventsExportInput(after: after, limit: limit).isValid }
}

public enum MissionState: String, Codable, Sendable, CaseIterable {
  /// Registered. Its lead has no pane yet.
  case starting
  case running
  /// Prowl quit while the Mission ran.
  case interrupted
  /// The parent accepted the result. The Mission still uses its worktree.
  case completed
  case closed
}

public enum MissionMemberState: String, Codable, Sendable {
  case starting
  case live
  /// Its pane closed or its agent ended.
  case gone
}

public struct MissionStatusWorktree: Codable, Sendable, Equatable {
  public let id: String
  public let path: String
  public let root: String
  /// The branch at the start of the Mission.
  public let branch: String

  public init(id: String, path: String, root: String, branch: String) {
    self.id = id
    self.path = path
    self.root = root
    self.branch = branch
  }
}

public struct MissionStatusParent: Codable, Sendable, Equatable {
  public enum Kind: String, Codable, Sendable {
    case person
    case agent
  }

  public let kind: Kind
  /// Absent when the parent is the person.
  public let agentID: String?

  public init(agentID: String?) {
    kind = agentID == nil ? .person : .agent
    self.agentID = agentID
  }

  enum CodingKeys: String, CodingKey {
    case kind
    case agentID = "agent_id"
  }
}

public struct MissionStatusSeat: Codable, Sendable, Equatable {
  public let name: String
  public let profileID: String

  public init(name: String, profileID: String) {
    self.name = name
    self.profileID = profileID
  }

  enum CodingKeys: String, CodingKey {
    case name
    case profileID = "profile_id"
  }
}

public struct MissionStatusMember: Codable, Sendable, Equatable {
  public let name: String
  public let seat: String
  public let lead: Bool
  public let state: MissionMemberState
  /// Absent until the agent started for the first time.
  public let agentID: String?
  /// Absent while the member is not live.
  public let paneID: String?

  public init(name: String, seat: String, lead: Bool, state: MissionMemberState, agentID: String?, paneID: String?) {
    self.name = name
    self.seat = seat
    self.lead = lead
    self.state = state
    self.agentID = agentID
    self.paneID = paneID
  }

  enum CodingKeys: String, CodingKey {
    case name, seat, lead, state
    case agentID = "agent_id"
    case paneID = "pane_id"
  }
}

/// A Mission never contains the text of a task or a message.
public struct MissionStatus: Codable, Sendable, Equatable {
  public let id: String
  public let name: String
  public let state: MissionState
  public let created: String
  public let worktree: MissionStatusWorktree
  public let parent: MissionStatusParent
  public let seats: [MissionStatusSeat]
  public let members: [MissionStatusMember]

  public init(
    id: String, name: String, state: MissionState, created: String, worktree: MissionStatusWorktree,
    parent: MissionStatusParent,
    seats: [MissionStatusSeat], members: [MissionStatusMember]
  ) {
    self.id = id
    self.name = name
    self.state = state
    self.created = created
    self.worktree = worktree
    self.parent = parent
    self.seats = seats
    self.members = members
  }
}

public struct MissionStatusPayload: Codable, Sendable, Equatable {
  public let missions: [MissionStatus]

  public init(missions: [MissionStatus]) {
    self.missions = missions
  }
}

public struct MissionLogEvent: Codable, Sendable, Equatable {
  public let sequence: Int
  public let time: String
  public let actor: String
  public let kind: String
  /// The member that the event is about. Absent for an event of the Mission.
  public let member: String?

  public init(sequence: Int, time: String, actor: String, kind: String, member: String?) {
    self.sequence = sequence
    self.time = time
    self.actor = actor
    self.kind = kind
    self.member = member
  }
}

public struct MissionLogPayload: Codable, Sendable, Equatable {
  public let id: String
  public let events: [MissionLogEvent]
  /// The `after` of the next page. Absent on the last page.
  public let next: Int?

  public init(id: String, events: [MissionLogEvent], next: Int?) {
    self.id = id
    self.events = events
    self.next = next
  }
}
