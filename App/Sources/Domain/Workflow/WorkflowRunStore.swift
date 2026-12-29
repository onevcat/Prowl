// App/Sources/Domain/Workflow/WorkflowRunStore.swift
// Personal run directories contain `run.json` (what the run did; its state is in the store),
// an append-only `log.md`, saved prompts and skills, and versioned deliveries with an
// atomically replaced latest view. Every path is built from validated slugs and the run UUID
// under the same physical containment gate as profile homes.

import Darwin
import Foundation
import ProwlCLIShared

// MARK: - run.json

nonisolated struct WorkflowRunRecordInvocation: Codable, Equatable, Sendable {
  let ordinal: Int
  let step: String
  let iteration: Int?
  let role: String
  let kind: WorkflowInvocationKind
  let promptPath: String?
  let resources: [String: String]?
  let skill: String?
  let activation: WorkflowRunRecordActivation?
  let startedAt: Date
  let endedAt: Date?
  var target: WorkflowRunRecord.Binding?

  enum CodingKeys: String, CodingKey {
    case target
    case ordinal
    case step
    case iteration
    case role
    case kind
    case promptPath = "prompt_path"
    case resources
    case skill
    case activation
    case startedAt = "started_at"
    case endedAt = "ended_at"
  }
}

nonisolated struct WorkflowRunRecordActivation: Codable, Equatable, Sendable {
  let dispatchID: String?
  let state: WorkflowActivationState
  let delivery: String

  enum CodingKeys: String, CodingKey {
    case dispatchID = "dispatch_id"
    case state
    case delivery
  }
}

nonisolated struct WorkflowRunRecordInfo: Codable, Equatable, Sendable {
  let id: UUID
  let workflowID: String
  let workflowName: String
  let scope: WorkflowRunScope
  let definitionPath: String?
  let startedAt: Date
  // The store row owns these three (docs-ai 103.016), so `run.json` does not contain them.
  // `WorkflowRunStore.readRecord` fills them in from the row.
  fileprivate(set) var status = WorkflowRunRecord.Status(state: "unknown", step: nil, dependent: nil, attention: nil)
  fileprivate(set) var updatedAt = Date.distantPast
  fileprivate(set) var finishedAt: Date?

  enum CodingKeys: String, CodingKey {
    case id
    case workflowID = "workflow_id"
    case workflowName = "workflow_name"
    case scope
    case definitionPath = "definition_path"
    case startedAt = "started_at"
  }
}

/// The persisted snapshot of a run (decision H5 of docs-ai 063.007). Carries profile UUID/name
/// and agent tokens, pane ids, dispatch ids, and paths — never delivery tokens, environment
/// values, extra arguments, home paths, or credentials. Readers tolerate unknown keys.
/// Version 2 has no run state: the state is in the store row only.
nonisolated struct WorkflowRunRecord: Codable, Equatable, Sendable {
  static let currentVersion = 2
  static let fileName = "run.json"

  struct Attention: Codable, Equatable, Sendable {
    let reason: String
    let message: String
    let actions: [WorkflowAttentionAction]
    let step: String
    let role: String?
    let ordinal: Int?
    /// Issue codes of a provisional delivery (`delivery_issues` only).
    let issues: [String]?

    /// The pane of the role shows a prompt.
    var isPrompt: Bool { ["needs_input", "blocked", "injection_failed:role_blocked"].contains(reason) }
  }

  struct Status: Codable, Equatable, Sendable {
    let state: String
    let step: String?
    let dependent: String?
    let attention: Attention?
  }

  struct Binding: Codable, Equatable, Sendable {
    let source: WorkflowRoleSource
    let profile: WorkflowProfileBinding?
    let pane: WorkflowPaneIdentity?
  }

  struct Step: Codable, Equatable, Sendable {
    let id: String
    let iteration: Int?
    let state: WorkflowStepState
    let ordinal: Int?
    var iterationPath: [String]?
    var branchExcluded: Bool?
    var title: String?
    var error: String?
    var outputs: [String: WorkflowJSONValue]?
    var delivery: WorkflowDeliveryRecord?
    var submissions: [WorkflowHistorySubmission]?
    var actionExecutionID: String?
    var summary: String?
  }

  var historyIsPartial: Bool?
  var sourcePaneID: UUID?
  var sourceSessionIdentity: String?
  var participants: [String: [WorkflowPaneIdentity]]?
  var stepDefinitions: [WorkflowHistoryStepDefinition]
  let version: Int
  fileprivate(set) var run: WorkflowRunRecordInfo
  let worktree: WorkflowRunWorktree
  /// Input names only: values are workflow-defined text and may be anything the user typed.
  let inputs: [String]
  let bindings: [String: Binding]
  let invocations: [WorkflowRunRecordInvocation]
  let deliveries: [String: WorkflowDeliveryRecord]
  let actions: [String: [String: WorkflowJSONValue]]
  let state: [String: WorkflowJSONValue]?
  let actionAttempts: [String: Int]?
  let skippedDeliveries: [String: String]
  let steps: [Step]

  enum CodingKeys: String, CodingKey {
    case historyIsPartial = "history_is_partial"
    case sourceSessionIdentity = "source_session_identity"
    case participants
    case stepDefinitions = "step_definitions"
    case sourcePaneID = "source_pane_id"
    case version
    case run
    case worktree
    case inputs
    case bindings
    case invocations
    case deliveries
    case actions
    case state
    case actionAttempts = "action_attempts"
    case skippedDeliveries = "skipped_deliveries"
    case steps
  }

  init(run: WorkflowRun) {
    historyIsPartial = run.historyIsPartial
    sourceSessionIdentity = run.context.sourceSessionIdentity
    participants = run.participants
    stepDefinitions = WorkflowHistoryStepDefinition.flatten(run.definition.steps)
    sourcePaneID = run.context.sourcePaneID
    version = Self.currentVersion
    self.run = WorkflowRunRecordInfo(
      id: run.id,
      workflowID: run.definition.id,
      workflowName: run.definition.name,
      scope: run.context.scope,
      definitionPath: run.context.definitionPath,
      startedAt: run.startedAt,
      status: Status(run.status),
      updatedAt: run.updatedAt,
      finishedAt: run.finishedAt
    )
    worktree = run.context.worktree
    inputs = run.inputs.keys.sorted()
    bindings = run.bindings.mapValues { Binding(source: $0.source, profile: $0.profile, pane: $0.pane) }
    invocations = run.invocations.map { invocation in
      WorkflowRunRecordInvocation(
        ordinal: invocation.ordinal,
        step: invocation.stepID,
        iteration: invocation.iteration,
        role: invocation.role,
        kind: invocation.kind,
        promptPath: invocation.promptPath,
        resources: invocation.content?.resources.mapValues { String($0.dropFirst(run.runDirectory.path.count + 1)) },
        skill: invocation.content?.skill,
        activation: invocation.activation.map {
          WorkflowRunRecordActivation(dispatchID: $0.dispatchID, state: $0.state, delivery: $0.deliveryName)
        },
        startedAt: invocation.startedAt,
        endedAt: invocation.endedAt,
        target: invocation.target
      )
    }
    deliveries = run.deliveries
    actions = run.actionOutputs
    state = run.controlCursor?.state.values
    actionAttempts = run.actionAttempts
    skippedDeliveries = run.skippedDeliveries
    steps = run.stepRecords.map {
      Step(
        id: $0.stepID, iteration: $0.iteration, state: $0.state, ordinal: $0.ordinal,
        iterationPath: $0.iterationPath, branchExcluded: $0.branchExcluded, title: $0.title, error: $0.error,
        outputs: $0.outputs, delivery: $0.delivery, submissions: $0.submissions,
        actionExecutionID: $0.actionExecutionID, summary: $0.summary
      )
    }
  }

  static func makeEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }

  static func makeDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }
}

extension WorkflowRunRecord.Status {
  nonisolated init(_ status: WorkflowRunStatus) {
    switch status {
    case .running:
      self.init(state: "running", step: nil, dependent: nil, attention: nil)
    case .needsAttention(let attention):
      self.init(
        state: "needs_attention", step: attention.stepID, dependent: nil,
        attention: WorkflowRunRecord.Attention(
          reason: attention.reason.code, message: attention.message, actions: attention.actions,
          step: attention.stepID, role: attention.role, ordinal: attention.ordinal,
          issues: attention.reason.issueCodes))
    case .completed:
      self.init(state: "completed", step: nil, dependent: nil, attention: nil)
    case .cancelled:
      self.init(state: "cancelled", step: nil, dependent: nil, attention: nil)
    case .skipped(let step, let dependent):
      self.init(state: "skipped", step: step, dependent: dependent, attention: nil)
    case .iterationLimitReached:
      self.init(state: "iteration_limit_reached", step: nil, dependent: nil, attention: nil)
    case .interrupted:
      self.init(state: "interrupted", step: nil, dependent: nil, attention: nil)
    }
  }

  nonisolated var isTerminal: Bool {
    ["completed", "cancelled", "skipped", "iteration_limit_reached", "interrupted"].contains(state)
  }
}

extension WorkflowAttentionReason {
  nonisolated var issueCodes: [String]? {
    if case .deliveryIssues(let issues) = self { return issues.map(\.code) }
    return nil
  }

  nonisolated var code: String {
    switch self {
    case .needsInput: "needs_input"
    case .idleWithoutDelivery: "idle_without_delivery"
    case .turnFailed: "turn_failed"
    case .blocked: "blocked"
    case .agentGone(let reason): "agent_gone:\(reason.rawValue)"
    case .injectionFailed(let failure):
      switch failure {
      case .roleBusy: "injection_failed:role_busy"
      case .roleBlocked: "injection_failed:role_blocked"
      case .surfaceMissing: "injection_failed:surface_missing"
      case .insertFailed: "injection_failed:insert_failed"
      case .submitFailed: "injection_failed:submit_failed"
      case .activationUnavailable: "injection_failed:activation_unavailable"
      }
    case .launchFailed: "launch_failed"
    case .renderedTextInvalid: "rendered_text_invalid"
    case .actionFailed: "action_failed"
    case .persistFailed: "persist_failed"
    case .deliveryIssues: "delivery_issues"
    case .timeout: "timeout"
    }
  }
}

// MARK: - Store

nonisolated enum WorkflowRunStoreError: Error, Equatable, Sendable {
  /// A path component is not a validated slug, or the resolved path leaves the runs directory.
  case unsafePath(String)
  /// The run directory or one of its subdirectories is a symbolic link.
  case symbolicLink(String)
  case unreadableRecord(String)
  case skillMissing(String)
}

nonisolated struct WorkflowRunStore: Sendable {
  static let logFileName = "log.md"

  let rootURL: URL
  let storage: WorkflowHistoryStorage
  let fixedDirectory: URL?

  init(rootURL: URL, directory: URL? = nil, storage: WorkflowHistoryStorage = .configured) {
    self.rootURL = rootURL.standardizedFileURL
    self.storage = storage
    fixedDirectory = directory
  }

  var runsDirectory: URL { storage.baseURL.appending(path: storage.rootKey(rootURL)) }

  func directory(for runID: UUID) -> URL {
    if let fixedDirectory { return fixedDirectory }
    if let existing = try? storage.find(runID) { return existing }
    return storage.directory(root: rootURL, createdAt: Date(), runID: runID)
  }

  // MARK: Layout

  /// Creates only personal storage. No project-local pointer or ignore file is needed.
  func ensureLayout(runID: UUID) throws {
    let runDirectory = directory(for: runID)
    try storage.prepare(runDirectory)
    for name in ["prompts", "deliveries", "skills"] {
      try storage.prepare(runDirectory.appending(path: name))
    }
  }

  func containedRunDirectory(runID: UUID) throws -> URL {
    let runDirectory = directory(for: runID)
    guard UUID(uuidString: runDirectory.lastPathComponent) == runID else {
      throw WorkflowRunStoreError.unsafePath(runDirectory.path)
    }
    try storage.validate(runDirectory)
    return runDirectory
  }

  // MARK: run.json

  /// The content of the run. The caller saves the row after this file, so a crash between the two
  /// leaves an older state, never a state without its content.
  func writeRecord(_ record: WorkflowRunRecord) throws {
    let runDirectory = try containedRunDirectory(runID: record.run.id)
    let url = runDirectory.appending(path: WorkflowRunRecord.fileName, directoryHint: .notDirectory)
    try requireNotSymbolicLink(url)
    try storage.validate(url, allowMissing: true)
    try WorkflowRunRecord.makeEncoder().encode(record).write(to: url, options: .atomic)
  }

  /// `run.json` with the state from the row of the run.
  static func readRecord(
    _ row: WorkflowHistoryIndex, storage: WorkflowHistoryStorage, limit: Int = 1 << 30
  ) throws -> WorkflowRunRecord {
    let url = storage.baseURL.appending(path: row.directory).appending(path: WorkflowRunRecord.fileName)
    guard let data = try? storage.read(url, limit: limit),
      var record = try? WorkflowRunRecord.makeDecoder().decode(WorkflowRunRecord.self, from: data),
      record.run.id == row.id
    else { throw WorkflowRunStoreError.unreadableRecord(url.path(percentEncoded: false)) }
    record.run.status = row.status
    record.run.updatedAt = row.updatedAt
    record.run.finishedAt = row.finishedAt
    return record
  }

  // MARK: log.md

  /// Appends through an `O_NOFOLLOW` descriptor: a `log.md` swapped for a symbolic link is
  /// refused instead of followed. The descriptor must also have a single hard link.
  func appendLog(runID: UUID, line: String, now: Date) throws {
    let runDirectory = try containedRunDirectory(runID: runID)
    let logURL = runDirectory.appending(path: Self.logFileName, directoryHint: .notDirectory)
    let path = logURL.path(percentEncoded: false)
    try requireNotSymbolicLink(logURL)
    let descriptor = Darwin.open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else {
      let code = errno
      if code == ELOOP { throw WorkflowRunStoreError.symbolicLink(path) }
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var statistics = stat()
    guard fstat(descriptor, &statistics) == 0, (statistics.st_mode & S_IFMT) == S_IFREG,
      statistics.st_nlink == 1
    else {
      throw WorkflowRunStoreError.unsafePath(path)
    }
    var entry = ""
    if statistics.st_size == 0 {
      entry += "# Workflow run \(runID.uuidString)\n\n"
    }
    entry += "- \(Self.timestamp(now))  \(line.replacing("\n", with: " "))\n"
    try handle.write(contentsOf: Data(entry.utf8))
  }

  // MARK: Prompts and deliveries

  @discardableResult
  func writePrompt(runID: UUID, stepID: String, ordinal: Int, text: String) throws -> URL {
    let runDirectory = try containedRunDirectory(runID: runID)
    guard WorkflowSchema.isSlug(stepID), ordinal > 0 else { throw WorkflowRunStoreError.unsafePath(stepID) }
    let url = WorkflowRunPaths.promptURL(runDirectory: runDirectory, stepID: stepID, ordinal: ordinal)
    try requireNotSymbolicLink(url.deletingLastPathComponent())
    try requireNotSymbolicLink(url)
    try text.write(to: url, atomically: true, encoding: .utf8)
    return url
  }

  /// Writes `deliveries/<name>.<ordinal>.md` and replaces `deliveries/<name>.md` atomically
  /// (temp file + rename), so a reader never sees a partially written latest view.
  @discardableResult
  func writeDelivery(runID: UUID, name: String, ordinal: Int, body: String) throws -> (versioned: URL, latest: URL) {
    let runDirectory = try containedRunDirectory(runID: runID)
    guard WorkflowSchema.isSlug(name), ordinal > 0 else { throw WorkflowRunStoreError.unsafePath(name) }
    let versioned = WorkflowRunPaths.deliveryURL(runDirectory: runDirectory, name: name, ordinal: ordinal)
    let latest = WorkflowRunPaths.deliveryURL(runDirectory: runDirectory, name: name, ordinal: nil)
    try requireNotSymbolicLink(versioned.deletingLastPathComponent())
    try requireNotSymbolicLink(versioned)
    try requireNotSymbolicLink(latest)
    let data = Data(body.utf8)
    let submission = WorkflowRunPaths.submissionURL(
      runDirectory: runDirectory, name: name, ordinal: ordinal, body: body)
    try requireNotSymbolicLink(submission)
    try data.write(to: submission, options: .atomic)
    try data.write(to: versioned, options: .atomic)
    let temporary = latest.deletingLastPathComponent()
      .appending(path: ".\(name).md.\(UUID().uuidString).tmp", directoryHint: .notDirectory)
    try data.write(to: temporary)
    guard rename(temporary.path(percentEncoded: false), latest.path(percentEncoded: false)) == 0 else {
      let code = errno
      try? FileManager.default.removeItem(at: temporary)
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    return (versioned, latest)
  }

  // MARK: Skills

  /// Freezes the assigned bundled skill for scoped CLI retrieval.
  @discardableResult
  func materializeSkill(runID: UUID, skill: BundledSkill) throws -> URL {
    let runDirectory = try containedRunDirectory(runID: runID)
    guard WorkflowSchema.isWorkflowID(skill.id) else { throw WorkflowRunStoreError.unsafePath(skill.id) }
    let fileManager = FileManager.default
    let skillFile = skill.directoryURL.appending(path: "SKILL.md", directoryHint: .notDirectory)
    guard fileManager.fileExists(atPath: skillFile.path(percentEncoded: false)) else {
      throw WorkflowRunStoreError.skillMissing(skill.id)
    }
    let destination = WorkflowRunPaths.skillDirectory(runDirectory: runDirectory, skillID: skill.id)
    try requireNotSymbolicLink(destination.deletingLastPathComponent())
    if fileManager.fileExists(atPath: destination.path(percentEncoded: false)) {
      try fileManager.removeItem(at: destination)
    }
    try fileManager.copyItem(at: skill.directoryURL, to: destination)
    return destination
  }

  // MARK: Helpers

  private func requireNotSymbolicLink(_ url: URL) throws {
    try Self.requireNotSymbolicLinkStatic(url)
  }

  private static func requireNotSymbolicLinkStatic(_ url: URL) throws {
    let path = AgentProfileLaunchPlanner.pathString(url)
    if let attributes = try? FileManager.default.attributesOfItem(atPath: path),
      attributes[.type] as? FileAttributeType == .typeSymbolicLink
    {
      throw WorkflowRunStoreError.symbolicLink(path)
    }
  }

  private static func timestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: date)
  }
}
