import Foundation

/// The experiment switch of Missions (docs-ai 103 B1a).
public enum MissionSwitch {
  public static let name = "PROWL_MISSIONS"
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

public struct MissionStatusTask: Codable, Sendable, Equatable {
  public let id: String
  /// True for the task that the parent gave to the lead.
  public let brief: Bool
  /// The holder. Absent when the holder is not a member.
  public let member: String?
  public let state: DispatchRecordState
  public let assignment: Int
  public let submission: Int?
  public let decision: TaskDecision?

  public init(
    id: String, brief: Bool, member: String?, state: DispatchRecordState, assignment: Int, submission: Int?,
    decision: TaskDecision?
  ) {
    self.id = id
    self.brief = brief
    self.member = member
    self.state = state
    self.assignment = assignment
    self.submission = submission
    self.decision = decision
  }
}

/// A pane that a workflow run of a member opened. It counts for the limit of live panes until it closes or its
/// agent ends, also after the end of the run.
public struct MissionStatusWorkflowPane: Codable, Sendable, Equatable {
  public let runID: String
  public let role: String
  /// The member that started the run.
  public let member: String?
  /// `starting` or `live`.
  public let state: MissionMemberState
  /// Absent while the pane starts.
  public let paneID: String?

  public init(runID: String, role: String, member: String?, state: MissionMemberState, paneID: String?) {
    self.runID = runID
    self.role = role
    self.member = member
    self.state = state
    self.paneID = paneID
  }

  enum CodingKeys: String, CodingKey {
    case role, member, state
    case runID = "run_id"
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
  /// The briefs and the tasks of the members, the oldest first.
  public let tasks: [MissionStatusTask]
  public let workflowPanes: [MissionStatusWorkflowPane]

  public init(
    id: String, name: String, state: MissionState, created: String, worktree: MissionStatusWorktree,
    parent: MissionStatusParent,
    seats: [MissionStatusSeat], members: [MissionStatusMember],
    tasks: [MissionStatusTask] = [], workflowPanes: [MissionStatusWorkflowPane] = []
  ) {
    self.id = id
    self.name = name
    self.state = state
    self.created = created
    self.worktree = worktree
    self.parent = parent
    self.seats = seats
    self.members = members
    self.tasks = tasks
    self.workflowPanes = workflowPanes
  }

  enum CodingKeys: String, CodingKey {
    case id, name, state, created, worktree, parent, seats, members, tasks
    case workflowPanes = "workflow_panes"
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
  /// The member that the event is about, or the holder of the task. Absent for an event of the Mission.
  public let member: String?
  /// Present for an event of a task.
  public let task: String?

  public init(sequence: Int, time: String, actor: String, kind: String, member: String?, task: String? = nil) {
    self.sequence = sequence
    self.time = time
    self.actor = actor
    self.kind = kind
    self.member = member
    self.task = task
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

public struct MissionWarning: Codable, Sendable, Equatable {
  public let code: String
  public let message: String

  public init(code: String, message: String) {
    self.code = code
    self.message = message
  }
}

public struct MissionStartPayload: Codable, Sendable, Equatable {
  public let mission: MissionStatus
  /// The first brief. Absent when the person started the Mission without one.
  public let brief: String?
  public let warnings: [MissionWarning]

  public init(mission: MissionStatus, brief: String?, warnings: [MissionWarning] = []) {
    self.mission = mission
    self.brief = brief
    self.warnings = warnings
  }
}

public struct MissionAssignPayload: Codable, Sendable, Equatable {
  public let mission: String
  public let member: String
  /// True when this task started the member.
  public let started: Bool
  public let target: TabTarget
  public let task: String
  public let assignment: Int
  public let status: MessageDeliveryStatus
  public let queueReason: DeliveryQueueReason?
  public let warnings: [MissionWarning]

  public init(
    mission: String, member: String, started: Bool, target: TabTarget, task: String, assignment: Int = 1,
    status: MessageDeliveryStatus, queueReason: DeliveryQueueReason? = nil, warnings: [MissionWarning] = []
  ) {
    self.mission = mission
    self.member = member
    self.started = started
    self.target = target
    self.task = task
    self.assignment = assignment
    self.status = status
    self.queueReason = queueReason
    self.warnings = warnings
  }

  enum CodingKeys: String, CodingKey {
    case mission, member, started, target, task, assignment, status, warnings
    case queueReason = "queue_reason"
  }
}

public struct MissionReportPayload: Codable, Sendable, Equatable {
  public let mission: String
  public let kind: MissionReportInput.Kind
  /// The brief that the result answers.
  public let task: String
  public let assignment: Int
  public let submission: Int
  public let outcome: DispatchCompletionOutcome
  public let replayed: Bool

  public init(
    mission: String, kind: MissionReportInput.Kind, task: String, assignment: Int, submission: Int,
    outcome: DispatchCompletionOutcome, replayed: Bool
  ) {
    self.mission = mission
    self.kind = kind
    self.task = task
    self.assignment = assignment
    self.submission = submission
    self.outcome = outcome
    self.replayed = replayed
  }
}

public struct MissionCardPayload: Codable, Sendable, Equatable {
  public let mission: String
  public let member: String
  public let text: String

  public init(mission: String, member: String, text: String) {
    self.mission = mission
    self.member = member
    self.text = text
  }
}
