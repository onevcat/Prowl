import Foundation

nonisolated struct MirrorCommandRequest: Codable, Equatable, Sendable {
  let requestID: UUID
  let request: Request

  struct Request: Codable, Equatable, Sendable {
    let output: String
    let command: Command
    init(command: Command) {
      output = "json"
      self.command = command
    }
  }

  enum Command: Codable, Equatable, Sendable {
    case list(Empty)
    case profiles(Empty)
    case create(Create)
    case agentsInput(Dispatch)
    case agentsDispatch(Dispatch)
    case send(MirrorShellInput)
    /// Answers the choice menu on the pane's screen (docs-ai 089 S4, capability `prompt-respond`).
    case promptRespond(PromptRespond)
    /// Presses keys in an agent pane: the Terminal key bar and Stop (docs-ai 089 S5,
    /// capability `agent-keys`). Only `AgentKeys.allowed` keys pass.
    case agentKeys(AgentKeys)
    /// What a Profile of each runtime can set (docs-ai 099, capability `profile-edit-v1`).
    case profilesRuntimes(Empty)
    /// Creates an Agent Profile on the Mac, from fields or as a duplicate (`profile-edit-v1`).
    case profilesAdd(ProfileAdd)
    /// Changes the given fields of one Agent Profile on the Mac (`profile-edit-v1`).
    case profilesUpdate(ProfileUpdate)
    /// Git repositories next to the Mac's projects, not yet added (docs-ai 099, capability
    /// `project-add-v1`).
    case projectsSuggest(SetupEmpty)
    /// The subfolders of one folder on the Mac (`project-add-v1`).
    case foldersList(FolderList)
    /// The project that a folder on the Mac would make; it changes nothing (`project-add-v1`).
    case projectsResolve(ProjectPath)
    /// Adds a folder on the Mac as a project, in the background (`project-add-v1`).
    case projectsAdd(ProjectAdd)

    var targetPaneID: UUID? {
      switch self {
      case .agentsInput(let input), .agentsDispatch(let input): UUID(uuidString: input.pane)
      case .send(let input): UUID(uuidString: input.selector.value)
      case .promptRespond(let answer): UUID(uuidString: answer.pane)
      case .agentKeys(let input): UUID(uuidString: input.pane)
      default: nil
      }
    }
  }

  struct AgentKeys: Codable, Equatable, Sendable {
    /// Navigation and control keys a TUI needs; no printable text, which goes through
    /// `agents.input` with its readiness checks.
    static let allowed: Set<String> = [
      "esc", "ctrl-c", "tab", "shift-tab", "up", "down", "left", "right", "enter",
    ]
    static let maximumCount = 8

    let pane: String
    let keys: [String]

    /// Control-C may end the agent, so it can only be the last key: nothing may follow it into
    /// the shell underneath (089 review S5-R3).
    var isAllowed: Bool {
      !keys.isEmpty && keys.count <= Self.maximumCount && keys.allSatisfy(Self.allowed.contains)
        && !keys.dropLast().contains("ctrl-c")
    }
  }

  struct PromptRespond: Codable, Equatable, Sendable {
    let pane: String
    /// The `prompt.opened` id the client saw; the Host refuses when the screen shows another.
    let prompt: String
    /// The choice id, the option's number on screen.
    let choice: String
  }

  struct Dispatch: Codable, Equatable, Sendable {
    let pane: String
    let prompt: String
    /// Nil (`refuse`) or `replace`: clear a draft in the agent's input box first (docs-ai 090).
    /// `DispatchInput` decodes it as `on_draft`.
    let onDraft: String?

    init(pane: String, prompt: String, onDraft: String? = nil) {
      self.pane = pane
      self.prompt = prompt
      self.onDraft = onDraft
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: MirrorDispatchCodingKeys.self)
      pane = try container.decode(String.self, forKey: .pane)
      prompt = try container.decode(String.self, forKey: .prompt)
      onDraft = try container.decodeIfPresent(String.self, forKey: .onDraft)
    }

    func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: MirrorDispatchCodingKeys.self)
      try container.encode(pane, forKey: .pane)
      try container.encode(prompt, forKey: .prompt)
      try container.encodeIfPresent(onDraft, forKey: .onDraft)
    }
  }

  /// The body of `profiles add`. The keys are the ones of the Mac's `ProfilesAddInput`; a body
  /// with any other key does not decode, so a client cannot believe that it set a field that
  /// stays on the Mac (Extra Arguments, environment values, Dedicated Home, icon, placement).
  struct ProfileAdd: Codable, Equatable, Sendable {
    /// A UUID the client makes. A repeat with the same ID returns the stored Profile.
    let id: String
    var name: String?
    var runtime: String?
    var model: String?
    var reasoningEffort: String?
    var executionMode: String?
    /// The UUID of the Profile to copy, with the `revision` the person saw.
    var duplicateOf: String?
    var sourceRevision: String?
    /// True after the person confirmed that the Profile runs unrestricted.
    var confirmUnrestricted: Bool?

    enum CodingKeys: String, CodingKey, CaseIterable {
      case id, name, runtime, model
      case reasoningEffort = "reasoning_effort"
      case executionMode = "execution_mode"
      case duplicateOf = "duplicate_of"
      case sourceRevision = "source_revision"
      case confirmUnrestricted = "confirm_unrestricted"
    }

    init(
      id: String, name: String? = nil, runtime: String? = nil, model: String? = nil,
      reasoningEffort: String? = nil, executionMode: String? = nil, duplicateOf: String? = nil,
      sourceRevision: String? = nil, confirmUnrestricted: Bool? = nil
    ) {
      self.id = id
      self.name = name
      self.runtime = runtime
      self.model = model
      self.reasoningEffort = reasoningEffort
      self.executionMode = executionMode
      self.duplicateOf = duplicateOf
      self.sourceRevision = sourceRevision
      self.confirmUnrestricted = confirmUnrestricted
    }

    init(from decoder: Decoder) throws {
      try MirrorSetupKeys.requireOnly(CodingKeys.allCases.map(\.rawValue), in: decoder)
      let container = try decoder.container(keyedBy: CodingKeys.self)
      id = try container.decode(String.self, forKey: .id)
      name = try container.decodeIfPresent(String.self, forKey: .name)
      runtime = try container.decodeIfPresent(String.self, forKey: .runtime)
      model = try container.decodeIfPresent(String.self, forKey: .model)
      reasoningEffort = try container.decodeIfPresent(String.self, forKey: .reasoningEffort)
      executionMode = try container.decodeIfPresent(String.self, forKey: .executionMode)
      duplicateOf = try container.decodeIfPresent(String.self, forKey: .duplicateOf)
      sourceRevision = try container.decodeIfPresent(String.self, forKey: .sourceRevision)
      confirmUnrestricted = try container.decodeIfPresent(Bool.self, forKey: .confirmUnrestricted)
    }
  }

  /// The body of `profiles update`: only the fields that are present change. An empty `model`
  /// or `reasoningEffort` clears the field. A body with any other key does not decode.
  struct ProfileUpdate: Codable, Equatable, Sendable {
    let id: String
    /// The `revision` of the Profile the person saw.
    let baseRevision: String
    var name: String?
    var model: String?
    var reasoningEffort: String?
    var executionMode: String?
    var confirmUnrestricted: Bool?

    enum CodingKeys: String, CodingKey, CaseIterable {
      case id, name, model
      case baseRevision = "base_revision"
      case reasoningEffort = "reasoning_effort"
      case executionMode = "execution_mode"
      case confirmUnrestricted = "confirm_unrestricted"
    }

    init(
      id: String, baseRevision: String, name: String? = nil, model: String? = nil,
      reasoningEffort: String? = nil, executionMode: String? = nil, confirmUnrestricted: Bool? = nil
    ) {
      self.id = id
      self.baseRevision = baseRevision
      self.name = name
      self.model = model
      self.reasoningEffort = reasoningEffort
      self.executionMode = executionMode
      self.confirmUnrestricted = confirmUnrestricted
    }

    init(from decoder: Decoder) throws {
      try MirrorSetupKeys.requireOnly(CodingKeys.allCases.map(\.rawValue), in: decoder)
      let container = try decoder.container(keyedBy: CodingKeys.self)
      id = try container.decode(String.self, forKey: .id)
      baseRevision = try container.decode(String.self, forKey: .baseRevision)
      name = try container.decodeIfPresent(String.self, forKey: .name)
      model = try container.decodeIfPresent(String.self, forKey: .model)
      reasoningEffort = try container.decodeIfPresent(String.self, forKey: .reasoningEffort)
      executionMode = try container.decodeIfPresent(String.self, forKey: .executionMode)
      confirmUnrestricted = try container.decodeIfPresent(Bool.self, forKey: .confirmUnrestricted)
    }
  }

  /// The body of `folders list`. Without `path`, the home folder of the Mac. A body with any
  /// other key does not decode.
  struct FolderList: Codable, Equatable, Sendable {
    /// An absolute path on the Mac.
    var path: String?

    enum CodingKeys: String, CodingKey, CaseIterable {
      case path
    }

    init(path: String? = nil) {
      self.path = path
    }

    init(from decoder: Decoder) throws {
      try MirrorSetupKeys.requireOnly(CodingKeys.allCases.map(\.rawValue), in: decoder)
      let container = try decoder.container(keyedBy: CodingKeys.self)
      path = try container.decodeIfPresent(String.self, forKey: .path)
    }
  }

  /// The body of `projects resolve`. A body with any other key does not decode.
  struct ProjectPath: Codable, Equatable, Sendable {
    /// An absolute path on the Mac.
    let path: String

    enum CodingKeys: String, CodingKey, CaseIterable {
      case path
    }

    init(path: String) {
      self.path = path
    }

    init(from decoder: Decoder) throws {
      try MirrorSetupKeys.requireOnly(CodingKeys.allCases.map(\.rawValue), in: decoder)
      let container = try decoder.container(keyedBy: CodingKeys.self)
      path = try container.decode(String.self, forKey: .path)
    }
  }

  /// The body of `projects add`. A remote add always carries the `root` that
  /// `projects resolve` returned, so the person confirmed the project that is added. A body
  /// with any other key does not decode.
  struct ProjectAdd: Codable, Equatable, Sendable {
    /// An absolute path on the Mac.
    let path: String
    let expectedRoot: String

    enum CodingKeys: String, CodingKey, CaseIterable {
      case path
      case expectedRoot = "expected_root"
    }

    init(path: String, expectedRoot: String) {
      self.path = path
      self.expectedRoot = expectedRoot
    }

    init(from decoder: Decoder) throws {
      try MirrorSetupKeys.requireOnly(CodingKeys.allCases.map(\.rawValue), in: decoder)
      let container = try decoder.container(keyedBy: CodingKeys.self)
      path = try container.decode(String.self, forKey: .path)
      expectedRoot = try container.decode(String.self, forKey: .expectedRoot)
    }
  }

  struct Empty: Codable, Equatable, Sendable {}
  /// The empty body of a setup command (docs-ai 099): unlike `Empty`, which older commands
  /// keep, a key in it does not decode.
  struct SetupEmpty: Codable, Equatable, Sendable {
    init() {}

    init(from decoder: Decoder) throws {
      try MirrorSetupKeys.requireOnly([], in: decoder)
    }
  }

  struct Create: Codable, Equatable, Sendable {
    let resource: String
    let selector: Selector
    let launch: Launch?
    let background: Bool
    init(worktreeID: String) {
      resource = "tab"
      selector = .worktree(worktreeID)
      launch = nil
      background = true
    }
    init(worktreeID: String, profileID: String, prompt: String?) {
      resource = "tab"
      selector = .worktree(worktreeID)
      launch = Launch(profile: profileID, prompt: prompt)
      background = true
    }
  }
  enum Selector: Codable, Equatable, Sendable { case worktree(String) }
  struct Launch: Codable, Equatable, Sendable {
    let profile: String
    let prompt: String?
  }
}

private enum MirrorDispatchCodingKeys: String, CodingKey {
  case pane, prompt
  case onDraft = "on_draft"
}

/// A setup body (docs-ai 099) names every key it accepts. A key outside that list is an
/// invalid payload, as the wire contract says for a missing required field.
nonisolated enum MirrorSetupKeys {
  private struct AnyKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
  }

  static func requireOnly(_ allowed: [String], in decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: AnyKey.self)
    if let unknown = container.allKeys.first(where: { !allowed.contains($0.stringValue) }) {
      throw DecodingError.dataCorruptedError(
        forKey: unknown, in: container, debugDescription: "Key is not part of this setup command.")
    }
  }
}

nonisolated struct MirrorCommandResponse: Codable, Sendable {
  let requestID: UUID
  let response: MirrorJSON
}

/// Inline CLI JSON, without a dependency on the macOS command implementation.
nonisolated enum MirrorJSON: Codable, Equatable, Sendable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([MirrorJSON])
  case object([String: MirrorJSON])

  init(from decoder: Decoder) throws {
    let value = try decoder.singleValueContainer()
    if value.decodeNil() {
      self = .null
    } else if let decoded = try? value.decode(Bool.self) {
      self = .bool(decoded)
    } else if let decoded = try? value.decode(Double.self) {
      self = .number(decoded)
    } else if let decoded = try? value.decode(String.self) {
      self = .string(decoded)
    } else if let decoded = try? value.decode([MirrorJSON].self) {
      self = .array(decoded)
    } else {
      self = .object(try value.decode([String: MirrorJSON].self))
    }
  }

  func encode(to encoder: Encoder) throws {
    var value = encoder.singleValueContainer()
    switch self {
    case .null: try value.encodeNil()
    case .bool(let item): try value.encode(item)
    case .number(let item): try value.encode(item)
    case .string(let item): try value.encode(item)
    case .array(let item): try value.encode(item)
    case .object(let item): try value.encode(item)
    }
  }

  func decode<T: Decodable>(_ type: T.Type) throws -> T {
    try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
  }
}

nonisolated struct MirrorShellInput: Codable, Equatable, Sendable {
  enum PaneSelector: Codable, Equatable, Sendable {
    case pane(String)
    var value: String {
      switch self {
      case .pane(let value): value
      }
    }
  }
  let selector: PaneSelector
  let text: String
  let trailingEnter: Bool
  let source: String
  let wait: Bool
  let captureOutput: Bool
  enum CodingKeys: String, CodingKey {
    case selector, text, source, wait
    case trailingEnter = "trailing_enter"
    case captureOutput = "capture_output"
  }
  init(pane: UUID, text: String) {
    selector = .pane(pane.uuidString)
    self.text = text
    trailingEnter = true
    source = "argv"
    wait = false
    captureOutput = false
  }
}
