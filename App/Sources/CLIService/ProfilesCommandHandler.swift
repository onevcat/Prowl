import Foundation
import ProwlCLIShared
import Sharing

struct ProfilesRuntimeSnapshot {
  let profiles: [AgentProfile]
  let probeResults: [AgentProfileRuntime: AgentRuntimeAvailabilityProbeResult]
}

/// `profiles list`, `profiles runtimes`, `profiles add` and `profiles update`.
///
/// The two writes (docs-ai 099) change `@Shared(.userGlobalSettings)` through the write layer
/// of `AgentProfileWrites.swift`. Each one tests the revision, builds the Profile and stores
/// it inside one `withLock`, so no other writer can change the Profile between the test and
/// the write. A request that fails throws out of the `withLock`, which then writes no file.
final class ProfilesCommandHandler: CommandHandler {
  typealias SnapshotProvider = @MainActor () throws -> ProfilesRuntimeSnapshot

  struct Environment {
    /// Starts the login-shell probe and waits for it, so `profiles runtimes` reports
    /// `available` or `unavailable` and not `unknown`.
    var refreshAvailability: @MainActor () async -> Void = { await AgentRuntimeAvailabilityProbe.refresh() }
    var modelCatalog: @Sendable (AgentProfileRuntime) async -> AgentModelCatalog? = {
      await AgentModelCatalogLoader.load(for: $0, dedicatedHome: nil)
    }
    var signer = AgentProfileRevisionSigner()
    var iconStore = AgentProfileIconStore.liveValue
  }

  private let snapshotProvider: SnapshotProvider
  private let environment: Environment

  init(environment: Environment = Environment(), snapshotProvider: @escaping SnapshotProvider) {
    self.environment = environment
    self.snapshotProvider = snapshotProvider
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    switch envelope.command {
    case .profiles:
      return list()
    case .profilesRuntimes:
      return await runtimes()
    case .profilesAdd(let input):
      return write(command: envelope.command.name) { try add(input) }
    case .profilesUpdate(let input):
      return write(command: envelope.command.name) { try update(input) }
    default:
      return failure(command: envelope.command.name, .failed("This is not a profiles command."))
    }
  }

  // MARK: - Read

  private func list() -> CommandResponse {
    do {
      let snapshot = try snapshotProvider()
      let payload = ProfilesCommandPayload(
        count: snapshot.profiles.count,
        profiles: try snapshot.profiles.map { try item(for: $0, probeResults: snapshot.probeResults) }
      )
      return try success(command: "profiles", payload)
    } catch {
      return failure(command: "profiles", .failed("Failed to list Agent Profiles."))
    }
  }

  private func runtimes() async -> CommandResponse {
    let command = "profiles.runtimes"
    await environment.refreshAvailability()
    do {
      let snapshot = try snapshotProvider()
      var items: [ProfilesCommandRuntime] = []
      for runtime in AgentProfileRuntime.allCases {
        guard let adapter = AgentRuntimeAdapterRegistry.profileAdapter(for: runtime) else { continue }
        let stored = snapshot.profiles.filter { $0.runtime == runtime }
        let catalog = adapter.supportsModelSelection ? await environment.modelCatalog(runtime) : nil
        let catalogModels = (catalog.map { $0.primary + $0.overflow } ?? []).map {
          ProfilesCommandModel(id: $0.id, reasoningEfforts: $0.reasoningEfforts)
        }
        // A value that a stored Profile uses is a suggestion too: the account can run it.
        let storedModels = Self.unique(stored.compactMap { Self.nonEmpty($0.model) })
          .filter { id in !catalogModels.contains { $0.id == id } }
          .map { ProfilesCommandModel(id: $0) }
        items.append(
          ProfilesCommandRuntime(
            runtime: runtime.rawValue,
            name: adapter.displayName,
            availability: availability(for: runtime, probeResult: snapshot.probeResults[runtime]),
            supportsModel: adapter.supportsModelSelection,
            supportsReasoningEffort: adapter.supportsReasoningEffort,
            executionModes: adapter.executionModeOptions.map(\.rawValue),
            supportsProjectTrust: adapter.projectTrust != nil,
            models: adapter.supportsModelSelection ? catalogModels + storedModels : [],
            reasoningEfforts: adapter.supportsReasoningEffort
              ? Self.unique(
                adapter.reasoningEffortSuggestions + stored.compactMap { Self.nonEmpty($0.reasoningEffort) })
              : []
          )
        )
      }
      return try success(command: command, ProfilesRuntimesCommandPayload(count: items.count, runtimes: items))
    } catch {
      return failure(command: command, .failed("Failed to list agent runtimes."))
    }
  }

  // MARK: - Write

  private func add(_ input: ProfilesAddInput) throws -> ProfilesWriteCommandPayload {
    guard let id = UUID(uuidString: input.id) else {
      throw Failure.invalidArgument("id must be a UUID.")
    }
    @Shared(.userGlobalSettings) var settings
    // A repeat of the request returns the stored Profile, before any other test: after a
    // restart of Prowl the revision of the source is new, and the repeat must not conflict.
    // This is a read outside `withLock`: a `withLock` that returns writes the whole settings
    // file again, also when its body changed nothing, and a repeat must not replace an edit
    // that the person made to the file in the meantime. `addAgentProfile` below still
    // refuses a known ID.
    if let existing = settings.agentProfiles.first(where: { $0.id == id }) {
      return ProfilesWriteCommandPayload(profile: try item(for: existing), created: false)
    }
    let profile = try $settings.withLock { settings -> AgentProfile in
      var candidate = try newProfile(id: id, input: input, in: settings)
      try apply(
        Fields(
          name: input.name, model: input.model, reasoningEffort: input.reasoningEffort,
          executionMode: input.executionMode, trustProjectFolders: input.trustProjectFolders),
        to: &candidate
      )
      try requireConfirmation(for: candidate, confirmed: input.confirmUnrestricted)
      copyIconImage(to: &candidate, duplicateOf: input.duplicateOf)
      settings.addAgentProfile(candidate)
      guard let stored = settings.agentProfiles.first(where: { $0.id == id }) else {
        throw Failure.failed("Failed to add the Agent Profile.")
      }
      return stored
    }
    do {
      try requireSaved($settings) { $0.removeAgentProfile(id) }
    } catch {
      if let filename = profile.icon?.storedImageFilename {
        environment.iconStore.removeImage(filename, id)
      }
      throw error
    }
    return ProfilesWriteCommandPayload(profile: try item(for: profile), created: true)
  }

  private func newProfile(
    id: UUID,
    input: ProfilesAddInput,
    in settings: UserGlobalSettings
  ) throws -> AgentProfile {
    guard let duplicateOf = input.duplicateOf else {
      guard let rawRuntime = input.runtime, let runtime = AgentProfileRuntime(rawValue: rawRuntime) else {
        throw Failure.invalidArgument("runtime must be one of the runtimes that 'profiles runtimes' lists.")
      }
      guard input.name != nil else {
        throw Failure.invalidArgument("name is required.")
      }
      return AgentProfile(id: id, name: "", runtime: runtime)
    }
    guard let sourceID = UUID(uuidString: duplicateOf),
      let source = settings.agentProfiles.first(where: { $0.id == sourceID })
    else {
      throw Failure.notFound("No Agent Profile has the ID of duplicate_of.")
    }
    guard let sourceRevision = input.sourceRevision else {
      throw Failure.invalidArgument("source_revision is required with duplicate_of.")
    }
    guard try environment.signer.revision(of: source) == sourceRevision else {
      throw Failure.conflict
    }
    if let runtime = input.runtime, runtime != source.runtime.rawValue {
      throw Failure.invalidArgument("A duplicate keeps the runtime of its source.")
    }
    // The copy keeps Extra Arguments and environment rows, which never leave the Mac. It
    // does not keep the Dedicated Home: the new ID would get an empty home with no login.
    var copy = source
    copy.id = id
    copy.name = "\(source.name) Copy"
    copy.isEnabled = true
    copy.bindsDedicatedHome = false
    return copy
  }

  /// An icon image is in the folder of its profile, so a duplicate needs its own copy. Without
  /// the image the duplicate uses the brand icon.
  private func copyIconImage(to profile: inout AgentProfile, duplicateOf: String?) {
    guard let filename = profile.icon?.storedImageFilename,
      let sourceID = duplicateOf.flatMap(UUID.init(uuidString:))
    else { return }
    do {
      try environment.iconStore.copyImage(filename, sourceID, profile.id)
    } catch {
      profile.icon = nil
    }
  }

  private func update(_ input: ProfilesUpdateInput) throws -> ProfilesWriteCommandPayload {
    guard let id = UUID(uuidString: input.id) else {
      throw Failure.invalidArgument("id must be a UUID.")
    }
    let fields = Fields(
      name: input.name, model: input.model, reasoningEffort: input.reasoningEffort,
      executionMode: input.executionMode, trustProjectFolders: input.trustProjectFolders)
    guard !fields.isEmpty else {
      throw Failure.invalidArgument("Give at least one field to change.")
    }
    @Shared(.userGlobalSettings) var settings
    let (previous, profile) = try $settings.withLock { settings -> (AgentProfile, AgentProfile) in
      guard let stored = settings.agentProfiles.first(where: { $0.id == id }) else {
        throw Failure.notFound("No Agent Profile has this ID.")
      }
      guard try environment.signer.revision(of: stored) == input.baseRevision else {
        throw Failure.conflict
      }
      var candidate = stored
      try apply(fields, to: &candidate)
      try requireConfirmation(for: candidate, confirmed: input.confirmUnrestricted)
      guard let updated = settings.updateAgentProfile(id, { $0 = candidate }) else {
        throw Failure.failed("Failed to update the Agent Profile.")
      }
      return (stored, updated)
    }
    try requireSaved($settings) { settings in
      _ = settings.updateAgentProfile(id) { $0 = previous }
    }
    return ProfilesWriteCommandPayload(profile: try item(for: profile))
  }

  /// A write changes the shared value first and the settings file next. When the file cannot
  /// be written, the change would be gone after a restart, and a repeat of an `add` would find
  /// its ID and report the Profile as stored. So `undo` takes the change out of the shared
  /// value again, and the command fails. Every step runs on the main actor with no suspension,
  /// so no other writer sees the change in between.
  private func requireSaved(
    _ settings: Shared<UserGlobalSettings>,
    undo: (inout UserGlobalSettings) -> Void
  ) throws {
    guard settings.saveError != nil else { return }
    settings.withLock(undo)
    throw Failure.failed("Prowl could not write its settings file. The Agent Profile was not stored.")
  }

  /// The fields that a caller can set. Nil means "not given".
  private struct Fields {
    var name: String?
    var model: String?
    var reasoningEffort: String?
    var executionMode: String?
    var trustProjectFolders: Bool?

    var isEmpty: Bool {
      name == nil && model == nil && reasoningEffort == nil && executionMode == nil && trustProjectFolders == nil
    }
  }

  private func apply(_ fields: Fields, to profile: inout AgentProfile) throws {
    let adapter = AgentRuntimeAdapterRegistry.profileAdapter(for: profile.runtime)
    let runtimeName = AgentRuntimeAdapterRegistry.displayName(for: profile.runtime)
    if let name = try Self.text(fields.name, name: "name") {
      guard !name.isEmpty else { throw Failure.invalidArgument("name must not be blank.") }
      profile.name = name
    }
    if let model = try Self.text(fields.model, name: "model") {
      guard adapter?.supportsModelSelection == true else {
        throw Failure.invalidArgument("\(runtimeName) has no model setting.")
      }
      profile.model = model.isEmpty ? nil : model
    }
    if let effort = try Self.text(fields.reasoningEffort, name: "reasoning_effort") {
      guard adapter?.supportsReasoningEffort == true else {
        throw Failure.invalidArgument("\(runtimeName) has no reasoning effort setting.")
      }
      profile.reasoningEffort = effort.isEmpty ? nil : effort
    }
    if let rawMode = fields.executionMode {
      guard let mode = AgentExecutionMode(rawValue: rawMode) else {
        throw Failure.invalidArgument("execution_mode must be 'standard' or 'unrestricted'.")
      }
      guard mode == .standard || adapter?.executionModeOptions.contains(mode) == true else {
        throw Failure.invalidArgument("\(runtimeName) has no \(rawMode) mode.")
      }
      profile.executionMode = mode
    }
    if let trusts = fields.trustProjectFolders {
      // Turning it off is always allowed, also for a runtime with no mapping.
      guard !trusts || adapter?.projectTrust != nil else {
        throw Failure.invalidArgument("\(runtimeName) has no folder trust setting.")
      }
      profile.trustsProjectFolders = trusts
    }
  }

  private static let maximumTextBytes = 256

  /// The trimmed value of a text field, or nil when the caller did not give it. These
  /// values go to the command line of the agent, so control characters are refused.
  private static func text(_ value: String?, name: String) throws -> String? {
    guard let value else { return nil }
    guard value.utf8.count <= maximumTextBytes else {
      throw Failure.invalidArgument("\(name) must be at most \(maximumTextBytes) UTF-8 bytes.")
    }
    guard !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
      throw Failure.invalidArgument("\(name) must not contain control characters.")
    }
    return value.trimmingCharacters(in: .whitespaces)
  }

  /// The rule is about the mode that takes effect, not the picker value: a duplicate keeps
  /// Extra Arguments, so a Profile that selects Standard can run unrestricted.
  private func requireConfirmation(for profile: AgentProfile, confirmed: Bool) throws {
    guard profile.effectiveExecutionMode == .unrestricted, !confirmed else { return }
    let selectable = AgentRuntimeAdapterRegistry.profileAdapter(for: profile.runtime)?.executionModeOptions ?? []
    let fromPicker = profile.executionMode == .unrestricted && selectable.contains(.unrestricted)
    throw Failure.unrestrictedNeedsConfirmation(
      ProfilesUnrestrictedDetails(
        effectiveExecutionMode: .unrestricted,
        cause: fromPicker ? .executionMode : .extraArguments
      )
    )
  }

  // MARK: - Payload

  private func item(for profile: AgentProfile) throws -> ProfilesCommandProfile {
    try item(for: profile, probeResults: try snapshotProvider().probeResults)
  }

  private func item(
    for profile: AgentProfile,
    probeResults: [AgentProfileRuntime: AgentRuntimeAvailabilityProbeResult]
  ) throws -> ProfilesCommandProfile {
    let effectiveMode: ProfilesCommandEffectiveExecutionMode =
      switch profile.effectiveExecutionMode {
      case .standard: .standard
      case .unrestricted: .unrestricted
      case .followsExtraArguments: .followsExtraArguments
      }
    return ProfilesCommandProfile(
      id: profile.id.uuidString,
      name: profile.name,
      enabled: profile.isEnabled,
      runtime: profile.runtime.rawValue,
      availability: availability(for: profile.runtime, probeResult: probeResults[profile.runtime]),
      model: Self.nonEmpty(profile.model),
      reasoningEffort: Self.nonEmpty(profile.reasoningEffort),
      icon: profile.icon?.symbolName,
      revision: try environment.signer.revision(of: profile),
      executionMode: profile.executionMode.rawValue,
      effectiveExecutionMode: effectiveMode,
      hasAdvanced: !profile.environmentOverrides.isEmpty
        || Self.nonEmpty(profile.extraArguments) != nil
        || profile.bindsDedicatedHome,
      trustProjectFolders: profile.appliesProjectTrust,
      description: Self.nonEmpty(profile.description)
    )
  }

  private func availability(
    for runtime: AgentProfileRuntime,
    probeResult: AgentRuntimeAvailabilityProbeResult?
  ) -> ProfilesCommandAvailability {
    guard let probeResult else {
      return ProfilesCommandAvailability(
        status: .unknown,
        reason: "Availability check has not completed"
      )
    }
    if probeResult.isAvailable {
      return ProfilesCommandAvailability(status: .available)
    }
    let name = AgentRuntimeAdapterRegistry.displayName(for: runtime)
    return ProfilesCommandAvailability(
      status: .unavailable,
      reason: "\(name) is not on your shell's PATH"
    )
  }

  private static func nonEmpty(_ value: String?) -> String? {
    guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
    return value
  }

  private static func unique(_ values: [String]) -> [String] {
    var seen: Set<String> = []
    return values.filter { seen.insert($0).inserted }
  }

  // MARK: - Response

  private enum Failure: Error {
    case invalidArgument(String)
    case notFound(String)
    case conflict
    case unrestrictedNeedsConfirmation(ProfilesUnrestrictedDetails)
    case failed(String)
  }

  private func write(
    command: String,
    _ body: () throws -> ProfilesWriteCommandPayload
  ) -> CommandResponse {
    do {
      return try success(command: command, try body())
    } catch let failure as Failure {
      return self.failure(command: command, failure)
    } catch {
      return failure(command: command, .failed("Failed to store the Agent Profile."))
    }
  }

  private func success(command: String, _ payload: some Encodable) throws -> CommandResponse {
    CommandResponse(
      ok: true,
      command: command,
      schemaVersion: "prowl.cli.\(command).v1",
      data: try RawJSON(encoding: payload)
    )
  }

  private func failure(command: String, _ failure: Failure) -> CommandResponse {
    let error: CommandError =
      switch failure {
      case .invalidArgument(let message):
        CommandError(code: CLIErrorCode.invalidArgument, message: message)
      case .notFound(let message):
        CommandError(code: CLIErrorCode.profileNotFound, message: message)
      case .conflict:
        CommandError(
          code: CLIErrorCode.profileConflict,
          message: "The Agent Profile changed after it was read. Read it again, then repeat the change."
        )
      case .unrestrictedNeedsConfirmation(let details):
        CommandError(
          code: CLIErrorCode.unrestrictedNeedsConfirmation,
          message: details.cause == .executionMode
            ? "This Agent Profile runs unrestricted. Repeat the request with the confirmation."
            : "The Extra Arguments of this Agent Profile make it run unrestricted. Repeat with the confirmation.",
          details: try? RawJSON(encoding: details)
        )
      case .failed(let message):
        CommandError(code: CLIErrorCode.profilesFailed, message: message)
      }
    return CommandResponse(ok: false, command: command, schemaVersion: "prowl.cli.\(command).v1", error: error)
  }
}
