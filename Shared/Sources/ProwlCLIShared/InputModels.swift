// ProwlShared/InputModels.swift
// Typed input models matching input.md contract

import Foundation

public struct OpenInput: Codable, Sendable {
  /// Normalized absolute path, or nil for bare `prowl` (bring to front).
  public let path: String?

  /// Invocation kind: "bare", "implicit-open", or "open-subcommand".
  /// Optional — handler derives a default if absent.
  public let invocation: String?

  /// `true` when the CLI had to launch Prowl before sending this command.
  /// The handler copies this value into the response's `app_launched` field.
  public let appLaunched: Bool

  public init(path: String? = nil, invocation: String? = nil, appLaunched: Bool = false) {
    self.path = path
    self.invocation = invocation
    self.appLaunched = appLaunched
  }
}

public struct ListInput: Codable, Sendable {
  public init() {}
}

public struct AgentsInput: Codable, Sendable, Equatable {
  /// `--gone`: list the records of the agents that are gone (docs-ai 103 A6a) instead of the
  /// live roster.
  public let gone: Bool

  public init(gone: Bool = false) {
    self.gone = gone
  }

  private enum CodingKeys: String, CodingKey {
    case gone
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    gone = try container.decodeIfPresent(Bool.self, forKey: .gone) ?? false
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    // Absent unless set, so a roster request encodes as it did before.
    if gone { try container.encode(true, forKey: .gone) }
  }
}

/// `prowl agents resume <agent-id>` (docs-ai 103 A6a).
public struct AgentsResumeInput: Codable, Sendable, Equatable {
  /// How long the app waits for the new pane to host the agent of the record.
  public static let defaultTimeoutSeconds = 30
  public static let maximumTimeoutSeconds = 300
  /// A shorter part of an ID is too easy to match by accident.
  public static let minimumPrefixLength = 4
  /// The runtimes with a resume form. The app decides; the CLI only tells a person what to expect.
  public static let resumableRuntimes: Set<String> = ["claude", "codex", "prowl-stub"]

  /// The ID of the record, or its first characters when no other record starts with them.
  public let agentID: String
  public let timeoutSeconds: Int

  public init(agentID: String, timeoutSeconds: Int = Self.defaultTimeoutSeconds) {
    self.agentID = agentID
    self.timeoutSeconds = timeoutSeconds
  }

  enum CodingKeys: String, CodingKey {
    case agentID = "agent_id"
    case timeoutSeconds = "timeout_seconds"
  }
}

public enum DispatchCompletionOutcome: String, Codable, CaseIterable, Sendable {
  case succeeded
  case failed
}

public struct DispatchCompleteInput: Codable, Sendable {
  nonisolated public static let environmentKey = "PROWL_DISPATCH_ID"
  public static let maximumSummaryBytes = 32 * 1_024

  /// Launch diagnostics only. The caller cannot select a task with this value.
  public let dispatchID: String?
  public let outcome: DispatchCompletionOutcome
  public let summary: String

  enum CodingKeys: String, CodingKey {
    case dispatchID = "dispatch_id"
    case outcome
    case summary
  }

  public init(dispatchID: String?, outcome: DispatchCompletionOutcome, summary: String) {
    self.dispatchID = dispatchID
    self.outcome = outcome
    self.summary = summary
  }

  public var validationErrorMessage: String? {
    dispatchID.flatMap {
      CLIInputTextValidator.validateDispatchID($0, name: DispatchCompleteInput.environmentKey)
    }
      ?? CLIInputTextValidator.validate(
        summary,
        name: "--summary",
        maximumBytes: Self.maximumSummaryBytes,
        controlError: "Write --summary on one line without control characters. "
          + "Send details with prowl message <pane> --text - or, as lead, "
          + "prowl mission report --kind progress --text -."
      )
  }
}

/// What a delivery does when the agent's input box already holds a draft (docs-ai 090).
public enum AgentDraftPolicy: String, Codable, Sendable, CaseIterable {
  /// Preserve the draft. Task pointers queue and interactive input returns the draft.
  case refuse
  /// Clear the draft the agent's own way (Claude stashes it with ⌃S, Codex kills the lines with
  /// ⌃U), verify the box is empty, then deliver. Refused when the agent has no verified way.
  case replace
  /// Remove the draft so that it does not come back (Claude: ⌃E then ⌃U on a draft of one row,
  /// instead of the stash that returns after the message; Codex: ⌃U), verify the box is empty,
  /// then deliver. For a caller that already took the draft's text, such as a mirror that
  /// merged it into the message. Refused when the agent has no verified way for this draft.
  case discard
}

public struct DispatchInput: Codable, Sendable, Equatable {
  public static let maximumPromptUTF8ByteCount = CreateLaunchInput.maximumPromptUTF8ByteCount

  public let pane: String
  public let serves: String?
  public let notify: Bool?
  public let prompt: String
  /// Nil means `refuse`.
  public let onDraft: AgentDraftPolicy?

  enum CodingKeys: String, CodingKey {
    case pane, prompt, serves, notify
    case onDraft = "on_draft"
  }

  public init(
    pane: String, prompt: String, onDraft: AgentDraftPolicy? = nil, serves: String? = nil, notify: Bool = false
  ) {
    self.pane = pane
    self.prompt = prompt
    self.serves = serves
    self.notify = notify ? true : nil
    self.onDraft = onDraft
  }

  public var draftPolicy: AgentDraftPolicy { onDraft ?? .refuse }

  public var validationErrorMessage: String? {
    if let serves, serves.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Supply a task ID." }
    guard !pane.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return "agents dispatch requires a pane handle (pN) or pane UUID."
    }
    guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return "The dispatch prompt is empty."
    }
    guard prompt.utf8.count <= Self.maximumPromptUTF8ByteCount else {
      return "The dispatch prompt exceeds the 256 KiB UTF-8 limit."
    }
    guard !prompt.unicodeScalars.contains(where: Self.isDisallowedScalar) else {
      return "The dispatch prompt must not contain control characters other than newlines and tabs."
    }
    return nil
  }

  private static func isDisallowedScalar(_ scalar: Unicode.Scalar) -> Bool {
    scalar != "\n" && scalar != "\t" && CharacterSet.controlCharacters.contains(scalar)
  }
}

public struct DispatchAbandonInput: Codable, Sendable {
  public static let maximumReasonBytes = 32 * 1_024

  public let dispatchID: String
  public let reason: String

  enum CodingKeys: String, CodingKey {
    case dispatchID = "dispatch_id"
    case reason
  }

  public init(dispatchID: String, reason: String) {
    self.dispatchID = dispatchID
    self.reason = reason
  }

  public var validationErrorMessage: String? {
    CLIInputTextValidator.validateDispatchID(dispatchID, name: "--dispatch")
      ?? CLIInputTextValidator.validate(
        reason,
        name: "--reason",
        maximumBytes: Self.maximumReasonBytes
      )
  }
}

public enum AgentWaitMode: String, Codable, Sendable {
  case dispatch
  case condition
}

public enum AgentWaitCondition: String, Codable, CaseIterable, Sendable {
  case idle
  case blocked
  case changed
  case exit
}

public enum AgentWaitMinimumConfidence: String, Codable, CaseIterable, Sendable {
  case auto
  case exact
  case high
  case heuristic
}

public struct AgentWaitInput: Codable, Sendable {
  public static let defaultTimeoutSeconds = 600
  public static let maximumTimeoutSeconds = 600
  public static let maximumScreenLines = 200

  public let mode: AgentWaitMode
  public let dispatchID: String?
  public let pane: String?
  public let condition: AgentWaitCondition?
  public let timeoutSeconds: Int
  public let minimumConfidence: AgentWaitMinimumConfidence?
  public let includeScreenLines: Int?

  enum CodingKeys: String, CodingKey {
    case mode
    case dispatchID = "dispatch_id"
    case pane
    case condition
    case timeoutSeconds = "timeout_seconds"
    case minimumConfidence = "minimum_confidence"
    case includeScreenLines = "include_screen_lines"
  }

  public init(
    mode: AgentWaitMode,
    dispatchID: String? = nil,
    pane: String? = nil,
    condition: AgentWaitCondition? = nil,
    timeoutSeconds: Int = Self.defaultTimeoutSeconds,
    minimumConfidence: AgentWaitMinimumConfidence? = nil,
    includeScreenLines: Int? = nil
  ) {
    self.mode = mode
    self.dispatchID = dispatchID
    self.pane = pane
    self.condition = condition
    self.timeoutSeconds = timeoutSeconds
    self.minimumConfidence = minimumConfidence
    self.includeScreenLines = includeScreenLines
  }
}

private enum CLIInputTextValidator {
  static func validateDispatchID(_ value: String, name: String) -> String? {
    validate(value, name: name, maximumBytes: 256)
  }

  static func validate(_ value: String, name: String, maximumBytes: Int, controlError: String? = nil) -> String? {
    guard !value.isEmpty else { return "\(name) must not be empty." }
    guard value.utf8.count <= maximumBytes else {
      return "\(name) must be at most \(maximumBytes) UTF-8 bytes."
    }
    guard !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
      return controlError ?? "\(name) must not contain control characters."
    }
    return nil
  }
}

nonisolated public enum AgentSignalEvent: String, Codable, CaseIterable, Hashable, Sendable {
  case turnEnded = "turn-ended"
  case needsInput = "needs-input"
  case sessionStart = "session-start"
  case sessionEnd = "session-end"
  case progress
}

nonisolated public struct AgentSignalInput: Codable, Sendable {
  public static let maximumSessionIDBytes = 256
  public static let maximumOriginBytes = 256
  public static let maximumDetailBytes = 32 * 1_024

  public let event: AgentSignalEvent
  public let progress: Int?
  public let origin: String?
  public let sessionID: String?
  public let detail: String?

  enum CodingKeys: String, CodingKey {
    case event
    case progress
    case origin
    case sessionID = "session_id"
    case detail
  }

  public init(
    event: AgentSignalEvent,
    progress: Int? = nil,
    origin: String? = nil,
    sessionID: String? = nil,
    detail: String? = nil
  ) {
    self.event = event
    self.progress = progress
    self.origin = origin
    self.sessionID = sessionID
    self.detail = detail
  }

  public var validationErrorMessage: String? {
    if event != .progress, progress != nil {
      return "--progress is only valid with the 'progress' event."
    }
    if let progress, !(0...100).contains(progress) {
      return "--progress must be between 0 and 100."
    }
    if let message = Self.validateText(
      sessionID,
      name: "--session",
      maximumBytes: Self.maximumSessionIDBytes
    ) {
      return message
    }
    if let message = Self.validateText(
      origin,
      name: "--origin",
      maximumBytes: Self.maximumOriginBytes
    ) {
      return message
    }
    return Self.validateText(
      detail,
      name: "--detail",
      maximumBytes: Self.maximumDetailBytes
    )
  }

  private static func validateText(_ value: String?, name: String, maximumBytes: Int) -> String? {
    guard let value else { return nil }
    guard !value.isEmpty else { return "\(name) must not be empty." }
    guard value.utf8.count <= maximumBytes else {
      return "\(name) must be at most \(maximumBytes) UTF-8 bytes."
    }
    guard !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
      return "\(name) must not contain control characters."
    }
    return nil
  }
}

public struct ProfilesInput: Codable, Sendable {
  public init() {}
}

/// `projects suggest` (docs-ai 099).
public struct ProjectsSuggestInput: Codable, Sendable, Equatable {
  public init() {}
}

/// `folders list` (docs-ai 099). Without `path`, the home folder.
public struct FoldersListInput: Codable, Sendable, Equatable {
  /// An absolute path.
  public let path: String?

  public init(path: String? = nil) {
    self.path = path
  }
}

/// `projects resolve` (docs-ai 099): the project that a folder would make. It changes
/// nothing.
public struct ProjectsResolveInput: Codable, Sendable, Equatable {
  /// An absolute path.
  public let path: String

  public init(path: String) {
    self.path = path
  }
}

/// `projects add` (docs-ai 099): adds a folder as a project in the background. The selection,
/// the focus and the front window of the Mac stay as they are.
public struct ProjectsAddInput: Codable, Sendable, Equatable {
  /// An absolute path.
  public let path: String
  /// The `root` that `projects resolve` returned. When the folder makes another root now,
  /// nothing is added and the error is `PROJECT_TARGET_CHANGED`.
  public let expectedRoot: String?

  public init(path: String, expectedRoot: String? = nil) {
    self.path = path
    self.expectedRoot = expectedRoot
  }

  private enum CodingKeys: String, CodingKey {
    case path
    case expectedRoot = "expected_root"
  }
}

/// `worktree create` (docs-ai 013.003): creates a worktree in the background. The selection,
/// the focus and the front window of the Mac stay as they are.
public struct WorktreeCreateInput: Codable, Sendable, Equatable {
  /// A repository id, path or name, or the id, path or name of one of its worktrees.
  public let repository: String
  /// The branch of the new worktree. Absent: Prowl makes a name.
  public let branch: String?
  /// The ref that the branch starts at. Absent: the base ref of the repository settings.
  public let base: String?
  /// True fetches the remote of the base ref first. False leaves the fetch to the setting of
  /// the Mac.
  public let fetch: Bool

  public init(repository: String, branch: String? = nil, base: String? = nil, fetch: Bool = false) {
    self.repository = repository
    self.branch = branch
    self.base = base
    self.fetch = fetch
  }

  private enum CodingKeys: String, CodingKey {
    case repository, branch, base, fetch
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    repository = try container.decode(String.self, forKey: .repository)
    branch = try container.decodeIfPresent(String.self, forKey: .branch)
    base = try container.decodeIfPresent(String.self, forKey: .base)
    fetch = try container.decodeIfPresent(Bool.self, forKey: .fetch) ?? false
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(repository, forKey: .repository)
    try container.encodeIfPresent(branch, forKey: .branch)
    try container.encodeIfPresent(base, forKey: .base)
    if fetch { try container.encode(true, forKey: .fetch) }
  }
}

/// `worktree archive` (docs-ai 013.003): archives a worktree in the background.
public struct WorktreeArchiveInput: Codable, Sendable, Equatable {
  /// A worktree id, path or name.
  public let worktree: String
  /// True archives also when the worktree has terminal work that Prowl protects: the
  /// archive closes it.
  public let force: Bool

  public init(worktree: String, force: Bool = false) {
    self.worktree = worktree
    self.force = force
  }

  private enum CodingKeys: String, CodingKey {
    case worktree, force
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    worktree = try container.decode(String.self, forKey: .worktree)
    force = try container.decodeIfPresent(Bool.self, forKey: .force) ?? false
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(worktree, forKey: .worktree)
    if force { try container.encode(true, forKey: .force) }
  }
}

/// `worktree list` (docs-ai 013.003): lists the worktrees of the loaded Git repositories.
public struct WorktreeListInput: Codable, Sendable, Equatable {
  /// A repository id, path or name, or the id, path or name of one of its worktrees. Nil
  /// lists each loaded Git repository.
  public let repository: String?
  /// True lists also the archived worktrees.
  public let includeArchived: Bool

  public init(repository: String? = nil, includeArchived: Bool = false) {
    self.repository = repository
    self.includeArchived = includeArchived
  }

  private enum CodingKeys: String, CodingKey {
    case repository
    case includeArchived = "include_archived"
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    repository = try container.decodeIfPresent(String.self, forKey: .repository)
    includeArchived = try container.decodeIfPresent(Bool.self, forKey: .includeArchived) ?? false
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encodeIfPresent(repository, forKey: .repository)
    if includeArchived { try container.encode(true, forKey: .includeArchived) }
  }
}

public struct ProfilesRuntimesInput: Codable, Sendable {
  public init() {}
}

/// `profiles add` (docs-ai 099): a new Agent Profile from fields, or a duplicate of a stored
/// one. The caller makes `id`, so a repeat of the request returns the stored Profile.
public struct ProfilesAddInput: Codable, Sendable, Equatable {
  public let id: String
  public let name: String?
  /// Required without `duplicateOf`. With it, absent or the runtime of the source.
  public let runtime: String?
  public let model: String?
  public let reasoningEffort: String?
  public let executionMode: String?
  /// Trust Project Folders (docs-ai 103/007). Nil means "not given".
  public let trustProjectFolders: Bool?
  /// The UUID of the Profile to copy. The copy keeps the fields this input does not carry,
  /// except Dedicated Home.
  public let duplicateOf: String?
  /// The `revision` of the source that the caller saw. Required with `duplicateOf`.
  public let sourceRevision: String?
  public let confirmUnrestricted: Bool

  public init(
    id: String,
    name: String? = nil,
    runtime: String? = nil,
    model: String? = nil,
    reasoningEffort: String? = nil,
    executionMode: String? = nil,
    trustProjectFolders: Bool? = nil,
    duplicateOf: String? = nil,
    sourceRevision: String? = nil,
    confirmUnrestricted: Bool = false
  ) {
    self.id = id
    self.name = name
    self.runtime = runtime
    self.model = model
    self.reasoningEffort = reasoningEffort
    self.executionMode = executionMode
    self.trustProjectFolders = trustProjectFolders
    self.duplicateOf = duplicateOf
    self.sourceRevision = sourceRevision
    self.confirmUnrestricted = confirmUnrestricted
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, runtime, model
    case reasoningEffort = "reasoning_effort"
    case executionMode = "execution_mode"
    case trustProjectFolders = "trust_project_folders"
    case duplicateOf = "duplicate_of"
    case sourceRevision = "source_revision"
    case confirmUnrestricted = "confirm_unrestricted"
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    name = try container.decodeIfPresent(String.self, forKey: .name)
    runtime = try container.decodeIfPresent(String.self, forKey: .runtime)
    model = try container.decodeIfPresent(String.self, forKey: .model)
    reasoningEffort = try container.decodeIfPresent(String.self, forKey: .reasoningEffort)
    executionMode = try container.decodeIfPresent(String.self, forKey: .executionMode)
    trustProjectFolders = try container.decodeIfPresent(Bool.self, forKey: .trustProjectFolders)
    duplicateOf = try container.decodeIfPresent(String.self, forKey: .duplicateOf)
    sourceRevision = try container.decodeIfPresent(String.self, forKey: .sourceRevision)
    confirmUnrestricted = try container.decodeIfPresent(Bool.self, forKey: .confirmUnrestricted) ?? false
  }
}

/// `profiles update` (docs-ai 099): changes only the fields that are present. An empty
/// `model` or `reasoningEffort` clears the field, which means the default of the runtime.
public struct ProfilesUpdateInput: Codable, Sendable, Equatable {
  public let id: String
  /// The `revision` of the Profile that the caller saw.
  public let baseRevision: String
  public let name: String?
  public let model: String?
  public let reasoningEffort: String?
  public let executionMode: String?
  /// Trust Project Folders (docs-ai 103/007). Nil means "not given".
  public let trustProjectFolders: Bool?
  public let confirmUnrestricted: Bool

  public init(
    id: String,
    baseRevision: String,
    name: String? = nil,
    model: String? = nil,
    reasoningEffort: String? = nil,
    executionMode: String? = nil,
    trustProjectFolders: Bool? = nil,
    confirmUnrestricted: Bool = false
  ) {
    self.id = id
    self.baseRevision = baseRevision
    self.name = name
    self.model = model
    self.reasoningEffort = reasoningEffort
    self.executionMode = executionMode
    self.trustProjectFolders = trustProjectFolders
    self.confirmUnrestricted = confirmUnrestricted
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, model
    case baseRevision = "base_revision"
    case reasoningEffort = "reasoning_effort"
    case executionMode = "execution_mode"
    case trustProjectFolders = "trust_project_folders"
    case confirmUnrestricted = "confirm_unrestricted"
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    baseRevision = try container.decode(String.self, forKey: .baseRevision)
    name = try container.decodeIfPresent(String.self, forKey: .name)
    model = try container.decodeIfPresent(String.self, forKey: .model)
    reasoningEffort = try container.decodeIfPresent(String.self, forKey: .reasoningEffort)
    executionMode = try container.decodeIfPresent(String.self, forKey: .executionMode)
    trustProjectFolders = try container.decodeIfPresent(Bool.self, forKey: .trustProjectFolders)
    confirmUnrestricted = try container.decodeIfPresent(Bool.self, forKey: .confirmUnrestricted) ?? false
  }
}

public struct AgentReadInput: Codable, Sendable {
  public static let defaultMaxBytes = 1_024 * 1_024
  public static let maximumMaxBytes = 4 * 1_024 * 1_024

  public let pane: String
  public let maxBytes: Int
  public let resultOnly: Bool

  enum CodingKeys: String, CodingKey {
    case pane
    case maxBytes = "max_bytes"
    case resultOnly = "result_only"
  }

  public init(pane: String, maxBytes: Int = Self.defaultMaxBytes, resultOnly: Bool = false) {
    self.pane = pane
    self.maxBytes = maxBytes
    self.resultOnly = resultOnly
  }
}

public struct FocusInput: Codable, Sendable {
  public let selector: TargetSelector

  public init(selector: TargetSelector = .none) {
    self.selector = selector
  }
}

public enum InputSource: String, Codable, Sendable {
  case argv
  case stdin
}

public struct SendInput: Codable, Sendable {
  public let selector: TargetSelector
  public let text: String
  public let trailingEnter: Bool
  public let source: InputSource
  public let wait: Bool
  public let timeoutSeconds: Int?
  public let captureOutput: Bool

  enum CodingKeys: String, CodingKey {
    case selector
    case text
    case trailingEnter = "trailing_enter"
    case source
    case wait
    case timeoutSeconds = "timeout_seconds"
    case captureOutput = "capture_output"
  }

  public init(
    selector: TargetSelector = .none,
    text: String,
    trailingEnter: Bool = true,
    source: InputSource = .argv,
    wait: Bool = true,
    timeoutSeconds: Int? = nil,
    captureOutput: Bool = false
  ) {
    self.selector = selector
    self.text = text
    self.trailingEnter = trailingEnter
    self.source = source
    self.wait = wait
    self.timeoutSeconds = timeoutSeconds
    self.captureOutput = captureOutput
  }
}

public struct KeyInput: Codable, Sendable {
  public let selector: TargetSelector
  /// The user's original token after trimming (for `requested.token` in response).
  public let rawToken: String
  /// The canonical normalized token (for execution and `key.normalized` in response).
  public let token: String
  public let repeatCount: Int

  enum CodingKeys: String, CodingKey {
    case selector
    case rawToken = "raw_token"
    case token
    case repeatCount = "repeat_count"
  }

  public init(
    selector: TargetSelector = .none,
    rawToken: String,
    token: String,
    repeatCount: Int = 1
  ) {
    self.selector = selector
    self.rawToken = rawToken
    self.token = token
    self.repeatCount = repeatCount
  }
}

public enum ReadInputSource: String, Codable, Sendable {
  case viewport
  case detection
}

public struct ReadInput: Codable, Sendable {
  public let selector: TargetSelector
  public let last: Int?
  /// The terminal buffer requested by the caller.
  public let source: ReadInputSource
  /// When true, the app re-reads the pane until its output stops changing before responding.
  public let waitStable: Bool
  /// Sampling interval in milliseconds while waiting for stable output (nil → app default).
  public let stableIntervalMs: Int?
  /// Output must stay unchanged for this many milliseconds to count as stable (nil → app default).
  public let stablePeriodMs: Int?
  /// Maximum seconds to keep waiting for stable output before returning the latest snapshot (nil → app default).
  public let waitTimeoutSeconds: Int?

  enum CodingKeys: String, CodingKey {
    case selector
    case last
    case source
    case waitStable
    case stableIntervalMs
    case stablePeriodMs
    case waitTimeoutSeconds
  }

  public init(
    selector: TargetSelector = .none,
    last: Int? = nil,
    source: ReadInputSource = .viewport,
    waitStable: Bool = false,
    stableIntervalMs: Int? = nil,
    stablePeriodMs: Int? = nil,
    waitTimeoutSeconds: Int? = nil
  ) {
    self.selector = selector
    self.last = last
    self.source = source
    self.waitStable = waitStable
    self.stableIntervalMs = stableIntervalMs
    self.stablePeriodMs = stablePeriodMs
    self.waitTimeoutSeconds = waitTimeoutSeconds
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.selector = try container.decodeIfPresent(TargetSelector.self, forKey: .selector) ?? .none
    self.last = try container.decodeIfPresent(Int.self, forKey: .last)
    self.source = try container.decodeIfPresent(ReadInputSource.self, forKey: .source) ?? .viewport
    self.waitStable = try container.decodeIfPresent(Bool.self, forKey: .waitStable) ?? false
    self.stableIntervalMs = try container.decodeIfPresent(Int.self, forKey: .stableIntervalMs)
    self.stablePeriodMs = try container.decodeIfPresent(Int.self, forKey: .stablePeriodMs)
    self.waitTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .waitTimeoutSeconds)
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(selector, forKey: .selector)
    try container.encodeIfPresent(last, forKey: .last)
    try container.encode(source, forKey: .source)
    try container.encode(waitStable, forKey: .waitStable)
    try container.encodeIfPresent(stableIntervalMs, forKey: .stableIntervalMs)
    try container.encodeIfPresent(stablePeriodMs, forKey: .stablePeriodMs)
    try container.encodeIfPresent(waitTimeoutSeconds, forKey: .waitTimeoutSeconds)
  }
}

public enum LifecycleResource: String, Codable, Sendable, Equatable {
  case tab
  case pane
}

public enum CreatePaneDirection: String, Codable, CaseIterable, Sendable, Equatable {
  case right
  case left
  case upward = "up"
  case down
}

public struct CreateLaunchInput: Codable, Sendable, Equatable {
  /// Keeps the surface-shell spawn and prompted child exec comfortably below
  /// macOS ARG_MAX, including the inherited environment and configured argv.
  public static let maximumPromptUTF8ByteCount = 256 * 1_024

  public let profile: String
  public let serves: String?
  public let notify: Bool?
  public let prompt: String?
  /// A person's kickoff, not automation: the prompt goes in as typed, with no dispatch receipt
  /// and no completion protocol. Only the Remote Mirror Host sets it; the CLI has no flag.
  public let interactive: Bool

  enum CodingKeys: String, CodingKey {
    case profile
    case prompt, serves, notify
    case interactive
  }

  public init(
    profile: String, prompt: String? = nil, interactive: Bool = false, serves: String? = nil, notify: Bool = false
  ) {
    self.profile = profile
    self.prompt = prompt
    self.serves = serves
    self.notify = notify ? true : nil
    self.interactive = interactive
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    profile = try container.decode(String.self, forKey: .profile)
    notify = try container.decodeIfPresent(Bool.self, forKey: .notify)
    serves = try container.decodeIfPresent(String.self, forKey: .serves)
    prompt = try container.decodeIfPresent(String.self, forKey: .prompt)
    interactive = try container.decodeIfPresent(Bool.self, forKey: .interactive) ?? false
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(profile, forKey: .profile)
    try container.encodeIfPresent(notify, forKey: .notify)
    try container.encodeIfPresent(serves, forKey: .serves)
    try container.encodeIfPresent(prompt, forKey: .prompt)
    // Absent unless set, so a CLI request encodes as it did before.
    if interactive { try container.encode(true, forKey: .interactive) }
  }
}

public struct CreateInput: Codable, Sendable {
  public let resource: LifecycleResource
  public let selector: TargetSelector
  public let path: String?
  public let direction: CreatePaneDirection?
  public let launch: CreateLaunchInput?
  public let background: Bool

  enum CodingKeys: String, CodingKey {
    case resource
    case selector
    case path
    case direction
    case launch
    case background
  }

  public init(
    resource: LifecycleResource,
    selector: TargetSelector,
    path: String? = nil,
    direction: CreatePaneDirection? = nil,
    launch: CreateLaunchInput? = nil,
    background: Bool = false
  ) {
    self.resource = resource
    self.selector = selector
    self.path = path
    self.direction = direction
    self.launch = launch
    self.background = background
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    resource = try container.decode(LifecycleResource.self, forKey: .resource)
    selector = try container.decode(TargetSelector.self, forKey: .selector)
    path = try container.decodeIfPresent(String.self, forKey: .path)
    direction = try container.decodeIfPresent(CreatePaneDirection.self, forKey: .direction)
    launch = try container.decodeIfPresent(CreateLaunchInput.self, forKey: .launch)
    background = try container.decodeIfPresent(Bool.self, forKey: .background) ?? false
  }
}

public struct CloseInput: Codable, Sendable {
  public let selector: TargetSelector
  public let force: Bool

  public init(selector: TargetSelector, force: Bool = false) {
    self.selector = selector
    self.force = force
  }
}

public enum CanvasAction: String, Codable, Sendable, CaseIterable {
  case show
  case hide
  case layout
  case fit
  case status
}

/// An automatic Canvas layout. The raw values are the CLI spelling.
public enum CanvasLayoutName: String, Codable, Sendable, CaseIterable {
  case arrange
  case organize
  case tile
}

public struct CanvasInput: Codable, Sendable {
  public let action: CanvasAction
  /// Required for `layout`; ignored otherwise.
  public let layout: CanvasLayoutName?
  /// For `layout` and `fit`: open Canvas first when it is hidden.
  public let show: Bool

  enum CodingKeys: String, CodingKey {
    case action
    case layout
    case show
  }

  public init(action: CanvasAction, layout: CanvasLayoutName? = nil, show: Bool = false) {
    self.action = action
    self.layout = layout
    self.show = show
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.action = try container.decode(CanvasAction.self, forKey: .action)
    self.layout = try container.decodeIfPresent(CanvasLayoutName.self, forKey: .layout)
    self.show = try container.decodeIfPresent(Bool.self, forKey: .show) ?? false
  }
}

public enum TabAction: String, Codable, Sendable {
  case create
  case close
}

public struct TabInput: Codable, Sendable {
  public let action: TabAction
  public let selector: TargetSelector
  public let path: String?
  public let force: Bool

  enum CodingKeys: String, CodingKey {
    case action
    case selector
    case path
    case force
  }

  public init(action: TabAction, selector: TargetSelector = .none, path: String? = nil, force: Bool = false) {
    self.action = action
    self.selector = selector
    self.path = path
    self.force = force
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.action = try container.decode(TabAction.self, forKey: .action)
    self.selector = try container.decode(TargetSelector.self, forKey: .selector)
    self.path = try container.decodeIfPresent(String.self, forKey: .path)
    self.force = try container.decodeIfPresent(Bool.self, forKey: .force) ?? false
  }
}

public enum PaneAction: String, Codable, Sendable {
  case close
}

public struct PaneInput: Codable, Sendable {
  public let action: PaneAction
  public let selector: TargetSelector
  public let force: Bool

  enum CodingKeys: String, CodingKey {
    case action
    case selector
    case force
  }

  public init(action: PaneAction, selector: TargetSelector = .none, force: Bool = false) {
    self.action = action
    self.selector = selector
    self.force = force
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.action = try container.decode(PaneAction.self, forKey: .action)
    self.selector = try container.decode(TargetSelector.self, forKey: .selector)
    self.force = try container.decodeIfPresent(Bool.self, forKey: .force) ?? false
  }
}

// MARK: - Workflow

nonisolated public enum WorkflowInputAction: String, Codable, Sendable {
  case read
  case list
  case run
  case status
  case deliver
  case cancel
}

/// The wire request for the workflow command family (docs-ai 063 B1/B3). Fields are
/// action-specific; the app handler ignores the ones that do not belong to `action`.
nonisolated public struct WorkflowInput: Codable, Sendable {
  public let action: WorkflowInputAction
  /// `list`: the worktree whose repo source is searched. `run`: the source pane (a workflow with a
  /// `current` role) or worktree. `.none` = the caller's pane, then the focused worktree (`list`).
  public let target: TargetSelector
  /// `run`: workflow id or unique name.
  public let workflow: String?
  public let invocation: Int?
  public let contentOffset: Int64?
  public let contentResource: String?
  public let testAction: String?
  public let actionInputs: [String: WorkflowJSONValue]?
  /// `run`: `<role>=<binding>` overrides (dsl-spec §9).
  public let roleBindings: [String]
  /// `run`: `<name>=<value>` inputs.
  public let inputValues: [String]
  /// `run`: step ids skipped at start.
  public let skippedSteps: [String]
  /// `status` / `cancel`: the run; `deliver`: the manual target together with `stepID`.
  public let runID: String?
  public let stepID: String?
  /// `deliver`: the delivered output body (already read by the CLI).
  public let body: String?
  public let verdict: String?
  /// `deliver` / `read`: `--token` or `$PROWL_WORKFLOW_TOKEN`. A resolved caller pane identifies
  /// the task and the token only correlates it; without a caller pane, the token of the waiting
  /// activation identifies the task (issue #911).
  public let token: String?
  /// `deliver`: deliver to the explicit target even when the caller pane belongs to another step.
  public let force: Bool

  public init(
    action: WorkflowInputAction = .list,
    target: TargetSelector = .none,
    workflow: String? = nil,
    invocation: Int? = nil,
    contentOffset: Int64? = nil,
    contentResource: String? = nil,
    testAction: String? = nil,
    actionInputs: [String: WorkflowJSONValue]? = nil,
    roleBindings: [String] = [],
    inputValues: [String] = [],
    skippedSteps: [String] = [],
    runID: String? = nil,
    stepID: String? = nil,
    body: String? = nil,
    verdict: String? = nil,
    token: String? = nil,
    force: Bool = false
  ) {
    self.action = action
    self.target = target
    self.workflow = workflow
    self.invocation = invocation
    self.contentOffset = contentOffset
    self.contentResource = contentResource
    self.testAction = testAction
    self.actionInputs = actionInputs
    self.roleBindings = roleBindings
    self.inputValues = inputValues
    self.skippedSteps = skippedSteps
    self.runID = runID
    self.stepID = stepID
    self.body = body
    self.verdict = verdict
    self.token = token
    self.force = force
  }
}
