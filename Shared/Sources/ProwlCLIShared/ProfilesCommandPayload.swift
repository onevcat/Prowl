import Foundation

public struct ProfilesCommandPayload: Codable, Sendable, Equatable {
  public let count: Int
  public let profiles: [ProfilesCommandProfile]

  public init(count: Int, profiles: [ProfilesCommandProfile]) {
    self.count = count
    self.profiles = profiles
  }
}

public struct ProfilesCommandProfile: Codable, Sendable, Equatable {
  public let id: String
  public let name: String
  public let enabled: Bool
  public let runtime: String
  public let availability: ProfilesCommandAvailability
  /// The model and reasoning effort the Profile passes to its agent, when set.
  public let model: String?
  public let reasoningEffort: String?
  /// The SF Symbol the user chose for the Profile, when set.
  public let icon: String?
  /// An opaque token of the stored Profile (docs-ai 099). It changes when any field
  /// changes and after a restart of Prowl. `profiles update` and a duplicate carry it.
  public let revision: String?
  /// The mode the Profile selects.
  public let executionMode: String?
  /// The mode that takes effect: Extra Arguments can make a `standard` Profile unrestricted.
  public let effectiveExecutionMode: ProfilesCommandEffectiveExecutionMode?
  /// True when the Profile has environment rows, Extra Arguments or a Dedicated Home.
  public let hasAdvanced: Bool?
  /// True when a launch in a Git repository or worktree of Prowl skips the folder trust prompt
  /// of the runtime (docs-ai 103/007).
  public let trustProjectFolders: Bool?
  /// What the Profile is for, in the words of the person, when set (docs-ai 103.045). It can have more than one line.
  public let description: String?

  public init(
    id: String,
    name: String,
    enabled: Bool,
    runtime: String,
    availability: ProfilesCommandAvailability,
    model: String? = nil,
    reasoningEffort: String? = nil,
    icon: String? = nil,
    revision: String? = nil,
    executionMode: String? = nil,
    effectiveExecutionMode: ProfilesCommandEffectiveExecutionMode? = nil,
    hasAdvanced: Bool? = nil,
    trustProjectFolders: Bool? = nil,
    description: String? = nil
  ) {
    self.id = id
    self.name = name
    self.enabled = enabled
    self.runtime = runtime
    self.availability = availability
    self.model = model
    self.reasoningEffort = reasoningEffort
    self.icon = icon
    self.revision = revision
    self.executionMode = executionMode
    self.effectiveExecutionMode = effectiveExecutionMode
    self.hasAdvanced = hasAdvanced
    self.trustProjectFolders = trustProjectFolders
    self.description = description
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, enabled, runtime, availability, model, icon, revision, description
    case reasoningEffort = "reasoning_effort"
    case executionMode = "execution_mode"
    case effectiveExecutionMode = "effective_execution_mode"
    case hasAdvanced = "has_advanced"
    case trustProjectFolders = "trust_project_folders"
  }
}

public enum ProfilesCommandEffectiveExecutionMode: String, Codable, Sendable, Equatable {
  case standard
  case unrestricted
  /// Extra Arguments are present and Prowl does not read an unrestricted mode from them.
  case followsExtraArguments = "follows_extra_arguments"
}

public struct ProfilesCommandAvailability: Codable, Sendable, Equatable {
  public let status: ProfilesCommandAvailabilityStatus
  public let reason: String?

  public init(status: ProfilesCommandAvailabilityStatus, reason: String? = nil) {
    self.status = status
    self.reason = reason
  }
}

public enum ProfilesCommandAvailabilityStatus: String, Codable, Sendable, Equatable {
  case available
  case unavailable
  case unknown
}

/// `profiles runtimes` (docs-ai 099): what a Profile of each runtime can set.
public struct ProfilesRuntimesCommandPayload: Codable, Sendable, Equatable {
  public let count: Int
  public let runtimes: [ProfilesCommandRuntime]

  public init(count: Int, runtimes: [ProfilesCommandRuntime]) {
    self.count = count
    self.runtimes = runtimes
  }
}

public struct ProfilesCommandRuntime: Codable, Sendable, Equatable {
  public let runtime: String
  public let name: String
  public let availability: ProfilesCommandAvailability
  public let supportsModel: Bool
  public let supportsReasoningEffort: Bool
  /// The modes a Profile of this runtime can select. Empty when the runtime has no choice.
  public let executionModes: [String]
  /// True when a Profile of this runtime can set Trust Project Folders (docs-ai 103/007).
  public let supportsProjectTrust: Bool?
  /// Suggested models, best first. A Profile can also carry a model that is not listed.
  public let models: [ProfilesCommandModel]
  /// Suggested reasoning efforts for a model without its own list.
  public let reasoningEfforts: [String]

  public init(
    runtime: String,
    name: String,
    availability: ProfilesCommandAvailability,
    supportsModel: Bool,
    supportsReasoningEffort: Bool,
    executionModes: [String],
    supportsProjectTrust: Bool? = nil,
    models: [ProfilesCommandModel],
    reasoningEfforts: [String]
  ) {
    self.runtime = runtime
    self.name = name
    self.availability = availability
    self.supportsModel = supportsModel
    self.supportsReasoningEffort = supportsReasoningEffort
    self.executionModes = executionModes
    self.supportsProjectTrust = supportsProjectTrust
    self.models = models
    self.reasoningEfforts = reasoningEfforts
  }

  private enum CodingKeys: String, CodingKey {
    case runtime, name, availability, models
    case supportsModel = "supports_model"
    case supportsReasoningEffort = "supports_reasoning_effort"
    case executionModes = "execution_modes"
    case supportsProjectTrust = "supports_project_trust"
    case reasoningEfforts = "reasoning_efforts"
  }
}

public struct ProfilesCommandModel: Codable, Sendable, Equatable {
  public let id: String
  /// The reasoning efforts this model accepts, when the catalog of the agent lists them.
  public let reasoningEfforts: [String]?

  public init(id: String, reasoningEfforts: [String]? = nil) {
    self.id = id
    self.reasoningEfforts = reasoningEfforts
  }

  private enum CodingKeys: String, CodingKey {
    case id
    case reasoningEfforts = "reasoning_efforts"
  }
}

/// `profiles add` and `profiles update` (docs-ai 099): the stored Profile.
public struct ProfilesWriteCommandPayload: Codable, Sendable, Equatable {
  public let profile: ProfilesCommandProfile
  /// `profiles add` only: false when a Profile with the requested ID was there already.
  public let created: Bool?

  public init(profile: ProfilesCommandProfile, created: Bool? = nil) {
    self.profile = profile
    self.created = created
  }
}

/// `details` of `UNRESTRICTED_NEEDS_CONFIRMATION`.
public struct ProfilesUnrestrictedDetails: Codable, Sendable, Equatable {
  public let effectiveExecutionMode: ProfilesCommandEffectiveExecutionMode
  public let cause: Cause

  public enum Cause: String, Codable, Sendable, Equatable {
    case executionMode = "execution_mode"
    case extraArguments = "extra_arguments"
  }

  public init(effectiveExecutionMode: ProfilesCommandEffectiveExecutionMode, cause: Cause) {
    self.effectiveExecutionMode = effectiveExecutionMode
    self.cause = cause
  }

  private enum CodingKeys: String, CodingKey {
    case cause
    case effectiveExecutionMode = "effective_execution_mode"
  }
}
