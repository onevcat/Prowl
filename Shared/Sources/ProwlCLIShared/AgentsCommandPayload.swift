import Foundation

public struct AgentsCommandPayload: Codable, Equatable {
  public let count: Int
  public let agents: [AgentsCommandAgent]

  /// Stopped local processes have no addressable pane. Older apps omit this field.
  public let suspended: [AgentsSuspendedAgent]?

  public init(count: Int, agents: [AgentsCommandAgent], suspended: [AgentsSuspendedAgent]? = nil) {
    self.count = count
    self.agents = agents
    self.suspended = suspended
  }
}

public struct AgentTaskCounts: Codable, Equatable, Sendable {
  public let given: Int
  public let held: Int

  public init(given: Int = 0, held: Int = 0) {
    self.given = given
    self.held = held
  }
}

public struct AgentsSuspendedAgent: Codable, Equatable {
  public let agentID: String
  public let profile: AgentsGoneProfile
  public let runtime: String
  public let worktree: AgentsGoneWorktree
  public let pid: Int32
  public let tasks: AgentTaskCounts

  enum CodingKeys: String, CodingKey {
    case agentID = "agent_id"
    case profile, runtime, worktree, pid, tasks
  }

  public init(
    agentID: String, profile: AgentsGoneProfile, runtime: String, worktree: AgentsGoneWorktree,
    pid: Int32, tasks: AgentTaskCounts
  ) {
    self.agentID = agentID
    self.profile = profile
    self.runtime = runtime
    self.worktree = worktree
    self.pid = pid
    self.tasks = tasks
  }
}

public struct AgentsCommandAgent: Codable, Equatable {
  public let id: String
  public let type: String
  public let name: String
  public let status: AgentsCommandStatus
  public let rawState: String
  public let detectionReason: String?
  public let screenReason: String?
  public let lastChangedAt: String
  public let project: AgentsCommandProject
  public let worktree: AgentsCommandWorktree
  public let tab: AgentsCommandTab
  public let pane: AgentsCommandPane
  public let session: AgentsCommandSession?
  public let signals: AgentSignalsPayload?
  /// Set for an agent on a remote host (docs-ai 082).
  public let remote: AgentsCommandRemote?
  /// The durable record of an agent that Prowl started from a Profile (docs-ai 103 A6a);
  /// `null` when the pane has no record.
  public let agentID: String?

  enum CodingKeys: String, CodingKey {
    case id
    case type
    case name
    case status
    case rawState = "raw_state"
    case detectionReason = "detection_reason"
    case screenReason = "screen_reason"
    case lastChangedAt = "last_changed_at"
    case project
    case worktree
    case tab
    case pane
    case session
    case signals
    case remote
    case agentID = "agent_id"
  }

  public init(
    id: String,
    type: String,
    name: String,
    status: AgentsCommandStatus,
    rawState: String,
    detectionReason: String? = nil,
    screenReason: String? = nil,
    lastChangedAt: String,
    project: AgentsCommandProject,
    worktree: AgentsCommandWorktree,
    tab: AgentsCommandTab,
    pane: AgentsCommandPane,
    session: AgentsCommandSession? = nil,
    signals: AgentSignalsPayload? = nil,
    remote: AgentsCommandRemote? = nil,
    agentID: String? = nil
  ) {
    self.id = id
    self.type = type
    self.name = name
    self.status = status
    self.rawState = rawState
    self.detectionReason = detectionReason
    self.screenReason = screenReason
    self.lastChangedAt = lastChangedAt
    self.project = project
    self.worktree = worktree
    self.tab = tab
    self.pane = pane
    self.session = session
    self.signals = signals
    self.remote = remote
    self.agentID = agentID
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(type, forKey: .type)
    try container.encode(name, forKey: .name)
    try container.encode(status, forKey: .status)
    try container.encode(rawState, forKey: .rawState)
    try container.encodeIfPresent(detectionReason, forKey: .detectionReason)
    try container.encodeIfPresent(screenReason, forKey: .screenReason)
    try container.encode(lastChangedAt, forKey: .lastChangedAt)
    try container.encode(project, forKey: .project)
    try container.encode(worktree, forKey: .worktree)
    try container.encode(tab, forKey: .tab)
    try container.encode(pane, forKey: .pane)
    try container.encodeIfPresent(session, forKey: .session)
    try container.encodeIfPresent(signals, forKey: .signals)
    try container.encodeIfPresent(remote, forKey: .remote)
    // Always present: `null` says that the pane has no record.
    try container.encode(agentID, forKey: .agentID)
  }
}

/// `prowl agents --gone` (docs-ai 103 A6a): the records of the agents that are gone, newest first.
public struct AgentsGonePayload: Codable, Equatable {
  public let count: Int
  public let gone: [AgentsGoneAgent]

  public init(count: Int, gone: [AgentsGoneAgent]) {
    self.count = count
    self.gone = gone
  }
}

public struct AgentsGoneAgent: Codable, Equatable {
  public let agentID: String
  public let profile: AgentsGoneProfile
  public let runtime: String
  /// The native session; `null` when Prowl never knew it with `exact` confidence.
  public let sessionID: String?
  public let worktree: AgentsGoneWorktree
  /// The UUID of the pane where the agent ran last.
  public let lastPane: String
  /// `pane-closed`, `agent-exit`, or `restart`.
  public let goneReason: String
  public let changed: String
  public let tasks: AgentTaskCounts?

  enum CodingKeys: String, CodingKey {
    case agentID = "agent_id"
    case profile
    case runtime
    case sessionID = "session_id"
    case worktree
    case lastPane = "last_pane"
    case goneReason = "gone_reason"
    case changed
    case tasks
  }

  public init(
    agentID: String,
    profile: AgentsGoneProfile,
    runtime: String,
    sessionID: String?,
    worktree: AgentsGoneWorktree,
    lastPane: String,
    goneReason: String,
    changed: String,
    tasks: AgentTaskCounts? = nil
  ) {
    self.agentID = agentID
    self.profile = profile
    self.runtime = runtime
    self.sessionID = sessionID
    self.worktree = worktree
    self.lastPane = lastPane
    self.goneReason = goneReason
    self.changed = changed
    self.tasks = tasks
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(agentID, forKey: .agentID)
    try container.encode(profile, forKey: .profile)
    try container.encode(runtime, forKey: .runtime)
    try container.encode(sessionID, forKey: .sessionID)
    try container.encode(worktree, forKey: .worktree)
    try container.encode(lastPane, forKey: .lastPane)
    try container.encode(goneReason, forKey: .goneReason)
    try container.encode(changed, forKey: .changed)
    try container.encodeIfPresent(tasks, forKey: .tasks)
  }
}

public struct AgentsGoneProfile: Codable, Equatable {
  public let id: String
  /// `null` when the Profile no longer exists.
  public let name: String?

  enum CodingKeys: String, CodingKey {
    case id
    case name
  }

  public init(id: String, name: String?) {
    self.id = id
    self.name = name
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(name, forKey: .name)
  }
}

public struct AgentsGoneWorktree: Codable, Equatable {
  public let id: String
  public let path: String
  public let branch: String

  public init(id: String, path: String, branch: String) {
    self.id = id
    self.path = path
    self.branch = branch
  }
}

/// `prowl agents resume` (docs-ai 103 A6a): the record is live again in a new pane.
public struct AgentsResumePayload: Codable, Equatable {
  public let agentID: String
  public let pane: AgentsResumePane
  public let runtime: String
  public let sessionID: String
  public let profile: AgentsResumeProfile
  public let dispatchIDs: [String]?

  enum CodingKeys: String, CodingKey {
    case agentID = "agent_id"
    case pane
    case runtime
    case sessionID = "session_id"
    case profile
    case dispatchIDs = "dispatch_ids"
  }

  public init(
    agentID: String,
    pane: AgentsResumePane,
    runtime: String,
    sessionID: String,
    profile: AgentsResumeProfile,
    dispatchIDs: [String]? = nil
  ) {
    self.agentID = agentID
    self.pane = pane
    self.runtime = runtime
    self.sessionID = sessionID
    self.profile = profile
    self.dispatchIDs = dispatchIDs
  }
}

public struct AgentsResumePane: Codable, Equatable {
  public let id: String
  /// The `pN` number; `null` when the pane has none.
  public let handle: Int?

  public init(id: String, handle: Int?) {
    self.id = id
    self.handle = handle
  }

  enum CodingKeys: String, CodingKey {
    case id
    case handle
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(handle, forKey: .handle)
  }
}

public struct AgentsResumeProfile: Codable, Equatable {
  /// A resume starts the Profile with the settings that it has now, not those of the first launch.
  public static let currentSettings = "current"

  public let id: String
  public let name: String
  /// Always `current`.
  public let settings: String

  public init(id: String, name: String, settings: String = Self.currentSettings) {
    self.id = id
    self.name = name
    self.settings = settings
  }
}

/// The `details` of `AGENT_RESUME_REFUSED` (`reason`) and `AGENT_RESUME_FAILED` (`cause`, and the
/// new `pane` when the launch opened one).
public struct AgentsResumeErrorDetails: Codable, Equatable {
  public let reason: String?
  /// The verified local process for a live refusal or a suspended resume.
  public let pid: Int32?
  public let pane: AgentsResumePane?
  public let cause: String?
  /// With the cause `dispatches-not-moved`: the dispatches that did not move to the new pane; absent when
  /// Prowl could not list them.
  public let dispatchIDs: [String]?

  enum CodingKeys: String, CodingKey {
    case reason
    case pid
    case pane
    case cause
    case dispatchIDs = "dispatch_ids"
  }

  public init(
    reason: String? = nil, pid: Int32? = nil, pane: AgentsResumePane? = nil, cause: String? = nil,
    dispatchIDs: [String]? = nil
  ) {
    self.reason = reason
    self.pid = pid
    self.pane = pane
    self.cause = cause
    self.dispatchIDs = dispatchIDs
  }
}

/// The host of a remote agent and what its observation rests on (docs-ai 082, L0 item 10).
public struct AgentsCommandRemote: Codable, Equatable {
  /// `user@hostname`; absent while the connection is not resolved.
  public let host: String?
  public let user: String?
  public let hostname: String?
  public let port: Int?
  /// `pending`, `correlated`, `ambiguous`, `unmapped`, `probe_unavailable`, `unsupported`, or
  /// `tmux_unreachable`.
  public let correlation: String
  /// Why the host cannot be read, or why the `ssh` command is not supported.
  public let correlationReason: String?
  /// `probed` (a host snapshot shows the process) or `heuristic` (OSC reports only).
  public let confidence: String
  /// `fresh`, or `stale` when the host has not confirmed the agent recently.
  public let freshness: String
  /// The last confirmation of a stale observation.
  public let lastConfirmedAt: String?
  /// False when no evidence decides the agent's state; `status` is then not evidence.
  public let stateKnown: Bool

  enum CodingKeys: String, CodingKey {
    case host
    case user
    case hostname
    case port
    case correlation
    case correlationReason = "correlation_reason"
    case confidence
    case freshness
    case lastConfirmedAt = "last_confirmed_at"
    case stateKnown = "state_known"
  }

  public init(
    host: String?,
    user: String?,
    hostname: String?,
    port: Int?,
    correlation: String,
    correlationReason: String? = nil,
    confidence: String,
    freshness: String,
    lastConfirmedAt: String? = nil,
    stateKnown: Bool
  ) {
    self.host = host
    self.user = user
    self.hostname = hostname
    self.port = port
    self.correlation = correlation
    self.correlationReason = correlationReason
    self.confidence = confidence
    self.freshness = freshness
    self.lastConfirmedAt = lastConfirmedAt
    self.stateKnown = stateKnown
  }
}

public struct AgentsCommandSession: Codable, Equatable {
  public let id: String
  public let path: String?
  public let confidence: String
  public let source: String

  public init(id: String, path: String?, confidence: String, source: String) {
    self.id = id
    self.path = path
    self.confidence = confidence
    self.source = source
  }
}

public enum AgentsCommandStatus: String, Codable, Equatable, Sendable {
  case blocked
  case working
  case done
  case idle
}

public struct AgentsCommandProject: Codable, Equatable {
  public let name: String
  public let branch: String
  public let path: String

  public init(name: String, branch: String, path: String) {
    self.name = name
    self.branch = branch
    self.path = path
  }
}

public struct AgentsCommandWorktree: Codable, Equatable {
  public let id: String
  public let name: String
  public let path: String
  public let rootPath: String
  public let kind: String

  enum CodingKeys: String, CodingKey {
    case id
    case name
    case path
    case rootPath = "root_path"
    case kind
  }

  public init(id: String, name: String, path: String, rootPath: String, kind: String) {
    self.id = id
    self.name = name
    self.path = path
    self.rootPath = rootPath
    self.kind = kind
  }
}

public struct AgentsCommandTab: Codable, Equatable {
  public let id: String
  public let title: String
  public let selected: Bool

  public init(id: String, title: String, selected: Bool) {
    self.id = id
    self.title = title
    self.selected = selected
  }
}

public struct AgentsCommandPane: Codable, Equatable {
  public let id: String
  public let handle: Int?
  public let index: Int
  public let title: String
  public let cwd: String?
  public let focused: Bool

  public init(id: String, handle: Int? = nil, index: Int, title: String, cwd: String?, focused: Bool) {
    self.id = id
    self.handle = handle
    self.index = index
    self.title = title
    self.cwd = cwd
    self.focused = focused
  }
}
