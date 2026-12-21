import Foundation

/// `prowl skills` response data, discriminated by `action`.
public enum SkillsCommandPayload: Codable, Equatable, Sendable {
  public static let schemaVersion = "prowl.cli.skills.v1"

  case list(SkillsListPayload)
  case install(SkillsChangePayload)
  case uninstall(SkillsChangePayload)
  case path(SkillsPathPayload)

  public var action: SkillsCommandAction {
    switch self {
    case .list: .list
    case .install: .install
    case .uninstall: .uninstall
    case .path: .path
    }
  }

  private enum CodingKeys: String, CodingKey {
    case action
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(SkillsCommandAction.self, forKey: .action) {
    case .list: self = .list(try SkillsListPayload(from: decoder))
    case .install: self = .install(try SkillsChangePayload(from: decoder))
    case .uninstall: self = .uninstall(try SkillsChangePayload(from: decoder))
    case .path: self = .path(try SkillsPathPayload(from: decoder))
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(action, forKey: .action)
    switch self {
    case .list(let payload): try payload.encode(to: encoder)
    case .install(let payload), .uninstall(let payload): try payload.encode(to: encoder)
    case .path(let payload): try payload.encode(to: encoder)
    }
  }
}

public enum SkillsCommandAction: String, Codable, Equatable, Sendable {
  case list
  case install
  case uninstall
  case path
}

public enum SkillsCommandStatus: String, Codable, Equatable, Sendable {
  case notInstalled = "not_installed"
  case installed
  case installedDifferentSource = "installed_different_source"
  case broken

  public init(_ status: SymlinkInstallStatus) {
    switch status {
    case .notInstalled: self = .notInstalled
    case .installed: self = .installed
    case .installedDifferentSource: self = .installedDifferentSource
    case .broken: self = .broken
    }
  }
}

public struct SkillsListPayload: Codable, Equatable, Sendable {
  public let skills: [SkillsCommandSkill]

  public init(skills: [SkillsCommandSkill]) {
    self.skills = skills
  }
}

public struct SkillsCommandSkill: Codable, Equatable, Sendable {
  public let id: String
  public let name: String
  public let description: String
  public let audience: ProwlSkillAudience
  /// Canonical bundled skill directory.
  public let path: String
  public let targets: [SkillsCommandTargetStatus]
  /// One entry for each eligible Dedicated Home (docs-ai 103.014).
  public let profiles: [SkillsCommandProfileStatus]

  public init(
    id: String,
    name: String,
    description: String,
    audience: ProwlSkillAudience,
    path: String,
    targets: [SkillsCommandTargetStatus],
    profiles: [SkillsCommandProfileStatus] = []
  ) {
    self.id = id
    self.name = name
    self.description = description
    self.audience = audience
    self.path = path
    self.targets = targets
    self.profiles = profiles
  }
}

/// The status of one skill link in a Dedicated Home. The first four values have the meaning of
/// `SkillsCommandStatus`; `installed_different_source` is a link to another copy of the app.
public enum SkillsProfileStatus: String, Codable, Equatable, Sendable {
  case notInstalled = "not_installed"
  case installed
  case installedDifferentSource = "installed_different_source"
  case broken
  /// The home does not exist yet.
  case skipped
  /// `install` refuses this slot; `reason` tells why.
  case conflict
}

/// Why a Dedicated Home or one of its slots is `skipped` or in `conflict`.
public enum SkillsProfileReason: String, Codable, Equatable, Sendable {
  /// `<root>/agent-profiles/<UUID>` does not exist. The first launch of the profile makes it.
  case homeMissing = "home_missing"
  /// The home or `agent-profiles` is a link or not a folder.
  case homeUnsafe = "home_unsafe"
  /// `<home>/skills` is a file, or a link other than the managed link of the sync.
  case skillsUnsafe = "skills_unsafe"
  /// The skills folder is synced, but Prowl cannot read the Git state of the sync repository.
  case syncUnavailable = "sync_unavailable"
  /// The sync repository tracks the slot.
  case tracked
  /// The skills folder is synced, but the bundled skill is not in an app bundle (for example
  /// `PROWL_SKILLS_DIR`), so sync would reject the link. `install` only.
  case sourceNotApp = "source_not_app"
  /// The skills folder is synced, but Git would not ignore the slot even with its exclude line (for
  /// example a `!` rule in a `.gitignore`). `install` only.
  case notIgnored = "not_ignored"
  /// A real file or folder, or a link that does not point into a Prowl app, is in the slot.
  case occupied
}

public struct SkillsCommandProfileStatus: Codable, Equatable, Sendable {
  /// The profile UUID.
  public let id: String
  public let name: String
  /// `claude` or `codex`: the runtime and also the target that selects the profile.
  public let runtime: String
  /// The link slot in the Dedicated Home.
  public let path: String
  public let status: SkillsProfileStatus
  /// `<home>/skills` is the managed link into the sync repository.
  public let synced: Bool
  /// Present for `skipped` and `conflict`.
  public let reason: SkillsProfileReason?
  /// Where a link in the slot points, when it is not this app.
  public let destination: String?

  public init(
    id: String,
    name: String,
    runtime: String,
    path: String,
    status: SkillsProfileStatus,
    synced: Bool,
    reason: SkillsProfileReason? = nil,
    destination: String? = nil
  ) {
    self.id = id
    self.name = name
    self.runtime = runtime
    self.path = path
    self.status = status
    self.synced = synced
    self.reason = reason
    self.destination = destination
  }
}

/// The outcome of `install` or `uninstall` in one Dedicated Home.
public enum SkillsProfileChangeStatus: String, Codable, Equatable, Sendable {
  /// Every slot of the home was handled; `results` has them. `uninstall` keeps an item that is
  /// not a link of Prowl, and its result has a `reason`.
  case done = "ok"
  /// Nothing was changed: the home does not exist yet.
  case skipped
  /// Nothing was changed in this home: the home is unsafe, or `install` cannot use a slot.
  case conflict
}

public struct SkillsCommandProfileChange: Codable, Equatable, Sendable {
  public let id: String
  public let name: String
  public let runtime: String
  /// `<home>/skills`.
  public let path: String
  public let synced: Bool
  public let status: SkillsProfileChangeStatus
  /// Present for `skipped` and `conflict`.
  public let reason: SkillsProfileReason?
  /// What to do, for `skipped` and `conflict`.
  public let message: String?
  /// Empty for `skipped` and `conflict`.
  public let results: [SkillsCommandResult]

  public init(
    id: String,
    name: String,
    runtime: String,
    path: String,
    synced: Bool,
    status: SkillsProfileChangeStatus,
    reason: SkillsProfileReason? = nil,
    message: String? = nil,
    results: [SkillsCommandResult] = []
  ) {
    self.id = id
    self.name = name
    self.runtime = runtime
    self.path = path
    self.synced = synced
    self.status = status
    self.reason = reason
    self.message = message
    self.results = results
  }
}

/// The `details` of a `TARGET_NOT_UNIQUE` error of `--profile`: the profiles with that name.
public struct SkillsProfileCandidatesDetails: Codable, Equatable, Sendable {
  public struct Candidate: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let runtime: String

    public init(id: String, name: String, runtime: String) {
      self.id = id
      self.name = name
      self.runtime = runtime
    }
  }

  public let candidates: [Candidate]

  public init(candidates: [Candidate]) {
    self.candidates = candidates
  }
}

public struct SkillsCommandTargetStatus: Codable, Equatable, Sendable {
  public let id: String
  public let detected: Bool
  /// The link slot for this skill inside the target's skills directory.
  public let path: String
  public let status: SkillsCommandStatus
  /// Where a foreign or dangling link points; omitted for `installed`, `not_installed`, and a
  /// real file or directory occupying the slot.
  public let destination: String?

  public init(
    id: String,
    detected: Bool,
    path: String,
    status: SkillsCommandStatus,
    destination: String? = nil
  ) {
    self.id = id
    self.detected = detected
    self.path = path
    self.status = status
    self.destination = destination
  }
}

public struct SkillsChangePayload: Codable, Equatable, Sendable {
  public let scope: ProwlSkillScope
  /// The scope root: the home directory for `user`, the project root for `project`.
  public let root: String
  public let results: [SkillsCommandResult]
  /// Dedicated Homes, for user scope only; omitted for project scope.
  public let profiles: [SkillsCommandProfileChange]?
  /// Project-scope hygiene note; omitted for user scope.
  public let note: String?

  public init(
    scope: ProwlSkillScope,
    root: String,
    results: [SkillsCommandResult],
    profiles: [SkillsCommandProfileChange]? = nil,
    note: String? = nil
  ) {
    self.scope = scope
    self.root = root
    self.results = results
    self.profiles = profiles
    self.note = note
  }
}

public struct SkillsCommandResult: Codable, Equatable, Sendable {
  public let skill: String
  public let target: String
  public let path: String
  public let before: SkillsCommandStatus
  public let after: SkillsCommandStatus
  /// Why `uninstall` kept the item in a slot of a Dedicated Home (`occupied` or `tracked`).
  public let reason: SkillsProfileReason?
  /// Where a kept link points, when it does not point into a Prowl app.
  public let destination: String?

  public init(
    skill: String,
    target: String,
    path: String,
    before: SkillsCommandStatus,
    after: SkillsCommandStatus,
    reason: SkillsProfileReason? = nil,
    destination: String? = nil
  ) {
    self.skill = skill
    self.target = target
    self.path = path
    self.before = before
    self.after = after
    self.reason = reason
    self.destination = destination
  }
}

public struct SkillsPathPayload: Codable, Equatable, Sendable {
  public let skill: SkillsCommandSkillReference

  public init(skill: SkillsCommandSkillReference) {
    self.skill = skill
  }
}

public struct SkillsCommandSkillReference: Codable, Equatable, Sendable {
  public let id: String
  public let name: String
  public let audience: ProwlSkillAudience
  public let path: String

  public init(id: String, name: String, audience: ProwlSkillAudience, path: String) {
    self.id = id
    self.name = name
    self.audience = audience
    self.path = path
  }
}
