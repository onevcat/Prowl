import Foundation

/// The Agent Profiles of a Mac that exists only in memory: the demo Host and the UI fixture
/// (docs-ai 099). It answers the Profile commands in the JSON shape of the Mac's `prowl`
/// command, with the rules a client must handle: the revision test and the confirmation of
/// an unrestricted Profile.
struct MirrorDemoProfileStore {
  private(set) var profiles: [MirrorDemoContent.Profile]

  init(profiles: [MirrorDemoContent.Profile]) {
    self.profiles = profiles
  }

  /// Nil when `command` is not a Profile command.
  mutating func run(_ command: MirrorCommandRequest.Command) -> MirrorJSON? {
    switch command {
    case .profiles:
      return Self.ok("profiles", ["profiles": .array(profiles.map(\.json))])
    case .profilesRuntimes:
      return Self.ok(
        "profiles.runtimes",
        ["count": .number(Double(Self.runtimes.count)), "runtimes": .array(Self.runtimes)])
    case .profilesAdd(let input):
      return add(input)
    case .profilesUpdate(let input):
      return update(input)
    default:
      return nil
    }
  }

  private mutating func add(_ input: MirrorCommandRequest.ProfileAdd) -> MirrorJSON {
    let command = "profiles.add"
    if let stored = profiles.first(where: { $0.id == input.id }) {
      return Self.ok(command, ["profile": stored.json, "created": .bool(false)])
    }
    var profile: MirrorDemoContent.Profile
    if let sourceID = input.duplicateOf {
      guard let source = profiles.first(where: { $0.id == sourceID }) else {
        return Self.failure(command, "PROFILE_NOT_FOUND", "No Agent Profile has the ID of duplicate_of.")
      }
      guard source.revision == input.sourceRevision else { return Self.conflict(command) }
      profile = source
      profile.id = input.id
      profile.name = "\(source.name) Copy"
      profile.version = 1
    } else {
      guard let runtime = input.runtime, Self.runtimeNames[runtime] != nil else {
        return Self.failure(command, "INVALID_ARGUMENT", "runtime must be one of the runtimes of this Mac.")
      }
      profile = MirrorDemoContent.Profile(id: input.id, name: "", runtime: runtime)
    }
    Self.apply(
      name: input.name, model: input.model, effort: input.reasoningEffort, mode: input.executionMode, to: &profile)
    guard !profile.name.isEmpty else { return Self.failure(command, "INVALID_ARGUMENT", "name is required.") }
    if let refusal = Self.confirmation(command, profile, confirmed: input.confirmUnrestricted) { return refusal }
    profiles.append(profile)
    return Self.ok(command, ["profile": profile.json, "created": .bool(true)])
  }

  private mutating func update(_ input: MirrorCommandRequest.ProfileUpdate) -> MirrorJSON {
    let command = "profiles.update"
    guard let index = profiles.firstIndex(where: { $0.id == input.id }) else {
      return Self.failure(command, "PROFILE_NOT_FOUND", "No Agent Profile has this ID.")
    }
    guard profiles[index].revision == input.baseRevision else { return Self.conflict(command) }
    var profile = profiles[index]
    Self.apply(
      name: input.name, model: input.model, effort: input.reasoningEffort, mode: input.executionMode, to: &profile)
    guard !profile.name.isEmpty else { return Self.failure(command, "INVALID_ARGUMENT", "name must not be blank.") }
    if let refusal = Self.confirmation(command, profile, confirmed: input.confirmUnrestricted) { return refusal }
    profile.version += 1
    profiles[index] = profile
    return Self.ok(command, ["profile": profile.json])
  }

  private static func apply(
    name: String?, model: String?, effort: String?, mode: String?, to profile: inout MirrorDemoContent.Profile
  ) {
    func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespaces) }
    if let name { profile.name = trimmed(name) }
    if let model { profile.model = trimmed(model).isEmpty ? nil : trimmed(model) }
    if let effort { profile.effort = trimmed(effort).isEmpty ? nil : trimmed(effort) }
    if let mode { profile.executionMode = mode }
  }

  private static func confirmation(
    _ command: String, _ profile: MirrorDemoContent.Profile, confirmed: Bool?
  ) -> MirrorJSON? {
    guard profile.executionMode == "unrestricted", confirmed != true else { return nil }
    return .object([
      "ok": .bool(false), "command": .string(command),
      "error": .object([
        "code": .string("UNRESTRICTED_NEEDS_CONFIRMATION"),
        "message": .string("This Agent Profile runs unrestricted. Repeat the request with the confirmation."),
        "details": .object([
          "effective_execution_mode": .string("unrestricted"), "cause": .string("execution_mode"),
        ]),
      ]),
    ])
  }

  private static func conflict(_ command: String) -> MirrorJSON {
    failure(
      command, "PROFILE_CONFLICT", "The Agent Profile changed after it was read. Read it again, then repeat the change.")
  }

  private static func ok(_ command: String, _ data: [String: MirrorJSON]) -> MirrorJSON {
    .object(["ok": .bool(true), "command": .string(command), "data": .object(data)])
  }

  private static func failure(_ command: String, _ code: String, _ message: String) -> MirrorJSON {
    .object([
      "ok": .bool(false), "command": .string(command),
      "error": .object(["code": .string(code), "message": .string(message)]),
    ])
  }

  private static let runtimeNames = ["claude": "Claude Code", "codex": "Codex"]

  private static let runtimes: [MirrorJSON] = [
    runtime(
      "claude", models: ["claude-opus-5-5", "claude-sonnet-5-5"], efforts: ["low", "medium", "high", "xhigh", "max"]),
    runtime("codex", models: ["gpt-6-luna", "gpt-5.6-sol"], efforts: ["low", "medium", "high", "xhigh"]),
  ]

  private static func runtime(_ id: String, models: [String], efforts: [String]) -> MirrorJSON {
    .object([
      "runtime": .string(id), "name": .string(runtimeNames[id] ?? id),
      "availability": .object(["status": .string("available")]),
      "supports_model": .bool(true), "supports_reasoning_effort": .bool(true),
      "execution_modes": .array([.string("standard"), .string("unrestricted")]),
      "models": .array(models.map { .object(["id": .string($0)]) }),
      "reasoning_efforts": .array(efforts.map { .string($0) }),
    ])
  }
}
