import Foundation
import Observation

/// Creates an Agent Profile on the Mac, or changes the basic fields of one (docs-ai 099).
///
/// The Mac stores the Profile. This model keeps the person's draft, sends only what changed,
/// and keeps the draft on screen until the Mac confirms the save.
@MainActor
@Observable
final class MirrorProfileEditorModel {
  enum Start: Equatable {
    /// A new Profile. `duplicating` is the first choice of source, when the Mac has Profiles.
    case new(duplicating: MirrorLaunchProfile?)
    case edit(MirrorLaunchProfile)
  }

  enum LoadState: Equatable {
    case loading
    case failed(String)
    case loaded
  }

  /// The Mac refused to store a Profile that runs unrestricted until the person confirms it.
  struct Confirmation: Equatable {
    /// True when the mode comes from the settings that the Profile keeps on the Mac, not
    /// from the mode on this screen.
    let fromMacSettings: Bool
  }

  static let standardMode = "standard"
  static let unrestrictedMode = "unrestricted"

  // MARK: Draft

  /// The Profile to copy, for a new Profile. Nil starts from an empty Profile.
  var source: MirrorLaunchProfile? {
    didSet { if source != oldValue { sourceChanged() } }
  }
  var runtimeID: String {
    didSet { if runtimeID != oldValue { runtimeChanged() } }
  }
  var name: String {
    didSet { if name != automaticName { nameIsAutomatic = false } }
  }
  var model: String {
    didSet { if model != oldValue { fillAutomaticName() } }
  }
  var effort: String
  var executionMode: String

  // MARK: State

  private(set) var loadState = LoadState.loading
  private(set) var runtimes: [MirrorProfileRuntime] = []
  private(set) var isSaving = false
  /// Why the last save did not finish. The draft stays as the person left it.
  private(set) var error: String?
  /// What the person must know before the next save, such as a change made on the Mac.
  private(set) var notice: String?
  var confirmation: Confirmation?

  let isEditing: Bool
  /// The Profiles that a new Profile can copy.
  let sources: [MirrorLaunchProfile]
  /// The stored Profile that an edit starts from, as the person last saw it.
  private(set) var base: MirrorLaunchProfile?
  /// The name follows the agent and the model until the person types one.
  private var nameIsAutomatic: Bool
  /// The ID of a new Profile. It stays the same for every send of this editor, so the Mac
  /// stores one Profile however often the request is repeated.
  private let newProfileID = UUID()
  private let channel: MirrorSetupChannel

  init(start: Start, profiles: [MirrorLaunchProfile], channel: MirrorSetupChannel) {
    self.channel = channel
    // A Profile without a revision comes from a Host that cannot change it.
    let sources = profiles.filter { $0.revision != nil }
    self.sources = sources
    switch start {
    case .edit(let profile):
      isEditing = true
      base = profile
      source = nil
      runtimeID = profile.runtime
      name = profile.name
      model = profile.model ?? ""
      effort = profile.effort ?? ""
      executionMode = profile.executionMode ?? Self.standardMode
      nameIsAutomatic = false
    case .new(let duplicating):
      isEditing = false
      let source = duplicating.flatMap { wanted in sources.first { $0.id == wanted.id } }
      self.source = source
      runtimeID = source?.runtime ?? ""
      name = source.map(Self.copyName) ?? ""
      model = source?.model ?? ""
      effort = source?.effort ?? ""
      executionMode = source?.executionMode ?? Self.standardMode
      nameIsAutomatic = true
    }
  }

  // MARK: Derived

  var runtime: MirrorProfileRuntime? { runtimes.first { $0.runtime == runtimeID } }

  /// Installed runtimes first, each group in the order of the Mac.
  var runtimeChoices: [MirrorProfileRuntime] { runtimes.filter(\.isInstalled) + runtimes.filter { !$0.isInstalled } }

  /// The agent can change only for a new Profile that copies nothing: a copy keeps the
  /// settings of its source, and the Mac resets most fields on a runtime change.
  var canChooseRuntime: Bool { !isEditing && source == nil }

  var modelSuggestions: [String] { runtime?.models.map(\.id) ?? [] }
  var effortSuggestions: [String] { runtime?.reasoningEfforts(for: trimmed(model)) ?? [] }
  var executionModes: [String] { runtime?.executionModes ?? [] }

  /// The stored Profile has settings that only the Mac shows and edits.
  var hasMacOnlySettings: Bool { (base ?? source)?.hasAdvanced == true }

  var canSave: Bool {
    guard loadState == .loaded, !isSaving, runtime != nil, !trimmed(name).isEmpty else { return false }
    return !isEditing || !changes.isEmpty
  }

  // MARK: Load

  func load() async {
    loadState = .loading
    struct Payload: Decodable { let runtimes: [MirrorProfileRuntime] }
    do {
      runtimes = try await channel.read(.profilesRuntimes(.init()), as: Payload.self).runtimes
      if runtime == nil, canChooseRuntime { runtimeID = runtimeChoices.first?.runtime ?? "" }
      loadState = .loaded
      fillAutomaticName()
    } catch {
      loadState = .failed(error.localizedDescription)
    }
  }

  // MARK: Save

  /// Saves the draft on the Mac. Returns the stored Profile, or nil when the draft stays
  /// open: `error`, `notice` or `confirmation` then says why.
  func save(confirmingUnrestricted: Bool = false) async -> MirrorLaunchProfile? {
    guard canSave else { return nil }
    isSaving = true
    error = nil
    notice = nil
    confirmation = nil
    defer { isSaving = false }
    let write = isEditing ? updateCommand(confirmingUnrestricted) : addCommand(confirmingUnrestricted)
    guard let write else { return nil }
    // A request ID belongs to one request body. Each save has a new one; a repeat after a
    // lost response keeps it (`MirrorSetupChannel.write`).
    switch await channel.write(write.command, requestID: UUID()) {
    case .answered(let json):
      return await finish(json, expected: write.expected)
    case .hostRestarted, .unreachable:
      return await reconcile(expected: write.expected)
    case .cancelled:
      return nil
    }
  }

  private struct Write {
    let command: MirrorCommandRequest.Command
    let expected: Expectation
  }

  /// What a read of `profiles` must show for the save to be done.
  private enum Expectation {
    case added(id: String)
    case updated(id: String, name: String?, model: String?, effort: String?, executionMode: String?)
  }

  /// The fields of an edit that differ from the stored Profile. Nil is "not changed"; an
  /// empty model or effort clears the field on the Mac.
  private var changes: (name: String?, model: String?, effort: String?, executionMode: String?, isEmpty: Bool) {
    guard let base else { return (nil, nil, nil, nil, true) }
    let name = trimmed(name) == base.name ? nil : trimmed(name)
    let model = trimmed(model) == (base.model ?? "") ? nil : trimmed(model)
    let effort = trimmed(effort) == (base.effort ?? "") ? nil : trimmed(effort)
    let mode = executionMode == (base.executionMode ?? Self.standardMode) ? nil : executionMode
    return (name, model, effort, mode, name == nil && model == nil && effort == nil && mode == nil)
  }

  private func updateCommand(_ confirmed: Bool) -> Write? {
    guard let base, let revision = base.revision else { return nil }
    let changes = changes
    return Write(
      command: .profilesUpdate(
        .init(
          id: base.id, baseRevision: revision, name: changes.name, model: changes.model,
          reasoningEffort: changes.effort, executionMode: changes.executionMode,
          confirmUnrestricted: confirmed ? true : nil)),
      expected: .updated(
        id: base.id, name: changes.name, model: changes.model, effort: changes.effort,
        executionMode: changes.executionMode)
    )
  }

  private func addCommand(_ confirmed: Bool) -> Write? {
    guard let runtime else { return nil }
    let id = newProfileID.uuidString
    let model = runtime.supportsModel ? trimmed(model) : ""
    let effort = runtime.supportsReasoningEffort ? trimmed(effort) : ""
    let mode = runtime.executionModes.contains(executionMode) ? executionMode : nil
    let add: MirrorCommandRequest.ProfileAdd
    if let source {
      // A copy sends only what differs from its source; the Mac copies the rest.
      add = .init(
        id: id, name: trimmed(name),
        model: model == (source.model ?? "") ? nil : model,
        reasoningEffort: effort == (source.effort ?? "") ? nil : effort,
        executionMode: mode == (source.executionMode ?? Self.standardMode) ? nil : mode,
        duplicateOf: source.id, sourceRevision: source.revision,
        confirmUnrestricted: confirmed ? true : nil)
    } else {
      add = .init(
        id: id, name: trimmed(name), runtime: runtime.runtime,
        model: model.isEmpty ? nil : model,
        reasoningEffort: effort.isEmpty ? nil : effort,
        executionMode: mode,
        confirmUnrestricted: confirmed ? true : nil)
    }
    return Write(command: .profilesAdd(add), expected: .added(id: id))
  }

  private struct Stored: Decodable { let profile: MirrorLaunchProfile }

  private func finish(_ json: MirrorJSON, expected: Expectation) async -> MirrorLaunchProfile? {
    do {
      switch try MirrorSetupAnswer<Stored>(json) {
      case .success(let stored):
        return stored.profile
      case .rejected(let rejection):
        switch rejection.code {
        case "UNRESTRICTED_NEEDS_CONFIRMATION":
          confirmation = Confirmation(fromMacSettings: rejection.details?.cause == "extra_arguments")
        case "PROFILE_CONFLICT":
          await takeChangesFromTheMac()
        default:
          error = rejection.message
        }
        return nil
      }
    } catch {
      self.error = error.localizedDescription
      return nil
    }
  }

  /// The response was lost and the write cannot be repeated. The save is done only when a
  /// read shows the result of this request; a list that merely loads is not proof.
  private func reconcile(expected: Expectation) async -> MirrorLaunchProfile? {
    let unconfirmed = String(localized: "The Mac did not confirm the save. Check the connection, then save again.")
    guard let profiles = try? await readProfiles() else {
      error = unconfirmed
      return nil
    }
    switch expected {
    case .added(let id):
      if let stored = profiles.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) { return stored }
      error = unconfirmed
    case .updated(let id, let name, let model, let effort, let mode):
      guard let stored = profiles.first(where: { $0.id == id }) else {
        error = String(localized: "This Profile is no longer on the Mac.")
        return nil
      }
      // The Mac trims text and stores an empty model or effort as "not set".
      let matches =
        (name == nil || name == stored.name)
        && (model == nil || model == (stored.model ?? ""))
        && (effort == nil || effort == (stored.effort ?? ""))
        && (mode == nil || mode == (stored.executionMode ?? Self.standardMode))
      if matches { return stored }
      rebase(on: stored)
      error = unconfirmed
    }
    return nil
  }

  /// Another writer changed the Profile after the person opened it. The draft keeps what
  /// the person edited and takes the new values of the Mac for the rest.
  private func takeChangesFromTheMac() async {
    guard let profiles = try? await readProfiles() else {
      error = String(localized: "This Profile changed on the Mac, and the new version could not be read. Try again.")
      return
    }
    if isEditing {
      guard let base, let stored = profiles.first(where: { $0.id == base.id }) else {
        error = String(localized: "This Profile is no longer on the Mac.")
        return
      }
      rebase(on: stored)
      notice = String(localized: "This Profile changed on the Mac. Check the values, then save again.")
    } else if let source {
      guard let stored = profiles.first(where: { $0.id == source.id }), stored.revision != nil else {
        error = String(localized: "The Profile to copy is no longer on the Mac.")
        return
      }
      // The same Profile with a new revision; the draft stays as it is.
      self.source = stored
      notice = String(localized: "The Profile to copy changed on the Mac. Check the values, then save again.")
    }
  }

  private func rebase(on stored: MirrorLaunchProfile) {
    guard let old = base else { return }
    if trimmed(name) == old.name { name = stored.name }
    if trimmed(model) == (old.model ?? "") { model = stored.model ?? "" }
    if trimmed(effort) == (old.effort ?? "") { effort = stored.effort ?? "" }
    if executionMode == (old.executionMode ?? Self.standardMode) {
      executionMode = stored.executionMode ?? Self.standardMode
    }
    base = stored
  }

  private func readProfiles() async throws -> [MirrorLaunchProfile] {
    struct Payload: Decodable { let profiles: [MirrorLaunchProfile] }
    return try await channel.read(.profiles(.init()), as: Payload.self).profiles
  }

  // MARK: Draft rules

  private func sourceChanged() {
    guard !isEditing else { return }
    if let source {
      runtimeID = source.runtime
      model = source.model ?? ""
      effort = source.effort ?? ""
      executionMode = source.executionMode ?? Self.standardMode
    } else {
      executionMode = Self.standardMode
    }
    fillAutomaticName()
  }

  private func runtimeChanged() {
    guard canChooseRuntime else { return }
    // Model, effort and mode belong to the agent that was selected.
    model = ""
    effort = ""
    executionMode = Self.standardMode
    fillAutomaticName()
  }

  private var automaticName: String {
    if let source { return Self.copyName(source) }
    guard let runtime else { return "" }
    let model = trimmed(model)
    return model.isEmpty ? runtime.name : "\(runtime.name) · \(model)"
  }

  private func fillAutomaticName() {
    guard !isEditing, nameIsAutomatic else { return }
    name = automaticName
    nameIsAutomatic = true
  }

  private static func copyName(_ source: MirrorLaunchProfile) -> String {
    String(localized: "\(source.name) Copy")
  }

  private func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespaces) }
}
