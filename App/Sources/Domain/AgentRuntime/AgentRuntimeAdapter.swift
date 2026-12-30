import Foundation
import ProwlCLIShared

nonisolated struct AgentSignalHookCapability: Equatable, Sendable {
  let runtime: AgentNativeHookRuntime
  let nativeEvents: [String: AgentSignalEvent]
  let coveredEvents: [AgentSignalEvent]

  init(runtime: AgentNativeHookRuntime, nativeEvents: [String: AgentSignalEvent]) {
    self.runtime = runtime
    self.nativeEvents = nativeEvents
    self.coveredEvents = Array(Set(nativeEvents.values)).sorted { $0.rawValue < $1.rawValue }
  }
}

/// Interactive and headless launch behavior for one supported runtime.
/// Handoff briefing is authored by the live source agent and does not resume
/// native sessions through this adapter boundary (docs-ai 055).
nonisolated protocol AgentRuntimeAdapter: Sendable {
  var runtime: AgentProfileRuntime { get }
  var displayName: String { get }
  var supportsModelSelection: Bool { get }
  var supportsReasoningEffort: Bool { get }
  /// Empty when the runtime cannot represent both persisted modes honestly.
  /// Adapters exposing the picker must render every listed mode, including
  /// inverse guarded flags for CLIs whose default is auto-approved.
  var executionModeOptions: [AgentExecutionMode] { get }
  /// The verified way to make the runtime trust its launch folder for one process (docs-ai
  /// 103/007). Nil when the runtime has none: a Profile of it cannot turn on Trust Project
  /// Folders.
  var projectTrust: AgentProjectTrustMapping? { get }
  var accountIsolation: AgentProfileHomeRelocation? { get }
  var signalHooks: AgentSignalHookCapability? { get }
  /// The option that adds the text of a file to the system prompt. Such text stays after a context
  /// compaction. Nil when the runtime has none.
  var systemPromptFileOption: String? { get }
  /// The arguments that let the agent run these shell commands, each with any arguments, without a question. They
  /// count for one process, so a resume needs them again. Empty when the runtime has no such rule.
  func allowanceArguments(for commands: [String]) -> [String]
  var reasoningEffortSuggestions: [String] { get }
  var modelSuggestions: [String] { get }

  func observe(arguments: [String]) -> AgentLaunchObservation
  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation
}

nonisolated extension AgentRuntimeAdapter {
  var supportsAccountIsolation: Bool { accountIsolation != nil }
  var accountHomeEnvironmentVariable: String? { accountIsolation?.environmentVariable }
  var supportsModelSelection: Bool { false }
  var supportsReasoningEffort: Bool { false }
  var executionModeOptions: [AgentExecutionMode] { [] }
  var projectTrust: AgentProjectTrustMapping? { nil }
  var accountIsolation: AgentProfileHomeRelocation? { nil }
  var signalHooks: AgentSignalHookCapability? { nil }
  var systemPromptFileOption: String? { nil }
  func allowanceArguments(for commands: [String]) -> [String] { [] }
  var reasoningEffortSuggestions: [String] { [] }
  var modelSuggestions: [String] { [] }

  /// User arguments remain last-wins for ordinary options. A managed home is
  /// appended after them because account binding is an identity invariant:
  /// extra arguments must not silently redirect state outside the UUID home.
  func finalizedOptions(_ generated: [String], request: AgentStartRequest) -> [String] {
    var options = generated + request.configuration.extraArguments
    if let file = request.systemPromptFile, let option = systemPromptFileOption {
      options += [option, AgentProfileLaunchPlanner.pathString(file)]
    }
    if !request.allowedCommands.isEmpty { options += allowanceArguments(for: request.allowedCommands) }
    if let home = request.dedicatedHome, let accountIsolation {
      options += accountIsolation.arguments(for: home)
    }
    return options
  }
}

/// One path-valued CLI option in a managed-home relocation contract.
nonisolated struct AgentProfileHomePathArgument: Equatable, Sendable {
  let option: String
  /// Empty means the managed home itself; otherwise a child path.
  let relativePath: String
}

/// Verified full-state relocation for a runtime. Environment and CLI-argument
/// mechanisms share one model so the planner, editor, cleanup, and session
/// resolver agree on the same managed root (docs-ai 055).
nonisolated struct AgentProfileHomeRelocation: Equatable, Sendable {
  let environmentVariable: String?
  let pathArguments: [AgentProfileHomePathArgument]
  let sessionRootRelativePath: String
  let reservedEnvironmentVariables: Set<String>

  init(
    environmentVariable: String? = nil,
    pathArguments: [AgentProfileHomePathArgument] = [],
    sessionRootRelativePath: String = "",
    reservedEnvironmentVariables: Set<String> = []
  ) {
    self.environmentVariable = environmentVariable
    self.pathArguments = pathArguments
    self.sessionRootRelativePath = sessionRootRelativePath
    self.reservedEnvironmentVariables = reservedEnvironmentVariables.union(
      environmentVariable.map { [$0] } ?? []
    )
  }

  func arguments(for home: URL) -> [String] {
    pathArguments.flatMap { argument in
      let url =
        argument.relativePath.isEmpty
        ? home
        : home.appending(path: argument.relativePath, directoryHint: .isDirectory)
      return [argument.option, AgentProfileLaunchPlanner.pathString(url)]
    }
  }

  func sessionConfigRoot(for home: URL) -> URL {
    guard !sessionRootRelativePath.isEmpty else { return home }
    return home.appending(path: sessionRootRelativePath, directoryHint: .isDirectory)
  }
}

/// The arguments that make a runtime trust its launch folder for one process (docs-ai 103/007).
/// The arguments must be accepted before any other argument: the launch boundary inserts them
/// first, after it knows the launch folder.
nonisolated struct AgentProjectTrustMapping: Equatable, Sendable {
  let arguments: [String]
  /// The first version of the runtime that accepts `arguments`. Prowl does not test the
  /// installed version; the editor names this one.
  let minimumVersion: String
}

nonisolated enum AgentExecutionMode: String, Codable, CaseIterable, Equatable, Identifiable, Sendable {
  case standard
  case unrestricted

  var id: String { rawValue }

  var title: String {
    switch self {
    case .standard: "Standard"
    case .unrestricted: "Unrestricted"
    }
  }
}

/// How an agent process should begin. An empty prompt sentinel is forbidden by
/// construction: interactive-with-no-prompt and prompted starts are distinct
/// CLI semantics (docs-ai 053).
nonisolated enum AgentStartIntent: Equatable, Sendable {
  case interactive
  case prompt(String)
  case headless(String)
  /// Starts the native session again, with no prompt (docs-ai 103 A6a). Only runtimes with a
  /// verified resume form render it; the others throw `unsupportedStartIntent`.
  case resume(sessionID: String)

  var promptText: String? {
    switch self {
    case .interactive, .resume: nil
    case .prompt(let prompt), .headless(let prompt): prompt
    }
  }
}

nonisolated struct AgentLaunchConfiguration: Codable, Equatable, Sendable {
  var model: String?
  var executionMode: AgentExecutionMode
  var reasoningEffort: String?
  /// Literal argv tokens appended after adapter-generated options (last-wins)
  /// and before managed-home arguments and any positional prompt.
  var extraArguments: [String]

  init(
    model: String? = nil,
    executionMode: AgentExecutionMode = .standard,
    reasoningEffort: String? = nil,
    extraArguments: [String] = []
  ) {
    self.model = model
    self.executionMode = executionMode
    self.reasoningEffort = reasoningEffort
    self.extraArguments = extraArguments
  }

  private enum CodingKeys: String, CodingKey {
    case model, executionMode, reasoningEffort, extraArguments
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    model = try container.decodeIfPresent(String.self, forKey: .model)
    executionMode =
      try container.decodeIfPresent(AgentExecutionMode.self, forKey: .executionMode) ?? .standard
    reasoningEffort = try container.decodeIfPresent(String.self, forKey: .reasoningEffort)
    extraArguments = try container.decodeIfPresent([String].self, forKey: .extraArguments) ?? []
  }
}

/// Options observed from a live agent process. Nil denotes an unknown effective
/// setting, never an inferred safe default from the absence of an argv flag.
nonisolated struct AgentLaunchObservation: Equatable, Sendable {
  let model: String?
  let executionMode: AgentExecutionMode?

  init(model: String? = nil, executionMode: AgentExecutionMode? = nil) {
    self.model = model
    self.executionMode = executionMode
  }
}

nonisolated struct AgentStartRequest: Equatable, Sendable {
  let runtime: AgentProfileRuntime
  let intent: AgentStartIntent
  let configuration: AgentLaunchConfiguration
  /// Set only by Agent Profile planning. Handoff and ordinary starts are pure
  /// invocations and therefore leave this nil.
  let dedicatedHome: URL?
  /// Only a runtime with `systemPromptFileOption` uses it.
  let systemPromptFile: URL?
  /// Only a runtime with `allowanceArguments` uses them.
  let allowedCommands: [String]

  var agent: DetectedAgent { runtime.agent }

  init(
    runtime: AgentProfileRuntime,
    intent: AgentStartIntent,
    configuration: AgentLaunchConfiguration = .init(),
    dedicatedHome: URL? = nil,
    systemPromptFile: URL? = nil,
    allowedCommands: [String] = []
  ) {
    self.runtime = runtime
    self.intent = intent
    self.configuration = configuration
    self.dedicatedHome = dedicatedHome
    self.systemPromptFile = systemPromptFile
    self.allowedCommands = allowedCommands
  }

  init(
    agent: DetectedAgent,
    intent: AgentStartIntent,
    configuration: AgentLaunchConfiguration = .init()
  ) {
    self.init(runtime: AgentProfileRuntime(agent: agent), intent: intent, configuration: configuration)
  }
}

nonisolated struct AgentInvocation: Equatable, Sendable {
  let executable: String
  let arguments: [String]

  init(executable: String, arguments: [String]) {
    self.executable = executable
    self.arguments = arguments
  }

  var terminalInput: String {
    terminalInput(replacingArgumentsWithEnvironmentVariables: [:])
  }

  /// Profile plans can carry arbitrary argv values through the surface
  /// environment instead of typing them into a canonical PTY. The logical
  /// invocation retains the real values while shell rendering substitutes
  /// quoted variable references at the declared indexes.
  func terminalInput(
    replacingArgumentsWithEnvironmentVariables replacements: [Int: String]
  ) -> String {
    var tokens = arguments.map(Self.shellQuote)
    for (index, variable) in replacements where tokens.indices.contains(index) {
      tokens[index] = "\"$\(variable)\""
    }
    return ([Self.shellQuote(executable)] + tokens).joined(separator: " ")
  }

  func terminalInput(replacingFinalArgumentWithEnvironmentVariable variable: String?) -> String {
    guard let variable, !arguments.isEmpty else { return terminalInput }
    return terminalInput(
      replacingArgumentsWithEnvironmentVariables: [arguments.index(before: arguments.endIndex): variable]
    )
  }

  static func shellQuote(_ argument: String) -> String {
    "'" + argument.replacing("'", with: "'\"'\"'") + "'"
  }
}

nonisolated enum AgentRuntimeError: Error, Equatable, Sendable {
  case unsupportedAgent(DetectedAgent)
  case unsupportedStartIntent(AgentProfileRuntime, AgentStartIntent)
}

extension AgentProfileRuntime {
  // An exhaustive switch makes a new agent fail to compile until it is mapped.
  fileprivate nonisolated var adapter: any AgentRuntimeAdapter {
    switch self {
    case .claude: ClaudeCodeRuntimeAdapter()
    case .codex: CodexRuntimeAdapter()
    case .gemini: GeminiRuntimeAdapter()
    case .cursor: CursorRuntimeAdapter()
    case .cline: ClineRuntimeAdapter()
    case .opencode: OpenCodeRuntimeAdapter()
    case .copilot: CopilotRuntimeAdapter()
    case .kimi: KimiRuntimeAdapter()
    case .droid: DroidRuntimeAdapter()
    case .devin: DevinRuntimeAdapter()
    case .amp: AmpRuntimeAdapter()
    case .qoder: QoderRuntimeAdapter()
    case .qwen: QwenRuntimeAdapter()
    case .grok: GrokRuntimeAdapter()
    case .antigravity: AntigravityRuntimeAdapter()
    #if DEBUG
      case .stub: StubRuntimeAdapter()
    #endif
    case .trae: TraeRuntimeAdapter()
    case .pi: PiRuntimeAdapter()
    case .omp: OMPRuntimeAdapter()
    }
  }
}

nonisolated enum AgentRuntimeAdapterRegistry {
  static func profileAdapter(for runtime: AgentProfileRuntime) -> (any AgentRuntimeAdapter)? {
    runtime.adapter
  }

  /// Canonical launch adapter for one detected runtime.
  static func adapter(for agent: DetectedAgent) -> (any AgentRuntimeAdapter)? {
    profileAdapter(for: AgentProfileRuntime(agent: agent))
  }

  static var launchableAgents: [DetectedAgent] {
    DetectedAgent.allCases.filter { adapter(for: $0) != nil }
  }

  static func displayName(for runtime: AgentProfileRuntime) -> String {
    profileAdapter(for: runtime)?.displayName ?? runtime.rawValue
  }

  static func displayName(for agent: DetectedAgent) -> String {
    adapter(for: agent)?.displayName ?? agent.displayName
  }

  static func canStart(_ agent: DetectedAgent) -> Bool {
    adapter(for: agent) != nil
  }

  static func observe(runtime: AgentProfileRuntime, arguments: [String]) -> AgentLaunchObservation {
    profileAdapter(for: runtime)?.observe(arguments: arguments) ?? .init()
  }

  static func observe(agent: DetectedAgent, arguments: [String]) -> AgentLaunchObservation {
    return adapter(for: agent)?.observe(arguments: arguments) ?? .init()
  }

  static func inheritedConfiguration(
    from sourceAgent: DetectedAgent,
    observation: AgentLaunchObservation?,
    to destinationAgent: DetectedAgent
  ) -> AgentLaunchConfiguration {
    AgentLaunchConfiguration(
      model: sourceAgent == destinationAgent ? observation?.model : nil,
      executionMode: observation?.executionMode ?? .standard
    )
  }

  static func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    guard let adapter = profileAdapter(for: request.runtime) else {
      throw AgentRuntimeError.unsupportedAgent(request.agent)
    }
    return try adapter.makeStartInvocation(request)
  }

  /// Whether the runtime has a resume form (docs-ai 103 A6a). Probes the adapter, which throws
  /// `unsupportedStartIntent` for a runtime without one.
  static func canResume(_ runtime: AgentProfileRuntime) -> Bool {
    (try? makeStartInvocation(AgentStartRequest(runtime: runtime, intent: .resume(sessionID: "probe")))) != nil
  }

}

// MARK: - Launch adapters

nonisolated private struct CodexRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .codex
  let displayName = "Codex"
  let supportsModelSelection = true
  let supportsReasoningEffort = true
  let executionModeOptions = AgentExecutionMode.allCases
  let accountIsolation: AgentProfileHomeRelocation? = AgentProfileHomeRelocation(environmentVariable: "CODEX_HOME")
  let signalHooks: AgentSignalHookCapability? = AgentSignalHookCapability(
    runtime: .codex,
    nativeEvents: AgentNativeHookDecoder.nativeEvents(for: .codex)
  )
  let reasoningEffortSuggestions = ["low", "medium", "high", "xhigh", "max", "ultra"]
  let modelSuggestions = [
    "gpt-6.2-sol",
    "gpt-6.2-astra",
    "gpt-6.1-terra",
    "gpt-6.1-sol",
    "gpt-6-astra",
    "gpt-6-sol",
    "gpt-6-luna",
    "gpt-5.6-sol",
    "gpt-5.6-terra",
    "gpt-5.6-luna",
  ]

  func observe(arguments: [String]) -> AgentLaunchObservation {
    AgentLaunchObservation(
      model: arguments.optionValue(long: "--model", short: "-m"),
      executionMode: arguments.containsAny("--dangerously-bypass-approvals-and-sandbox", "--yolo")
        ? .unrestricted : nil
    )
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if let effort = request.configuration.reasoningEffort {
      generated += ["-c", "model_reasoning_effort=\(effort)"]
    }
    if request.configuration.executionMode == .unrestricted {
      generated.append("--dangerously-bypass-approvals-and-sandbox")
    }
    // Codex opens the session only after the person answers the update prompt, and nobody may look at
    // the pane of a resume. Codex uses the last value of a key, so a value in the Profile wins.
    if case .resume = request.intent { generated += ["-c", "check_for_update_on_startup=false"] }
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "codex", arguments: options)
    case .prompt(let prompt): AgentInvocation(executable: "codex", arguments: options + [prompt])
    case .headless(let prompt): AgentInvocation(executable: "codex", arguments: ["exec"] + options + [prompt])
    // The options of `codex resume` follow the subcommand (docs-ai 103.011, Spike 2).
    case .resume(let sessionID): AgentInvocation(executable: "codex", arguments: ["resume"] + options + [sessionID])
    }
  }
}

/// traecli's flag surface is Codex's (`traecli --help`), so model, reasoning
/// effort, and the bypass flag reuse Codex's spellings. It exposes no managed
/// hook channel, so signalHooks stays nil.
nonisolated private struct TraeRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .trae
  let displayName = "TraeCode CLI"
  let supportsModelSelection = true
  let supportsReasoningEffort = true
  let executionModeOptions = AgentExecutionMode.allCases
  let accountIsolation: AgentProfileHomeRelocation? = AgentProfileHomeRelocation(
    environmentVariable: "TRAE_HOME",
    sessionRootRelativePath: "cli"
  )
  let reasoningEffortSuggestions = ["low", "medium", "high", "xhigh", "max"]

  func observe(arguments: [String]) -> AgentLaunchObservation {
    let bypasses =
      arguments.containsAny("-y", "--dangerously-bypass-approvals-and-sandbox")
      || arguments.optionValue(long: "--permission-mode") == "bypass_permissions"
    return AgentLaunchObservation(
      model: arguments.optionValue(long: "--model", short: "-m"),
      executionMode: bypasses ? .unrestricted : nil
    )
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if let effort = request.configuration.reasoningEffort {
      generated += ["-c", "model_reasoning_effort=\(effort)"]
    }
    if request.configuration.executionMode == .unrestricted {
      generated.append("--dangerously-bypass-approvals-and-sandbox")
    }
    // traecli's TUI notification is off by default, so a finished turn never
    // reaches Prowl's inbox, which only sees Ghostty's OSC 9 desktop-notification
    // callback. `always` keeps the entry even while the pane is focused, where
    // Prowl's own active-surface muting still suppresses the banner.
    generated += [
      "-c", "tui.notifications=true",
      "-c", "tui.notification_method=osc9",
      "-c", "tui.notification_condition=always",
    ]
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "traecli", arguments: options)
    case .prompt(let prompt): AgentInvocation(executable: "traecli", arguments: options + [prompt])
    case .headless(let prompt): AgentInvocation(executable: "traecli", arguments: ["exec"] + options + [prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }
}

nonisolated private struct ClaudeCodeRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .claude
  let displayName = "Claude Code"
  let supportsModelSelection = true
  let supportsReasoningEffort = true
  let executionModeOptions = AgentExecutionMode.allCases
  let accountIsolation: AgentProfileHomeRelocation? = AgentProfileHomeRelocation(
    environmentVariable: "CLAUDE_CONFIG_DIR"
  )
  let signalHooks: AgentSignalHookCapability? = AgentSignalHookCapability(
    runtime: .claude,
    nativeEvents: AgentNativeHookDecoder.nativeEvents(for: .claude)
  )
  let systemPromptFileOption: String? = "--append-system-prompt-file"

  /// One argument: the option takes many values, so a separate value could also take the prompt after it. The rules
  /// add to those of the person, and a rule of the person that denies or asks wins.
  func allowanceArguments(for commands: [String]) -> [String] {
    ["--allowedTools=" + commands.map { "Bash(\($0):*)" }.joined(separator: ",")]
  }

  let reasoningEffortSuggestions = ["low", "medium", "high", "xhigh", "max"]
  let modelSuggestions = [
    "claude-fable-5-2",
    "claude-opus-5-5",
    "claude-sonnet-5-5",
    "claude-haiku-5-5",
    "claude-fable-5-1",
    "claude-opus-5",
    "claude-sonnet-5",
  ]

  func observe(arguments: [String]) -> AgentLaunchObservation {
    let bypasses =
      arguments.contains("--dangerously-skip-permissions")
      || arguments.optionValue(long: "--permission-mode") == "bypassPermissions"
    return AgentLaunchObservation(
      model: arguments.optionValue(long: "--model", short: "-m"),
      executionMode: bypasses ? .unrestricted : nil
    )
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if let effort = request.configuration.reasoningEffort { generated += ["--effort", effort] }
    if request.configuration.executionMode == .unrestricted {
      generated.append("--dangerously-skip-permissions")
    }
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "claude", arguments: options)
    case .prompt(let prompt): AgentInvocation(executable: "claude", arguments: options + [prompt])
    case .headless(let prompt): AgentInvocation(executable: "claude", arguments: ["-p"] + options + [prompt])
    case .resume(let sessionID): AgentInvocation(executable: "claude", arguments: options + ["--resume", sessionID])
    }
  }
}

nonisolated private struct GeminiRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .gemini
  let displayName = "Gemini CLI"
  let supportsModelSelection = true
  let executionModeOptions = AgentExecutionMode.allCases
  let accountIsolation: AgentProfileHomeRelocation? = AgentProfileHomeRelocation(
    environmentVariable: "GEMINI_CLI_HOME",
    sessionRootRelativePath: ".gemini"
  )

  func observe(arguments: [String]) -> AgentLaunchObservation {
    let approves = arguments.contains("--yolo") || arguments.optionValue(long: "--approval-mode") == "yolo"
    return AgentLaunchObservation(
      model: arguments.optionValue(long: "--model", short: "-m"),
      executionMode: approves && arguments.booleanOptionIsFalse("--sandbox") ? .unrestricted : nil
    )
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if request.configuration.executionMode == .unrestricted {
      generated += ["--approval-mode", "yolo", "--sandbox=false"]
    }
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "gemini", arguments: options)
    case .prompt(let prompt):
      AgentInvocation(executable: "gemini", arguments: options + ["--prompt-interactive", prompt])
    case .headless(let prompt):
      AgentInvocation(executable: "gemini", arguments: options + ["--prompt", prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }
}

nonisolated private struct CursorRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .cursor
  let displayName = "Cursor Agent"
  let supportsModelSelection = true
  let executionModeOptions = AgentExecutionMode.allCases

  func observe(arguments: [String]) -> AgentLaunchObservation {
    let approves = arguments.containsAny("--force", "--yolo")
    return AgentLaunchObservation(
      model: arguments.optionValue(long: "--model"),
      executionMode: approves && arguments.optionValue(long: "--sandbox") == "disabled" ? .unrestricted : nil
    )
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if request.configuration.executionMode == .unrestricted {
      generated += ["--yolo", "--sandbox", "disabled"]
    }
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "cursor-agent", arguments: options)
    case .prompt(let prompt): AgentInvocation(executable: "cursor-agent", arguments: options + [prompt])
    case .headless(let prompt):
      AgentInvocation(executable: "cursor-agent", arguments: options + ["--print", prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }
}

nonisolated private struct ClineRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .cline
  let displayName = "Cline"
  let supportsModelSelection = true
  let supportsReasoningEffort = true
  let executionModeOptions = AgentExecutionMode.allCases
  let accountIsolation: AgentProfileHomeRelocation? = AgentProfileHomeRelocation(
    pathArguments: [
      AgentProfileHomePathArgument(option: "--config", relativePath: "config"),
      AgentProfileHomePathArgument(option: "--data-dir", relativePath: "data"),
      AgentProfileHomePathArgument(option: "--hooks-dir", relativePath: "hooks"),
    ],
    sessionRootRelativePath: "data",
    reservedEnvironmentVariables: ["CLINE_DATA_DIR"]
  )
  let reasoningEffortSuggestions = ["none", "low", "medium", "high", "xhigh"]

  func observe(arguments: [String]) -> AgentLaunchObservation {
    let autoApprove = arguments.optionValue(long: "--auto-approve")
    let executionMode: AgentExecutionMode? =
      switch autoApprove {
      case "true": .unrestricted
      case "false": .standard
      default: nil
      }
    return AgentLaunchObservation(
      model: arguments.optionValue(long: "--model", short: "-m"),
      executionMode: executionMode
    )
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if let effort = request.configuration.reasoningEffort { generated += ["--thinking", effort] }
    generated += [
      "--auto-approve",
      request.configuration.executionMode == .unrestricted ? "true" : "false",
    ]
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "cline", arguments: options + ["--tui"])
    case .prompt(let prompt): AgentInvocation(executable: "cline", arguments: options + ["--tui", prompt])
    case .headless(let prompt): AgentInvocation(executable: "cline", arguments: options + [prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }
}

nonisolated private struct OpenCodeRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .opencode
  let displayName = "OpenCode"
  let supportsModelSelection = true
  let supportsReasoningEffort = true
  let executionModeOptions = AgentExecutionMode.allCases
  /// Relayed by the bundled `agent-hooks/opencode/prowl-hooks.ts` plugin. OpenCode creates its
  /// session lazily at the first prompt and emits nothing on `/new` or resume, so the runtime is
  /// non-announcing like Codex: the first `session.idle` verifies the channel. `permission.asked`
  /// is dropped per launch under `--auto`, where OpenCode auto-replies in the same millisecond.
  let signalHooks: AgentSignalHookCapability? = AgentSignalHookCapability(
    runtime: .opencode,
    nativeEvents: AgentNativeHookDecoder.nativeEvents(for: .opencode)
  )

  func observe(arguments: [String]) -> AgentLaunchObservation {
    AgentLaunchObservation(
      model: arguments.optionValue(long: "--model", short: "-m"),
      executionMode: arguments.contains("--auto") ? .unrestricted : nil
    )
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if let effort = request.configuration.reasoningEffort { generated += ["--variant", effort] }
    if request.configuration.executionMode == .unrestricted { generated.append("--auto") }
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "opencode", arguments: options)
    case .prompt(let prompt): AgentInvocation(executable: "opencode", arguments: options + ["--prompt", prompt])
    case .headless(let prompt): AgentInvocation(executable: "opencode", arguments: ["run"] + options + [prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }
}

nonisolated private struct CopilotRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .copilot
  let displayName = "GitHub Copilot"
  let supportsModelSelection = true
  let supportsReasoningEffort = true
  let executionModeOptions = AgentExecutionMode.allCases
  let accountIsolation: AgentProfileHomeRelocation? = AgentProfileHomeRelocation(
    environmentVariable: "COPILOT_HOME"
  )
  /// `PermissionRequest` is excluded on purpose: it fires whenever a tool enters the
  /// permission service, including when `--allow-all-tools` auto-approves and nobody is
  /// waiting. `Notification` is the only event that means a human is actually blocked.
  /// `subagentStop` is excluded because a subagent finishing is not the main turn ending.
  let signalHooks: AgentSignalHookCapability? = AgentSignalHookCapability(
    runtime: .copilot,
    nativeEvents: AgentNativeHookDecoder.nativeEvents(for: .copilot)
  )
  let reasoningEffortSuggestions = ["none", "minimal", "low", "medium", "high", "xhigh", "max"]

  func observe(arguments: [String]) -> AgentLaunchObservation {
    AgentLaunchObservation(
      model: arguments.optionValue(long: "--model"),
      executionMode: arguments.contains("--allow-all") ? .unrestricted : nil
    )
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if let effort = request.configuration.reasoningEffort { generated += ["--reasoning-effort", effort] }
    if request.configuration.executionMode == .unrestricted { generated.append("--allow-all") }
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "copilot", arguments: options)
    case .prompt(let prompt): AgentInvocation(executable: "copilot", arguments: options + ["--interactive", prompt])
    case .headless(let prompt): AgentInvocation(executable: "copilot", arguments: options + ["--prompt", prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }
}

nonisolated private struct KimiRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .kimi
  let displayName = "Kimi CLI"
  let supportsModelSelection = true
  let executionModeOptions = AgentExecutionMode.allCases

  func observe(arguments: [String]) -> AgentLaunchObservation {
    AgentLaunchObservation(
      model: arguments.optionValue(long: "--model", short: "-m"),
      executionMode: arguments.containsAny("--yolo", "--yes") ? .unrestricted : nil
    )
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if request.configuration.executionMode == .unrestricted { generated.append("--yolo") }
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "kimi", arguments: options)
    case .prompt(let prompt): AgentInvocation(executable: "kimi", arguments: options + ["--prompt", prompt])
    case .headless(let prompt):
      AgentInvocation(executable: "kimi", arguments: options + ["--print", "--prompt", prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }
}

nonisolated private struct DroidRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .droid
  let displayName = "Droid"
  /// Droid has no `PermissionRequest` event; attention arrives through `Notification`.
  let signalHooks: AgentSignalHookCapability? = AgentSignalHookCapability(
    runtime: .droid,
    nativeEvents: AgentNativeHookDecoder.nativeEvents(for: .droid)
  )

  func observe(arguments _: [String]) -> AgentLaunchObservation { .init() }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    let options = finalizedOptions([], request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "droid", arguments: options)
    case .prompt(let prompt): AgentInvocation(executable: "droid", arguments: options + [prompt])
    case .headless(let prompt): AgentInvocation(executable: "droid", arguments: ["exec"] + options + [prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }
}

nonisolated private struct AmpRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .amp
  let displayName = "Amp"
  let supportsReasoningEffort = true
  let reasoningEffortSuggestions = ["low", "medium", "high"]

  func observe(arguments _: [String]) -> AgentLaunchObservation { .init() }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let effort = request.configuration.reasoningEffort { generated += ["--effort", effort] }
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "amp", arguments: options)
    case .prompt:
      throw AgentRuntimeError.unsupportedStartIntent(.amp, request.intent)
    case .headless(let prompt):
      AgentInvocation(executable: "amp", arguments: options + ["--execute", prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }
}

nonisolated private struct QoderRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .qoder
  let displayName = "Qoder CLI"
  let supportsModelSelection = true
  let supportsReasoningEffort = true
  let executionModeOptions = AgentExecutionMode.allCases
  let accountIsolation: AgentProfileHomeRelocation? = AgentProfileHomeRelocation(
    pathArguments: [AgentProfileHomePathArgument(option: "--config-dir", relativePath: "")]
  )
  /// `PermissionRequest` is excluded on purpose: Qoder was measured firing it under
  /// `--permission-mode accept_edits` while the write was auto-approved and nobody was
  /// waiting. `StopFailure` is included because Qoder reports a failed turn that way.
  let signalHooks: AgentSignalHookCapability? = AgentSignalHookCapability(
    runtime: .qoder,
    nativeEvents: AgentNativeHookDecoder.nativeEvents(for: .qoder)
  )
  let reasoningEffortSuggestions = ["low", "medium", "high"]

  func observe(arguments: [String]) -> AgentLaunchObservation {
    let bypasses =
      arguments.contains("--dangerously-skip-permissions")
      || arguments.optionValue(long: "--permission-mode") == "bypass_permissions"
    return AgentLaunchObservation(
      model: arguments.optionValue(long: "--model", short: "-m"),
      executionMode: bypasses ? .unrestricted : nil
    )
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if let effort = request.configuration.reasoningEffort { generated += ["--reasoning-effort", effort] }
    if request.configuration.executionMode == .unrestricted {
      generated.append("--dangerously-skip-permissions")
    }
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "qodercli", arguments: options)
    case .prompt(let prompt):
      AgentInvocation(executable: "qodercli", arguments: options + ["--prompt-interactive", prompt])
    case .headless(let prompt): AgentInvocation(executable: "qodercli", arguments: options + ["--print", prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }
}

nonisolated private struct QwenRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .qwen
  let displayName = "Qwen Code"
  let supportsModelSelection = true
  let supportsReasoningEffort = true
  let executionModeOptions = AgentExecutionMode.allCases
  let accountIsolation: AgentProfileHomeRelocation? = AgentProfileHomeRelocation(environmentVariable: "QWEN_HOME")
  let reasoningEffortSuggestions = ["low", "medium", "high", "xhigh"]

  func observe(arguments: [String]) -> AgentLaunchObservation {
    let approves = arguments.contains("--yolo") || arguments.optionValue(long: "--approval-mode") == "yolo"
    return AgentLaunchObservation(
      model: arguments.optionValue(long: "--model", short: "-m"),
      executionMode: approves && arguments.booleanOptionIsFalse("--sandbox") ? .unrestricted : nil
    )
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if let effort = request.configuration.reasoningEffort { generated += ["--reasoning-effort", effort] }
    if request.configuration.executionMode == .unrestricted {
      generated += ["--approval-mode", "yolo", "--sandbox=false"]
    }
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "qwen", arguments: options)
    case .prompt(let prompt):
      AgentInvocation(executable: "qwen", arguments: options + ["--prompt-interactive", prompt])
    case .headless(let prompt): AgentInvocation(executable: "qwen", arguments: options + ["--prompt", prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }
}

nonisolated private struct GrokRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .grok
  let displayName = "Grok Build"
  let supportsModelSelection = true
  let supportsReasoningEffort = true
  let executionModeOptions = AgentExecutionMode.allCases
  let reasoningEffortSuggestions = ["low", "medium", "high"]

  func observe(arguments: [String]) -> AgentLaunchObservation {
    let permissionMode = arguments.optionValue(long: "--permission-mode")
    let bypassesPermissions =
      permissionMode == "bypassPermissions" || arguments.contains("--always-approve")
    let sandboxIsOff = arguments.optionValue(long: "--sandbox") == "off"
    return AgentLaunchObservation(
      model: arguments.optionValue(long: "--model", short: "-m"),
      executionMode: bypassesPermissions && sandboxIsOff
        ? .unrestricted
        : permissionMode == "default" ? .standard : nil
    )
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if let effort = request.configuration.reasoningEffort { generated += ["--reasoning-effort", effort] }
    switch request.configuration.executionMode {
    case .standard:
      generated += ["--permission-mode", "default"]
    case .unrestricted:
      generated += ["--permission-mode", "bypassPermissions", "--sandbox", "off"]
    }
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "grok", arguments: options)
    case .prompt(let prompt): AgentInvocation(executable: "grok", arguments: options + [prompt])
    case .headless(let prompt): AgentInvocation(executable: "grok", arguments: options + ["--single", prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }
}

// Antigravity CLI (`agy`, verified 1.3.1). `--print`/`-p`/`--prompt`/`-i`/
// `--prompt-interactive` are string flags that consume the following token as
// the prompt, so the prompt always travels as that flag's final value token.
// Exception: agy intercepts bare `--help`/`--version` before flag parsing, so
// an exact `--help`/`--version` prompt token is unreachable via the space form
// (equals form works). Generated prompts are task text and never hit this.
nonisolated private struct AntigravityRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .antigravity
  let displayName = "Antigravity"
  let supportsModelSelection = true
  let supportsReasoningEffort = true
  let executionModeOptions = AgentExecutionMode.allCases
  // `agy --help` 1.3.1: low|medium|high|xhigh|max.
  let reasoningEffortSuggestions = ["low", "medium", "high", "xhigh", "max"]

  /// Flags that consume the following token as a value (`agy --help` 1.3.1
  /// plus hidden flags seen in updater argv): prompt text, model, effort, and
  /// every other string-valued option. Observation skips flag+value so a
  /// flag-shaped value is never read as an option, then keeps scanning the
  /// real flags after it.
  private static let valueFlags: Set<String> = [
    "--print", "--prompt", "--prompt-interactive",
    "--add-dir", "--agent", "--conversation", "--effort", "--input-format",
    "--json-schema", "--log-file", "--mode", "--output-format",
    "--print-timeout", "--project",
    "--app_data_dir", "--gemini_dir",
  ]

  /// Bool flags a session argv can carry (`agy --help` 1.3.1 plus the hidden
  /// updater flag; each verified to reject a positional operand on 1.3.1 —
  /// re-verify on agy upgrades, since a string-valued entry here would let
  /// agy consume a token this parser treats as decisive). Tokens matching
  /// none of the value/bool tables are unknown to this parser, which the
  /// permission scan treats as unprovable.
  private static let booleanFlags: Set<String> = [
    "--continue", "--dangerously-skip-permissions", "--disable-slash-commands",
    "--new-project", "--remote-control", "--sandbox", "--bg-updater",
    "--help", "--version",
  ]

  /// agy's Go-style flag parser treats one or two leading dashes identically
  /// (`-model`, `--model`, and even `--p` all work; verified 1.3.1). Matching
  /// on the bare name resolves the short aliases; any other single-dash token
  /// gains a second dash so every spelling reaches the same option.
  private static let shortOptionNames = [
    "p": "--print",
    "i": "--prompt-interactive",
    "c": "--continue",
  ]

  private static func normalizedFlag(_ token: String) -> String {
    guard token.hasPrefix("-") else { return token }
    var name = token
    var valueSuffix = ""
    if let eqIndex = token.firstIndex(of: "=") {
      name = String(token[..<eqIndex])
      valueSuffix = String(token[eqIndex...])
    }
    let bareName = name.drop(while: { $0 == "-" })
    guard !bareName.isEmpty else { return token }
    if let mapped = shortOptionNames[String(bareName)] { return mapped + valueSuffix }
    return name.hasPrefix("--") ? token : "--\(bareName)\(valueSuffix)"
  }

  /// Every `=` spelling Go's `strconv.ParseBool` accepts as false — the only
  /// forms that explicitly clear the flag. A space-separated `false` is a
  /// positional, not the flag's value.
  private static let permissionsOffForms: Set<String> = [
    "--dangerously-skip-permissions=0",
    "--dangerously-skip-permissions=f",
    "--dangerously-skip-permissions=F",
    "--dangerously-skip-permissions=FALSE",
    "--dangerously-skip-permissions=false",
    "--dangerously-skip-permissions=False",
  ]

  func observe(arguments: [String]) -> AgentLaunchObservation {
    var model: String?
    var flags: [String] = []
    var index = arguments.startIndex
    while index < arguments.endIndex {
      let isLeadingToken = index == arguments.startIndex
      let token = Self.normalizedFlag(arguments[index])
      index = arguments.index(after: index)
      if token == "--model" {
        if index < arguments.endIndex {
          model = arguments[index]
          index = arguments.index(after: index)
        }
      } else if token.hasPrefix("--model=") {
        model = String(token.dropFirst("--model=".count))
      } else if Self.valueFlags.contains(token) {
        if index < arguments.endIndex { index = arguments.index(after: index) }
      } else if token == "--" {
        // Go flag terminator: everything after it is positional.
        break
      } else if token == "-" || !token.hasPrefix("-") {
        // argv0 is the only legitimate non-flag token. Go flag parsing stops
        // at any later positional — and agy rejects one outright — so nothing
        // after it is a real option.
        if !isLeadingToken { break }
      } else {
        flags.append(token)
      }
    }
    // Later arguments override earlier ones. A bare token or `=true` sets the
    // flag; a Go-bool false spelling explicitly clears it (Go-style bool
    // parsing: a space `false` is a positional, not the flag's value).
    let flagIndex = flags.indices.last { index in
      let token = flags[index]
      return token == "--dangerously-skip-permissions"
        || token.hasPrefix("--dangerously-skip-permissions=")
    }
    var executionMode: AgentExecutionMode?
    if let flagIndex {
      // An unrecognized bare flag anywhere before the decisive token could be
      // a hidden or newer string option that consumed argv tokens — including
      // the decisive one — so the mode is unprovable. Adjacency is not enough:
      // known value flags and their values are filtered out of `flags`, so an
      // unknown flag only looks adjacent to a bool it actually swallowed.
      let unprovable = flags[..<flagIndex].contains {
        $0.hasPrefix("-") && !$0.contains("=") && !Self.booleanFlags.contains($0)
      }
      if unprovable {
        executionMode = nil
      } else if Self.permissionsOffForms.contains(flags[flagIndex]) {
        executionMode = .standard
      } else {
        executionMode = .unrestricted
      }
    }
    return AgentLaunchObservation(model: model, executionMode: executionMode)
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if let effort = request.configuration.reasoningEffort { generated += ["--effort", effort] }
    if request.configuration.executionMode == .unrestricted {
      generated += ["--dangerously-skip-permissions"]
    }
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "agy", arguments: options)
    case .prompt(let prompt):
      AgentInvocation(executable: "agy", arguments: options + ["--prompt-interactive", prompt])
    case .headless(let prompt):
      AgentInvocation(executable: "agy", arguments: options + ["--print", prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }
}

nonisolated private struct PiRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .pi
  let displayName = "Pi"
  let supportsModelSelection = true
  let supportsReasoningEffort = true
  /// `--approve` trusts the project-local resources of the launch folder for this process only
  /// and saves nothing to `~/.pi/agent/trust.json`. An older Pi refuses the unknown option and
  /// does not start.
  let projectTrust: AgentProjectTrustMapping? = AgentProjectTrustMapping(
    arguments: ["--approve"],
    minimumVersion: "0.79.0"
  )
  let accountIsolation: AgentProfileHomeRelocation? = AgentProfileHomeRelocation(
    environmentVariable: "PI_CODING_AGENT_DIR"
  )
  /// Relayed by the bundled `agent-hooks/pi/prowl-hooks.ts` extension (`-e`). `agent_settled`
  /// is Pi's documented idle point (`agent_end` precedes it); Pi has no permission system.
  let signalHooks: AgentSignalHookCapability? = AgentSignalHookCapability(
    runtime: .pi,
    nativeEvents: AgentNativeHookDecoder.nativeEvents(for: .pi)
  )
  let reasoningEffortSuggestions = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]

  func observe(arguments: [String]) -> AgentLaunchObservation {
    AgentLaunchObservation(model: arguments.optionValue(long: "--model"))
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    let options = piOptions(request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "pi", arguments: options)
    case .prompt(let prompt): AgentInvocation(executable: "pi", arguments: options + [prompt])
    case .headless(let prompt): AgentInvocation(executable: "pi", arguments: options + ["--print", prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }

  private func piOptions(_ request: AgentStartRequest) -> [String] {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if let effort = request.configuration.reasoningEffort { generated += ["--thinking", effort] }
    return finalizedOptions(generated, request: request)
  }
}

nonisolated private struct OMPRuntimeAdapter: AgentRuntimeAdapter {
  let runtime: AgentProfileRuntime = .omp
  let displayName = "Oh My Pi"
  let supportsModelSelection = true
  let supportsReasoningEffort = true
  let executionModeOptions = AgentExecutionMode.allCases
  let accountIsolation: AgentProfileHomeRelocation? = AgentProfileHomeRelocation(
    environmentVariable: "PI_CODING_AGENT_DIR"
  )
  /// Relayed by the bundled `agent-hooks/omp/prowl-hooks.ts` extension (`--hook`).
  /// `session_stop` is documented main-session only, whereas `agent_end` was measured firing
  /// once per in-process `task` sub-agent; `/new` rotates through `session_switch`.
  let signalHooks: AgentSignalHookCapability? = AgentSignalHookCapability(
    runtime: .omp,
    nativeEvents: AgentNativeHookDecoder.nativeEvents(for: .omp)
  )
  let reasoningEffortSuggestions = ["off", "minimal", "low", "medium", "high", "xhigh", "max", "auto"]

  func observe(arguments: [String]) -> AgentLaunchObservation {
    let approvalMode = arguments.optionValue(long: "--approval-mode")
    let bypasses = arguments.contains("--auto-approve") || approvalMode == "yolo"
    return AgentLaunchObservation(
      model: arguments.optionValue(long: "--model"),
      executionMode: bypasses ? .unrestricted : approvalMode == "always-ask" ? .standard : nil
    )
  }

  func makeStartInvocation(_ request: AgentStartRequest) throws -> AgentInvocation {
    var generated: [String] = []
    if let model = request.configuration.model { generated += ["--model", model] }
    if let effort = request.configuration.reasoningEffort { generated += ["--thinking", effort] }
    generated += [
      "--approval-mode",
      request.configuration.executionMode == .unrestricted ? "yolo" : "always-ask",
    ]
    let options = finalizedOptions(generated, request: request)
    return switch request.intent {
    case .interactive: AgentInvocation(executable: "omp", arguments: options)
    case .prompt(let prompt): AgentInvocation(executable: "omp", arguments: options + [prompt])
    case .headless(let prompt): AgentInvocation(executable: "omp", arguments: options + ["--print", prompt])
    case .resume: throw AgentRuntimeError.unsupportedStartIntent(runtime, request.intent)
    }
  }
}

nonisolated extension [String] {
  func optionValue(long: String, short: String? = nil) -> String? {
    for index in indices.reversed() {
      let argument = self[index]
      if argument == long || short == argument {
        let next = self.index(after: index)
        guard next < endIndex else { return nil }
        return self[next]
      }
      if argument.hasPrefix(long + "=") {
        return String(argument.dropFirst(long.count + 1))
      }
    }
    return nil
  }

  fileprivate func containsAny(_ values: String...) -> Bool {
    values.contains(where: contains)
  }

  fileprivate func booleanOptionIsFalse(_ option: String) -> Bool {
    contains("\(option)=false") || optionValue(long: option) == "false"
  }
}

nonisolated extension String {
  fileprivate var lastPathComponent: String {
    URL(fileURLWithPath: self).lastPathComponent
  }
}
