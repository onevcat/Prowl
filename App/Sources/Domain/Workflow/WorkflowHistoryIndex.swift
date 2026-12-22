import Foundation
import ProwlCLIShared

/// Where an interrupted run was, and what it waited for.
nonisolated struct WorkflowInterruption: Codable, Equatable, Sendable {
  let state: String
  let step: String?
  let waitingFor: String?
  let attention: WorkflowRunRecord.Attention?

  enum CodingKeys: String, CodingKey {
    case state
    case step
    case waitingFor = "waiting_for"
    case attention
  }
}

/// The store row of a run (docs-ai 103.016): what the history lists show, and the only copy of the
/// run's state on disk. `run.json` holds what the run did.
nonisolated struct WorkflowHistoryIndex: Codable, Equatable, Sendable, Identifiable {
  let id: UUID
  let name: String
  let worktreeID: String
  let root: String
  let status: WorkflowRunRecord.Status
  /// The step in progress, and what it waits for while the run is `running`.
  var activeStep: String?
  var waitingFor: String?
  /// For the exported archive. The views do not use it, because the run no longer needs attention.
  var beforeInterruption: WorkflowInterruption?
  let startedAt: Date
  let updatedAt: Date
  let finishedAt: Date?
  /// The run folder, relative to the history folder.
  let directory: String
  let sourcePaneID: UUID?
  let participants: [String: [UUID]]
  let sessions: [String: [String]]

  enum CodingKeys: String, CodingKey {
    case id
    case name
    case worktreeID = "worktree_id"
    case root
    case status
    case activeStep = "active_step"
    case waitingFor = "waiting_for"
    case beforeInterruption = "before_interruption"
    case startedAt = "started_at"
    case updatedAt = "updated_at"
    case finishedAt = "finished_at"
    case directory
    case sourcePaneID = "source_pane_id"
    case participants
    case sessions
  }

  var state: String { status.state }

  /// The view of the row that the shared history rules use.
  var historyRun: WorkflowHistoryRun {
    WorkflowHistoryRun(
      id: id, directory: directory, name: name, root: root, state: state, startedAt: startedAt,
      finishedAt: finishedAt)
  }

  func matches(paneID: UUID?, session: String?) -> Bool {
    if let paneID, sourcePaneID == paneID || participants.values.contains(where: { $0.contains(paneID) }) {
      return true
    }
    return session.map { session in sessions.values.contains { $0.contains(session) } } ?? false
  }

  func relationship(paneID: UUID?, session: String?) -> String? {
    if let paneID, sourcePaneID == paneID { return String(localized: "Started here") }
    let roles = Set(participants.keys).union(sessions.keys).filter { role in
      (paneID.map { participants[role]?.contains($0) == true } ?? false)
        || (session.map { sessions[role]?.contains($0) == true } ?? false)
    }.sorted()
    return roles.isEmpty ? nil : String(localized: "Role: \(roles.joined(separator: ", "))")
  }

  init(run: WorkflowRun) {
    self.init(record: WorkflowRunRecord(run: run), directory: run.runDirectory)
    guard !run.status.isTerminal else { return }
    activeStep = run.currentStep?.id
    waitingFor = run.waitingFor
  }

  init(record: WorkflowRunRecord, directory: URL) {
    id = record.run.id
    name = record.run.workflowName
    worktreeID = record.worktree.id
    root = record.worktree.path
    status = record.run.status
    startedAt = record.run.startedAt
    updatedAt = record.run.updatedAt
    finishedAt = record.run.finishedAt
    self.directory = WorkflowHistoryStorage.relativePath(of: directory)
    sourcePaneID = record.sourcePaneID
    var panes = record.participants ?? [:]
    for (role, binding) in record.bindings {
      if let pane = binding.pane, !panes[role, default: []].contains(pane) { panes[role, default: []].append(pane) }
    }
    participants = panes.mapValues { Array(Set($0.map(\.surfaceID))) }
    var identities = panes.mapValues { Array(Set($0.compactMap(\.sessionIdentity))) }
    if let source = record.sourceSessionIdentity { identities["initiator", default: []].append(source) }
    sessions = identities
  }

  init(
    id: UUID, name: String, worktreeID: String, root: String, status: WorkflowRunRecord.Status,
    activeStep: String? = nil, waitingFor: String? = nil, beforeInterruption: WorkflowInterruption? = nil,
    startedAt: Date, updatedAt: Date, finishedAt: Date?,
    directory: String, sourcePaneID: UUID?, participants: [String: [UUID]], sessions: [String: [String]]
  ) {
    self.id = id
    self.name = name
    self.worktreeID = worktreeID
    self.root = root
    self.status = status
    self.activeStep = activeStep
    self.waitingFor = waitingFor
    self.beforeInterruption = beforeInterruption
    self.startedAt = startedAt
    self.updatedAt = updatedAt
    self.finishedAt = finishedAt
    self.directory = directory
    self.sourcePaneID = sourcePaneID
    self.participants = participants
    self.sessions = sessions
  }
}

nonisolated extension WorkflowRun {
  /// For `status.json` in an exported archive, in English like `log.md`.
  fileprivate var waitingFor: String? {
    // The phase does not change when a run needs attention. Then the attention has the reason.
    guard status == .running else { return nil }
    return switch phase {
    case .idle: nil
    case .waitingForRole(let role, _): "role '\(role)' to become idle"
    case .injecting: "Prowl to send the prompt"
    case .launching: "Prowl to launch the agent"
    case .waitingForDelivery:
      activeActivation.map { "delivery '\($0.deliveryName)' from role '\($0.role)'" }
    case .runningAction: "the action to finish"
    }
  }
}

nonisolated struct WorkflowHistoryStepDefinition: Codable, Equatable, Sendable {
  let id: String
  let title: String
  let loop: String?
  var kind: String = ""
  var actionID: String?

  static func flatten(_ steps: [WorkflowStepDefinition], loop: String? = nil) -> [Self] {
    steps.flatMap { step in
      // Dynamic titles are captured at execution, not evaluated later against changed state.
      let title = step.title.flatMap { $0.contains("{{") ? nil : $0 } ?? step.historyTitle
      var current = Self(id: step.id, title: title, loop: loop, kind: step.action.verb)
      if case .action(let id, _) = step.action { current.actionID = id }
      let nestedLoop: String?
      if case .control(.loop) = step.action { nestedLoop = step.id } else { nestedLoop = loop }
      return [current] + flatten(step.action.children, loop: nestedLoop)
    }
  }
}

nonisolated extension WorkflowStepDefinition {
  var historyTitle: String {
    switch action {
    case .message(let role, _, _): "Message \(role)"
    case .launch(let role, _, _, _): "Launch \(role)"
    case .action(let id, _): "Run \(id)"
    case .notify: "Send to Prowl Notifications"
    case .close(let role): "Close \(role)"
    case .control(let control):
      switch control {
      case .conditional: "Choose a branch"
      case .loop: "Loop \(id)"
      case .set: "Update workflow state"
      case .breakLoop: "Exit loop"
      case .continueLoop: "Continue loop"
      }
    }
  }
}
