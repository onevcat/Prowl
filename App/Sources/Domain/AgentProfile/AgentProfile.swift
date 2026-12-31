import Foundation

/// The executable runtimes an Agent Profile may launch. Kept distinct from
/// `DetectedAgent` because launch metadata and detected process identity have
/// different consumers, while every standard runtime maps one-to-one (docs-ai
/// 055.002).
nonisolated enum AgentProfileRuntime: String, Codable, CaseIterable, Identifiable, Sendable {
  case claude
  case codex
  case gemini
  case cursor = "cursor-agent"
  case cline
  case opencode
  case copilot
  case kimi
  case droid
  case devin
  case amp
  case qoder = "qodercli"
  case qwen
  case grok
  case antigravity
  case trae
  #if DEBUG
    case stub = "prowl-stub"
  #endif
  // swiftlint:disable:next identifier_name
  case pi
  case omp

  var id: String { rawValue }

  /// The runtimes that Settings offers, plus `selected` so that a picker can show the stored value.
  /// The Debug stub is only for the acceptance runner, which adds it through the CLI. The everyday
  /// Debug app can share its settings file with Release, and Release cannot decode a stub profile.
  static func selectableCases(including selected: Self? = nil) -> [Self] {
    allCases.filter { runtime in
      #if DEBUG
        if runtime == .stub { return runtime == selected }
      #endif
      return true
    }
  }

  var agent: DetectedAgent {
    switch self {
    case .claude: .claude
    case .codex: .codex
    case .gemini: .gemini
    case .cursor: .cursor
    case .cline: .cline
    case .opencode: .opencode
    case .copilot: .copilot
    case .kimi: .kimi
    case .devin: .devin
    case .droid: .droid
    case .amp: .amp
    case .qoder: .qoder
    case .qwen: .qwen
    case .grok: .grok
    case .antigravity: .antigravity
    #if DEBUG
      case .stub: .stub
    #endif
    case .trae: .trae
    case .pi: .pi
    case .omp: .omp
    }
  }

  init(agent: DetectedAgent) {
    self = agent.profileRuntime
  }

  var iconLookupToken: String {
    agent.iconLookupToken
  }

  /// The runtime's default home directory name under `$HOME`. Its existence
  /// is the seeding installation heuristic: the directory exists iff the CLI
  /// has ever run, while PATH lookups from a GUI app are unreliable.
  var defaultHomeDirectoryName: String {
    switch self {
    case .claude: ".claude"
    case .codex: ".codex"
    case .gemini: ".gemini"
    case .cursor: ".cursor"
    case .cline: ".cline"
    case .opencode: ".local/share/opencode"
    case .copilot: ".copilot"
    case .kimi: ".kimi"
    case .devin: ".config/devin"
    case .droid: ".factory"
    case .amp: ".config/amp"
    case .qoder: ".qoder"
    case .qwen: ".qwen"
    case .grok: ".grok"
    case .antigravity: ".gemini/antigravity-cli"
    #if DEBUG
      case .stub: ".prowl-stub"
    #endif
    case .trae: ".trae"
    case .pi: ".pi/agent"
    case .omp: ".omp/agent"
    }
  }
}

extension DetectedAgent {
  // An exhaustive switch makes a new agent fail to compile until it is mapped.
  fileprivate nonisolated var profileRuntime: AgentProfileRuntime {
    switch self {
    case .claude: .claude
    case .codex: .codex
    case .gemini: .gemini
    case .cursor: .cursor
    case .cline: .cline
    case .opencode: .opencode
    case .copilot: .copilot
    case .kimi: .kimi
    case .droid: .droid
    case .devin: .devin
    case .amp: .amp
    case .qoder: .qoder
    case .qwen: .qwen
    case .grok: .grok
    case .antigravity: .antigravity
    #if DEBUG
      case .stub: .stub
    #endif
    case .trae: .trae
    case .pi: .pi
    case .omp: .omp
    }
  }
}

/// One user-configured environment variable override, applied to the launched
/// process (docs-ai 053/004). An ordered row list rather than a dictionary:
/// the editor table needs stable row identity while a name is being typed, and
/// must tolerate in-progress rows — validity is judged at plan time, not here.
nonisolated struct AgentProfileEnvironmentOverride: Codable, Equatable, Sendable, Identifiable {
  var id: UUID
  var name: String
  var value: String {
    didSet { hasValue = true }
  }
  /// False for a row that came from the portable config folder without a value on this Mac
  /// (docs-ai 101). Such a row is not applied at launch: an empty string would hide a variable
  /// that the user's own environment sets.
  private(set) var hasValue: Bool

  init(id: UUID = UUID(), name: String = "", value: String = "") {
    self.id = id
    self.name = name
    self.value = value
    hasValue = true
  }

  var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

  private enum CodingKeys: String, CodingKey {
    case id, name, value
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
    let value = try container.decodeIfPresent(String.self, forKey: .value)
    self.value = value ?? ""
    hasValue = value != nil
  }

  /// The portable form omits the value: values stay in the machine-local file.
  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(name, forKey: .name)
    if hasValue, encoder.userInfo[.omitsEnvironmentOverrideValues] as? Bool != true {
      try container.encode(value, forKey: .value)
    }
  }

  /// The row with the value from the machine-local file, or without a value when there is none.
  func withLocalValue(_ value: String?) -> AgentProfileEnvironmentOverride {
    var override = self
    override.value = value ?? ""
    override.hasValue = value != nil
    return override
  }
}

extension CodingUserInfoKey {
  /// Set to `true` to encode Agent Profiles without environment override values.
  nonisolated static let omitsEnvironmentOverrideValues = CodingUserInfoKey(
    rawValue: "com.onevcat.prowl.omitsEnvironmentOverrideValues")!
}

nonisolated enum AgentProfilePlacement: String, Codable, CaseIterable, Identifiable, Sendable {
  case tab
  case split

  var id: String { rawValue }
}

/// A named launch preset for a verified agent runtime (docs-ai 053).
/// Argv-only by default; an explicit account binding adds a dedicated,
/// UUID-derived runtime home and nothing else.
nonisolated struct AgentProfile: Codable, Equatable, Sendable, Identifiable {
  var id: UUID
  var name: String
  /// What the Profile is for, in the words of the person (docs-ai 103.045). A coordinator and a lead read it to choose
  /// a member. The agent of the Profile does not get it.
  var description: String?
  var isEnabled: Bool
  var runtime: AgentProfileRuntime
  /// The icon that the user selected; nil uses the runtime brand icon. An image is a file in the
  /// portable folder of the profile (`AgentProfileIconStore`).
  var icon: RepositoryIconSource?
  /// Tints a symbol, an SVG image and the runtime brand icon. Other images keep their colors.
  var color: RepositoryColorChoice?
  var model: String?
  var reasoningEffort: String?
  var executionMode: AgentExecutionMode
  var placement: AgentProfilePlacement
  var splitDirection: UserCustomSplitDirection
  var extraArguments: String
  var environmentOverrides: [AgentProfileEnvironmentOverride]
  var bindsDedicatedHome: Bool
  /// Trust project folders (docs-ai 103/007): a launch in a repository or worktree that the
  /// person added to Prowl gets the trust arguments of the runtime. Other folders still ask.
  /// It has an effect only for a runtime with a `projectTrust` mapping.
  var trustsProjectFolders: Bool

  init(
    id: UUID = UUID(),
    name: String,
    isEnabled: Bool = true,
    runtime: AgentProfileRuntime,
    icon: RepositoryIconSource? = nil,
    color: RepositoryColorChoice? = nil,
    model: String? = nil,
    reasoningEffort: String? = nil,
    executionMode: AgentExecutionMode = .standard,
    placement: AgentProfilePlacement = .tab,
    splitDirection: UserCustomSplitDirection = .right,
    extraArguments: String = "",
    environmentOverrides: [AgentProfileEnvironmentOverride] = [],
    bindsDedicatedHome: Bool = false,
    trustsProjectFolders: Bool = false,
    description: String? = nil
  ) {
    self.id = id
    self.name = name
    self.description = description
    self.isEnabled = isEnabled
    self.runtime = runtime
    self.icon = icon
    self.color = color
    self.model = model
    self.reasoningEffort = reasoningEffort
    self.executionMode = executionMode
    self.placement = placement
    self.splitDirection = splitDirection
    self.extraArguments = extraArguments
    self.environmentOverrides = environmentOverrides
    self.bindsDedicatedHome = bindsDedicatedHome
    self.trustsProjectFolders = trustsProjectFolders
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, description, isEnabled, runtime, icon, color, model, reasoningEffort, executionMode
    case placement, splitDirection, extraArguments, environmentOverrides, bindsDedicatedHome
    case trustsProjectFolders
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    name = try container.decode(String.self, forKey: .name)
    // The file can come from a different Mac or an editor, so the limit applies here too.
    description = try container.decodeIfPresent(String.self, forKey: .description).flatMap(Self.limitedDescription)
    isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    runtime = try container.decode(AgentProfileRuntime.self, forKey: .runtime)
    // A blank icon is "no icon", not an unreadable profile.
    icon = try container.decodeIfPresent(String.self, forKey: .icon).flatMap(RepositoryIconSource.parse)
    color = try container.decodeIfPresent(RepositoryColorChoice.self, forKey: .color)
    model = try container.decodeIfPresent(String.self, forKey: .model)
    reasoningEffort = try container.decodeIfPresent(String.self, forKey: .reasoningEffort)
    executionMode =
      try container.decodeIfPresent(AgentExecutionMode.self, forKey: .executionMode) ?? .standard
    placement = try container.decodeIfPresent(AgentProfilePlacement.self, forKey: .placement) ?? .tab
    splitDirection =
      try container.decodeIfPresent(UserCustomSplitDirection.self, forKey: .splitDirection) ?? .right
    extraArguments = try container.decodeIfPresent(String.self, forKey: .extraArguments) ?? ""
    environmentOverrides =
      try container.decodeIfPresent(
        [AgentProfileEnvironmentOverride].self, forKey: .environmentOverrides
      ) ?? []
    bindsDedicatedHome = try container.decodeIfPresent(Bool.self, forKey: .bindsDedicatedHome) ?? false
    trustsProjectFolders = try container.decodeIfPresent(Bool.self, forKey: .trustsProjectFolders) ?? false
  }

  /// A coordinator reads the text of each Profile, so all of them together must stay short.
  static let maximumDescriptionLength = 2_000

  /// The text as the person types it, without what is over the limit.
  static func limitedDescription(_ text: String) -> String? {
    text.isEmpty ? nil : String(text.prefix(maximumDescriptionLength))
  }

  /// The first line of the description, for a list.
  var descriptionSummary: String? {
    description?.split(whereSeparator: \.isNewline).lazy
      .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
  }

  /// The option takes effect: it is on, and the runtime has a verified trust mapping.
  var appliesProjectTrust: Bool {
    trustsProjectFolders && AgentRuntimeAdapterRegistry.profileAdapter(for: runtime)?.projectTrust != nil
  }

  /// Drops profiles whose trimmed name is empty and keeps only the first
  /// occurrence of each UUID.
  static func normalizedProfiles(_ profiles: [AgentProfile]) -> [AgentProfile] {
    var seen = Set<UUID>()
    return profiles.compactMap { profile in
      let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty, seen.insert(profile.id).inserted else { return nil }
      var normalized = profile
      normalized.name = name
      return normalized
    }
  }
}

/// Three-tier Recommended resolution: per-repo designation, per-repo launch
/// memory, then the first enabled profile in list order. Each tier resolves
/// only to an existing, enabled profile; a dangling or disabled reference
/// falls through to the next tier. Runtime CLI availability is deliberately a
/// presentation concern: a missing CLI grays the item with a reason instead of
/// silently recommending another profile.
nonisolated enum AgentProfileRecommendation {
  static func recommendedProfile(
    profiles: [AgentProfile],
    designatedID: UUID?,
    lastLaunchedID: UUID?
  ) -> AgentProfile? {
    enabledProfile(in: profiles, id: designatedID)
      ?? enabledProfile(in: profiles, id: lastLaunchedID)
      ?? profiles.first(where: \.isEnabled)
  }

  private static func enabledProfile(in profiles: [AgentProfile], id: UUID?) -> AgentProfile? {
    guard let id else { return nil }
    return profiles.first { $0.id == id && $0.isEnabled }
  }
}
