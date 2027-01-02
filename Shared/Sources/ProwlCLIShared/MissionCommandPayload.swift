import Foundation

/// The experiment switch of Missions (docs-ai 103 B1a).
public enum MissionSwitch {
  public static let name = "PROWL_MISSIONS"
}

public enum MissionState: String, Codable, Sendable, CaseIterable {
  /// Registered. Its lead has no pane yet.
  case starting
  case running
  /// Prowl quit while the Mission ran, or the lead did not start at a reopen.
  case interrupted
  /// The parent accepted the result. The Mission still uses its worktree.
  case completed
  case closed
}

public enum MissionMemberState: String, Codable, Sendable {
  case starting
  case live
  /// Its pane is open, but Prowl has not confirmed its session there. It gets no task yet.
  case unconfirmed
  /// Its pane closed or its agent ended.
  case gone
  /// The lead ended its work. The lead can bring it back.
  case dismissed
}

public struct MissionStatusWorktree: Codable, Sendable, Equatable {
  public let id: String
  public let path: String
  public let root: String
  /// The branch at the start of the Mission.
  public let branch: String
  /// HEAD before the lead started. Nil for a Mission from before Prowl recorded it.
  public let startCommit: String?

  enum CodingKeys: String, CodingKey {
    case id, path, root, branch
    case startCommit = "start_commit"
  }

  public init(id: String, path: String, root: String, branch: String, startCommit: String? = nil) {
    self.id = id
    self.path = path
    self.root = root
    self.branch = branch
    self.startCommit = startCommit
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
  /// The pane where the agent is now. Absent while it has none.
  public let paneID: String?
  /// As `prowl agents` shows it. Absent when Prowl does not know it.
  public let name: String?
  /// True when the agent has no session now, so a result or a question waits for it. Absent when it is there.
  public let gone: Bool?

  public init(agentID: String?, paneID: String? = nil, name: String? = nil, isGone: Bool = false) {
    kind = agentID == nil ? .person : .agent
    self.agentID = agentID
    self.paneID = paneID
    self.name = name
    gone = isGone ? true : nil
  }

  enum CodingKeys: String, CodingKey {
    case kind, name, gone
    case agentID = "agent_id"
    case paneID = "pane_id"
  }

  public var identity: AgentIdentity { .init(agentID: agentID, paneID: paneID, name: name) }
}

public struct MissionStatusSeat: Codable, Sendable, Equatable {
  public let name: String
  public let profileID: String

  public let gate: String?

  public init(name: String, profileID: String, gate: String? = nil) {
    self.gate = gate
    self.name = name
    self.profileID = profileID
  }

  enum CodingKeys: String, CodingKey {
    case name, gate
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
  /// Absent while the member has no open pane.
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
  /// True for an interrupted task whose holder starts again now and continues it. Otherwise absent.
  public let resuming: Bool?
  public let assignment: Int
  public let submission: Int?
  public let decision: TaskDecision?
  public let gate: TaskGatePayload?
  public var acceptance: TaskGateReview.Decision?

  public init(
    id: String, brief: Bool, member: String?, state: DispatchRecordState, isResuming: Bool = false, assignment: Int,
    submission: Int?, decision: TaskDecision?, gate: TaskGatePayload? = nil, acceptance: TaskGateReview.Decision? = nil
  ) {
    self.id = id
    self.brief = brief
    self.member = member
    self.state = state
    self.resuming = isResuming ? true : nil
    self.assignment = assignment
    self.submission = submission
    self.decision = decision
    self.gate = gate
    self.acceptance = acceptance
  }
}

public struct MissionStatusProgress: Codable, Sendable, Equatable {
  public let time: String
  public let text: String

  public init(time: String, text: String) {
    self.time = time
    self.text = text
  }
}

/// A pane that a workflow run of a member opened. It counts for the limit of live panes until it closes or its
/// agent ends. Ordinary runs can leave panes open. Gates close their own role panes when they end.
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

/// A pause is independent of the lifecycle. Both the global and individual holds can apply.
public struct MissionStatusPause: Codable, Sendable, Equatable {
  public enum Individual: String, Codable, Sendable {
    case person
    case automatic
  }

  public let all: Bool
  public let individual: Individual?
  public let waitingReports: Int
  public let waitingInbox: Int?
  public let reason: String

  public init(all: Bool, individual: Individual?, waitingReports: Int, waitingInbox: Int? = nil, reason: String) {
    self.all = all
    self.individual = individual
    self.waitingReports = waitingReports
    self.waitingInbox = waitingInbox
    self.reason = reason
  }

  enum CodingKeys: String, CodingKey {
    case all, individual, reason
    case waitingReports = "waiting_reports"
    case waitingInbox = "waiting_inbox"
  }
}

/// The one state that all surfaces show for a Mission that is not closed, the most urgent first.
public enum MissionSummaryState: String, Codable, Sendable, CaseIterable {
  /// The person must answer, decide, or act in a pane.
  case needsYou = "needs_you"
  /// The Mission cannot continue by itself.
  case problem
  case running
  /// Nobody works, and the work is not finished.
  case waiting
  case completed
}

public struct MissionStatusSummary: Codable, Sendable, Equatable {
  public let state: MissionSummaryState
  /// One line for a reader. Its words can change.
  public let reason: String
  /// Only for `completed`: the person saw the end.
  public let seen: Bool?

  public let mergeCloseReason: String?

  enum CodingKeys: String, CodingKey {
    case state, reason, seen
    case mergeCloseReason = "merge_close_reason"
  }

  public init(state: MissionSummaryState, reason: String, seen: Bool? = nil, mergeCloseReason: String? = nil) {
    self.mergeCloseReason = mergeCloseReason
    self.state = state
    self.reason = reason
    self.seen = seen
  }
}

/// Something that only the person can settle, in the app.
public struct MissionStatusNeed: Codable, Sendable, Equatable {
  public enum Kind: String, Codable, Sendable {
    case judgment, approval, result
    case returnLimit = "return_limit"
  }

  public let kind: Kind
  /// The ID of the question, or of the brief for a result.
  public let id: String
  /// The member that asks. Absent when the parent passed the question on.
  public let member: String?
  public let task: String?
  public let time: String

  public init(kind: Kind, id: String, member: String?, task: String?, time: String) {
    self.kind = kind
    self.id = id
    self.member = member
    self.task = task
    self.time = time
  }
}

/// It contains no text of a task or a message, only the last progress report of the lead.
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
  public let progress: MissionStatusProgress?
  public let workflowPanes: [MissionStatusWorkflowPane]
  /// Absent for a closed Mission.
  public let summary: MissionStatusSummary?
  /// The open questions and results that wait for the person, the oldest first.
  public let needsYou: [MissionStatusNeed]
  public let pause: MissionStatusPause?

  public init(
    id: String, name: String, state: MissionState, created: String, worktree: MissionStatusWorktree,
    parent: MissionStatusParent,
    seats: [MissionStatusSeat], members: [MissionStatusMember],
    tasks: [MissionStatusTask] = [], progress: MissionStatusProgress? = nil,
    workflowPanes: [MissionStatusWorkflowPane] = [], summary: MissionStatusSummary? = nil,
    needsYou: [MissionStatusNeed] = [], pause: MissionStatusPause? = nil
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
    self.progress = progress
    self.workflowPanes = workflowPanes
    self.summary = summary
    self.needsYou = needsYou
    self.pause = pause
  }

  enum CodingKeys: String, CodingKey {
    case id, name, state, created, worktree, parent, seats, members, tasks, progress, summary, pause
    case workflowPanes = "workflow_panes"
    case needsYou = "needs_you"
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
  /// The agent in `actor`. Its pane is the one at the event. Absent when the actor is not an agent.
  public let actorAgent: AgentIdentity?
  public let kind: String
  /// The member that the event is about, or the holder of the task. Absent for an event of the Mission.
  public let member: String?
  /// Present for an event of a task.
  public let task: String?

  public init(
    sequence: Int, time: String, actor: String, actorAgent: AgentIdentity? = nil, kind: String, member: String?,
    task: String? = nil
  ) {
    self.sequence = sequence
    self.time = time
    self.actor = actor
    self.actorAgent = actorAgent
    self.kind = kind
    self.member = member
    self.task = task
  }

  enum CodingKeys: String, CodingKey {
    case sequence, time, actor, kind, member, task
    case actorAgent = "actor_agent"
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
  public enum Session: String, Codable, Sendable {
    case new, resumed
  }

  /// The task of this command.
  public struct Task: Sendable, Equatable {
    public let id: String
    public let status: MessageDeliveryStatus
    public let queueReason: DeliveryQueueReason?

    public init(id: String, status: MessageDeliveryStatus, queueReason: DeliveryQueueReason? = nil) {
      self.id = id
      self.status = status
      self.queueReason = queueReason
    }
  }

  public let mission: String
  public let member: String
  /// True when this command added the member.
  public let started: Bool
  /// What the command did to the session of a member that existed before.
  public let session: Session?
  public let target: TabTarget
  /// Nil without a new task. Then `assignment` and `status` are nil too.
  public let task: String?
  public let assignment: Int?
  public let status: MessageDeliveryStatus?
  public let queueReason: DeliveryQueueReason?
  /// The open tasks that the member takes to its session.
  public let continued: [String]
  public let warnings: [MissionWarning]

  public init(
    mission: String, member: String, started: Bool = false, session: Session? = nil, target: TabTarget,
    task: Task?, continued: [String] = [], warnings: [MissionWarning] = []
  ) {
    self.mission = mission
    self.member = member
    self.started = started
    self.session = session
    self.target = target
    self.task = task?.id
    assignment = task == nil ? nil : 1
    status = task?.status
    queueReason = task?.queueReason
    self.continued = continued
    self.warnings = warnings
  }

  enum CodingKeys: String, CodingKey {
    case mission, member, started, session, target, task, assignment, status, continued, warnings
    case queueReason = "queue_reason"
  }
}

/// One reason why the result of a Mission cannot be sent or accepted, or why a member cannot be dismissed.
public struct MissionOpenWorkItem: Codable, Sendable, Equatable {
  public enum Kind: String, Codable, Sendable {
    /// A task that a member gave has no decision.
    case task
    case gate
    /// A member did not answer a question of a different member.
    case question
    /// A member did not read an item that needs an action.
    case unread
    case working
    /// A member has a background job.
    case background
    /// Only for a close, as the next two: a child Mission is not closed.
    case child
    /// A workflow run did not end.
    case workflow
    /// The close confirmation protects the pane.
    case pane
  }

  public let kind: Kind
  /// The member that must act, or whose pane it is. Absent for a task, and when no member must act.
  public let member: String?
  /// The ID of the task, the question, the inbox item, the Mission, the run or the pane.
  public let id: String?
  public let assignment: Int?
  public let submission: Int?

  /// Only for a pane.
  public let reasons: [WorktreeProtectedPane.Reason]?

  public init(
    kind: Kind, member: String? = nil, id: String? = nil, assignment: Int? = nil, submission: Int? = nil,
    reasons: [WorktreeProtectedPane.Reason]? = nil
  ) {
    self.reasons = reasons
    self.kind = kind
    self.member = member
    self.id = id
    self.assignment = assignment
    self.submission = submission
  }

  public var text: String {
    let owner = self.member
    let (member, id) = (owner ?? "a member", id ?? "")
    return switch kind {
    case .gate: "the gate of task \(id) has not ended"
    case .task: submission.map { "submission \($0) of task \(id) has no decision" } ?? "task \(id) has no result"
    case .question: owner == nil ? "the question \(id) has no answer" : "\(member) did not answer the question \(id)"
    case .unread: "\(member) did not read the item \(id)"
    case .working: "\(member) works"
    case .background: "\(member) has a background job"
    case .child: "the child Mission \(id) is not closed"
    case .workflow: "the workflow run \(id) did not end"
    case .pane:
      "the pane \(id)" + (owner.map { " of \($0)" } ?? "")
        + " is protected (\((reasons ?? []).map(\.rawValue).joined(separator: ", ")))"
    }
  }
}

public struct MissionDismissPayload: Codable, Sendable, Equatable {
  public let mission: String
  public let member: String
  /// The tasks that `--force` cancelled.
  public let cancelled: [String]
  /// The questions to the member that ended with no answer.
  public let unanswered: [String]
  /// True when the member was dismissed before.
  public let replayed: Bool
  public let warnings: [MissionWarning]

  public init(
    mission: String, member: String, cancelled: [String] = [], unanswered: [String] = [], replayed: Bool = false,
    warnings: [MissionWarning] = []
  ) {
    self.mission = mission
    self.member = member
    self.cancelled = cancelled
    self.unanswered = unanswered
    self.replayed = replayed
    self.warnings = warnings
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
  /// Only for a forced report.
  public let openWork: [MissionOpenWorkItem]?
  /// The person decides about this result, and can do it in the pane of the lead.
  public let personDecides: Bool?

  enum CodingKeys: String, CodingKey {
    case mission, kind, task, assignment, submission, outcome, replayed
    case openWork = "open_work"
    case personDecides = "person_decides"
  }

  public init(
    mission: String, kind: MissionReportInput.Kind, task: String, assignment: Int, submission: Int,
    outcome: DispatchCompletionOutcome, replayed: Bool, openWork: [MissionOpenWorkItem]? = nil,
    personDecides: Bool? = nil
  ) {
    self.openWork = openWork
    self.personDecides = personDecides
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
  /// Nil for the card of a coordinator that has no Mission yet.
  public let mission: String?
  public let member: String
  public let text: String

  public init(mission: String?, member: String, text: String) {
    self.mission = mission
    self.member = member
    self.text = text
  }
}

public struct MissionClosePayload: Codable, Sendable, Equatable {
  public let mission: String
  /// The panes that this command closed.
  public let panes: [String]
  /// True when the Mission was closed before.
  public let replayed: Bool

  public init(mission: String, panes: [String], replayed: Bool) {
    self.mission = mission
    self.panes = panes
    self.replayed = replayed
  }
}

public struct MissionReopenPayload: Codable, Sendable, Equatable {
  /// A member that the command started. The lead is first.
  public struct Member: Codable, Sendable, Equatable {
    public let name: String
    /// Absent when the member did not start.
    public let target: TabTarget?
    /// Why Prowl did not confirm the session, and what to do. Absent when the member runs.
    public let problem: String?

    public init(name: String, target: TabTarget?, problem: String? = nil) {
      self.name = name
      self.target = target
      self.problem = problem
    }
  }

  public let mission: String
  public let members: [Member]
  public let warnings: [MissionWarning]
  public let pause: MissionStatusPause?

  public init(mission: String, members: [Member], warnings: [MissionWarning] = [], pause: MissionStatusPause? = nil) {
    self.mission = mission
    self.members = members
    self.warnings = warnings
    self.pause = pause
  }
}

/// The parent agent at the top of the tree, which is a member of no Mission.
public struct MissionResumeCoordinator: Codable, Sendable, Equatable {
  public let agentID: String
  /// As `prowl agents` shows it. Absent when Prowl does not know it.
  public let name: String?
  public let result: MissionResumePayload.Result
  /// The pane that the command opened or waited for.
  public let paneID: String?
  public let problem: String?

  public init(
    agentID: String, name: String? = nil, result: MissionResumePayload.Result, paneID: String? = nil,
    problem: String? = nil
  ) {
    self.agentID = agentID
    self.name = name
    self.result = result
    self.paneID = paneID
    self.problem = problem
  }

  enum CodingKeys: String, CodingKey {
    case name, result, problem
    case agentID = "agent_id"
    case paneID = "pane_id"
  }
}

public struct MissionResumePayload: Codable, Sendable, Equatable {
  public enum Result: String, Codable, Sendable {
    /// The native session continues.
    case resumed
    /// The last session cannot continue, and the member has open work.
    case newSession = "new_session"
    /// It ran before this command.
    case live
    /// It has a pane or gets one, but Prowl has not confirmed its session yet.
    case waiting
    /// The command did not try to start it.
    case gone
    case failed
  }

  public struct Member: Codable, Sendable, Equatable {
    public let name: String
    public let result: Result
    /// Only for a member that this command started or waited for.
    public let target: TabTarget?
    /// The open tasks that the member took to its session.
    public let continued: [String]
    /// Why the member does not run, and what to do.
    public let problem: String?

    public init(
      name: String, result: Result, target: TabTarget? = nil, continued: [String] = [], problem: String? = nil
    ) {
      self.name = name
      self.result = result
      self.target = target
      self.continued = continued
      self.problem = problem
    }
  }

  public struct Mission: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let state: MissionState
    public let parent: MissionStatusParent
    public let members: [Member]
    /// The current hold, after all the sessions of the tree started or failed.
    public let pause: MissionStatusPause?
    /// Why no member of this Mission started.
    public let problem: String?

    public init(
      id: String, name: String, state: MissionState, parent: MissionStatusParent, members: [Member],
      problem: String? = nil, pause: MissionStatusPause? = nil
    ) {
      self.id = id
      self.name = name
      self.state = state
      self.parent = parent
      self.members = members
      self.problem = problem
      self.pause = pause
    }
  }

  /// The Mission that the command named. The resume can start above it.
  public let mission: String
  /// Absent when it was not gone.
  public let coordinator: MissionResumeCoordinator?
  /// Each Mission is before those below it.
  public let missions: [Mission]
  public let warnings: [MissionWarning]

  public init(
    mission: String, coordinator: MissionResumeCoordinator?, missions: [Mission], warnings: [MissionWarning] = []
  ) {
    self.mission = mission
    self.coordinator = coordinator
    self.missions = missions
    self.warnings = warnings
  }
}

/// The answer to a `mission report` that is not a result.
public struct MissionMessagePayload: Codable, Sendable, Equatable {
  /// Where the person can answer.
  public enum PersonPlace: String, Codable, Sendable {
    case app
    /// In the app, or with text in the pane of the agent that asked.
    case pane
  }

  /// Absent for the question of a coordinator.
  public let mission: String?
  public let kind: MissionMessageInput.Kind
  /// Only for a question.
  public let question: QuestionReceipt?
  /// Only for a question to the person.
  public let personAnswersIn: PersonPlace?

  enum CodingKeys: String, CodingKey {
    case mission, kind, question
    case personAnswersIn = "person_answers_in"
  }

  public init(mission: String?, question: QuestionReceipt? = nil, personAnswersIn: PersonPlace? = nil) {
    self.mission = mission
    kind = question == nil ? .progress : .question
    self.question = question
    self.personAnswersIn = personAnswersIn
  }
}
