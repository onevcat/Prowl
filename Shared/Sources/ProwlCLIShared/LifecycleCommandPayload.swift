import Foundation

public struct LifecycleCommandLaunch: Codable, Sendable, Equatable {
  public let profileID: String
  public let profileName: String
  public let agent: String

  enum CodingKeys: String, CodingKey {
    case profileID = "profile_id"
    case profileName = "profile_name"
    case agent
  }

  public init(profileID: String, profileName: String, agent: String) {
    self.profileID = profileID
    self.profileName = profileName
    self.agent = agent
  }
}

nonisolated public enum LifecycleCommandWarningCode: String, Codable, Sendable {
  case managedHookDegraded = "managed_hook_degraded"
  /// `close` ended an agent with a result that nobody viewed in Prowl.
  case unseenResult = "unseen_result"
}

nonisolated public struct LifecycleCommandWarning: Codable, Sendable, Equatable {
  public let code: LifecycleCommandWarningCode
  /// The agent runtime of a launch warning.
  public let runtime: String?
  public let message: String

  public init(code: LifecycleCommandWarningCode, runtime: String? = nil, message: String) {
    self.code = code
    self.runtime = runtime
    self.message = message
  }
}

/// A step of a workflow run that waits for a delivery from the agent of a pane.
nonisolated public struct CloseProtectedWorkflowStep: Codable, Sendable, Equatable {
  public let runID: String
  public let step: String
  public let role: String
  public let paneID: String

  enum CodingKeys: String, CodingKey {
    case step, role
    case runID = "run_id"
    case paneID = "pane_id"
  }

  public init(runID: String, step: String, role: String, paneID: String) {
    self.runID = runID
    self.step = step
    self.role = role
    self.paneID = paneID
  }
}

/// The `details` of a `CLOSE_PROTECTED` error: what stops the close.
nonisolated public struct CloseProtectedDetails: Codable, Sendable, Equatable {
  /// The panes with terminal work, as in a `WORKTREE_PROTECTED` error.
  public let panes: [WorktreeProtectedPane]
  public let workflowSteps: [CloseProtectedWorkflowStep]

  enum CodingKeys: String, CodingKey {
    case panes
    case workflowSteps = "workflow_steps"
  }

  public init(panes: [WorktreeProtectedPane], workflowSteps: [CloseProtectedWorkflowStep]) {
    self.panes = panes
    self.workflowSteps = workflowSteps
  }
}

public struct LifecycleCommandPayload: Codable, Sendable, Equatable {
  public let resource: LifecycleResource
  public let anchor: TabTarget?
  public let direction: CreatePaneDirection?
  public let launch: LifecycleCommandLaunch?
  public let dispatch: DispatchPendingRecord?
  public let warnings: [LifecycleCommandWarning]?
  public let target: TabTarget

  public init(
    resource: LifecycleResource,
    anchor: TabTarget? = nil,
    direction: CreatePaneDirection? = nil,
    launch: LifecycleCommandLaunch? = nil,
    dispatch: DispatchPendingRecord? = nil,
    warnings: [LifecycleCommandWarning]? = nil,
    target: TabTarget
  ) {
    self.resource = resource
    self.anchor = anchor
    self.direction = direction
    self.launch = launch
    self.dispatch = dispatch
    self.warnings = warnings?.isEmpty == true ? nil : warnings
    self.target = target
  }
}
