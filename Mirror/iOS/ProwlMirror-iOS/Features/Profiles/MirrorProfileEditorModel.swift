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
    // A new version of the same Profile is not another choice: the draft stays.
    didSet { if source?.id != oldValue?.id { sourceChanged() } }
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
  /// The values that the Mac has now for fields that the person also edited, after a change
  /// on the Mac. The draft keeps the person's values; a Save replaces these.
  private(set) var macValues: [String] = []
  var confirmation: Confirmation?
  /// The request that the Mac refused until the person confirms the unrestricted mode.
  private var refusedWrite: Write?

  /// False for a new Profile until the Mac has stored it.
  private(set) var isEditing: Bool
  /// The Profiles that a new Profile can copy.
  private(set) var sources: [MirrorLaunchProfile]
  /// The stored Profile that an edit starts from, as the person last saw it.
  private(set) var base: MirrorLaunchProfile?
  /// The name follows the agent and the model until the person types one.
  private var nameIsAutomatic: Bool
  /// The ID of a new Profile. It stays the same for the sends of one draft origin (an agent
  /// and a source), so the Mac stores one Profile however often the request is repeated.
  private var newProfileID = UUID()
  /// The agent and the source of the first add with `newProfileID` whose result is not
  /// known: its answer was lost. A Profile that the Mac has under that ID came from this
  /// origin. An add that the Mac refused stored nothing and leaves no record.
  private var unconfirmedAdd: AddOrigin?

  private struct AddOrigin: Equatable {
    let runtime: String
    let sourceID: String?
  }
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
  /// open: `error`, `notice` or `confirmation` then says why. The form does not change
  /// while this runs (the view locks it), so the answer is about the draft on screen.
  func save() async -> MirrorLaunchProfile? {
    guard canSave, let write = isEditing ? updateCommand() : addCommand() else { return nil }
    return await send(write)
  }

  /// The person confirmed the unrestricted mode. Sends the request that the Mac refused
  /// again, with the confirmation and nothing else changed, so the confirmation is for the
  /// version that the person saw.
  func confirmUnrestricted() async -> MirrorLaunchProfile? {
    guard let refusedWrite, !isSaving else { return nil }
    return await send(refusedWrite.confirmed)
  }

  private func send(_ write: Write) async -> MirrorLaunchProfile? {
    isSaving = true
    error = nil
    notice = nil
    macValues = []
    confirmation = nil
    refusedWrite = nil
    defer { isSaving = false }
    // A request ID belongs to one request body. Each save has a new one; a repeat after a
    // lost response keeps it (`MirrorSetupChannel.write`).
    switch await channel.write(write.command, requestID: UUID()) {
    case .answered(let json):
      return await finish(json, write: write)
    case .hostRestarted, .unreachable:
      // The add may be stored. Only the first such add counts: a later one with the same
      // ID cannot replace what the Mac has.
      if unconfirmedAdd == nil { unconfirmedAdd = write.addOrigin }
      return await reconcile(expected: write.expected)
    case .cancelled:
      if unconfirmedAdd == nil { unconfirmedAdd = write.addOrigin }
      return nil
    }
  }

  private struct Write {
    let command: MirrorCommandRequest.Command
    let expected: Expectation
    /// For an add: the agent and the source of the draft that this request carries.
    var addOrigin: AddOrigin?

    /// The same request with the confirmation of the unrestricted mode.
    var confirmed: Write {
      switch command {
      case .profilesAdd(var input):
        input.confirmUnrestricted = true
        return Write(command: .profilesAdd(input), expected: expected, addOrigin: addOrigin)
      case .profilesUpdate(var input):
        input.confirmUnrestricted = true
        return Write(command: .profilesUpdate(input), expected: expected)
      default:
        return self
      }
    }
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

  private func updateCommand() -> Write? {
    guard let base, let revision = base.revision else { return nil }
    let changes = changes
    return Write(
      command: .profilesUpdate(
        .init(
          id: base.id, baseRevision: revision, name: changes.name, model: changes.model,
          reasoningEffort: changes.effort, executionMode: changes.executionMode)),
      expected: .updated(
        id: base.id, name: changes.name, model: changes.model, effort: changes.effort,
        executionMode: changes.executionMode)
    )
  }

  private func addCommand() -> Write? {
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
        duplicateOf: source.id, sourceRevision: source.revision)
    } else {
      add = .init(
        id: id, name: trimmed(name), runtime: runtime.runtime,
        model: model.isEmpty ? nil : model,
        reasoningEffort: effort.isEmpty ? nil : effort,
        executionMode: mode)
    }
    return Write(
      command: .profilesAdd(add), expected: .added(id: id),
      addOrigin: AddOrigin(runtime: runtime.runtime, sourceID: source?.id))
  }

  private struct Stored: Decodable {
    let profile: MirrorLaunchProfile
    let created: Bool?
  }

  private func finish(_ json: MirrorJSON, write: Write) async -> MirrorLaunchProfile? {
    do {
      switch try MirrorSetupAnswer<Stored>(json) {
      case .success(let stored):
        // `created` false: the Mac had this Profile from an earlier save of this sheet
        // whose answer never arrived, and it stored nothing now.
        if stored.created == false { return adopt(stored.profile) }
        return stored.profile
      case .rejected(let rejection):
        switch rejection.code {
        case "UNRESTRICTED_NEEDS_CONFIRMATION":
          refusedWrite = write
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
      // The ID proves that an add of this sheet arrived. It can be an earlier one, sent
      // before the person changed the draft, so the stored Profile is compared too.
      if let stored = profiles.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) {
        return adopt(stored)
      }
      // The read worked and the Mac has no Profile with this ID. This read follows a Host
      // restart or a lost connection, so no add of this sheet is still on its way: the
      // result is known now, and the next add is the first one that can store the ID.
      unconfirmedAdd = nil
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
      let agentChanged = stored.runtime != base?.runtime
      rebase(on: stored)
      if agentChanged { notice = Self.agentChangedNotice(stored) }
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
      let agentChanged = stored.runtime != base.runtime
      rebase(on: stored)
      notice =
        agentChanged
        ? Self.agentChangedNotice(stored)
        : String(localized: "This Profile changed on the Mac. Check the values, then save again.")
    } else if let source {
      guard let stored = profiles.first(where: { $0.id == source.id }), stored.revision != nil else {
        error = String(localized: "The Profile to copy is no longer on the Mac.")
        return
      }
      // The same Profile with a new revision. The draft keeps what the person set and
      // follows the source for the rest; the name of a copy is the person's or automatic.
      merge(from: source, to: stored, includingName: false)
      sources = profiles.filter { $0.revision != nil }
      self.source = stored
      fillAutomaticName()
      notice =
        stored.runtime != source.runtime
        ? Self.agentChangedNotice(stored)
        : String(localized: "The Profile to copy changed on the Mac. Check the values, then save again.")
    }
  }

  private static func agentChangedNotice(_ stored: MirrorLaunchProfile) -> String {
    String(
      localized: """
        The agent of “\(stored.name)” changed on the Mac to \(MirrorAgentIcon.displayName(for: stored.runtime)). \
        Model, effort and mode now show the values of the Mac. Check them, then save again.
        """)
  }

  private func rebase(on stored: MirrorLaunchProfile) {
    guard let old = base else { return }
    merge(from: old, to: stored, includingName: true)
    base = stored
  }

  /// Moves the draft from one version of a stored Profile to a newer one. A field that the
  /// person did not edit takes the new value. A field that the person edited stays, and
  /// when the Mac changed it too, `macValues` names the value that a Save would replace.
  ///
  /// When the Mac changed the agent of the Profile, model, effort and mode of the draft
  /// belonged to the other agent: the draft shows the agent and these values of the Mac, and
  /// keeps only the name that the person typed.
  private func merge(from old: MirrorLaunchProfile, to new: MirrorLaunchProfile, includingName: Bool) {
    guard new.runtime == old.runtime else {
      if includingName, trimmed(name) == old.name { name = new.name }
      runtimeID = new.runtime
      model = new.model ?? ""
      effort = new.effort ?? ""
      executionMode = new.executionMode ?? Self.standardMode
      macValues = []
      return
    }
    var replaced: [String] = []
    func move(_ draft: inout String, _ oldValue: String, _ newValue: String, label: String, empty: String) {
      if trimmed(draft) == oldValue {
        draft = newValue
      } else if newValue != oldValue, trimmed(draft) != newValue {
        replaced.append("\(label): \(newValue.isEmpty ? empty : newValue)")
      }
    }
    let agentDefault = String(localized: "Agent default")
    if includingName {
      move(&name, old.name, new.name, label: String(localized: "Name"), empty: "")
    }
    move(&model, old.model ?? "", new.model ?? "", label: String(localized: "Model"), empty: agentDefault)
    move(
      &effort, old.effort ?? "", new.effort ?? "", label: String(localized: "Reasoning Effort"), empty: agentDefault)
    move(
      &executionMode, old.executionMode ?? Self.standardMode, new.executionMode ?? Self.standardMode,
      label: String(localized: "Mode"), empty: "")
    macValues = replaced
  }

  /// The Mac has a Profile under the ID of this sheet's new Profile. The save is done only
  /// when that Profile is what the draft says now. Otherwise the draft stays:
  /// - same agent and same source as the add that made it: the sheet goes on as an edit of
  ///   that Profile, and the next Save sends the differences with its revision;
  /// - another agent or another source: an update cannot make that Profile what the draft
  ///   says, so the draft gets a new ID and the next Save adds it as another Profile.
  ///
  /// The origin of the stored Profile is the one of the first add whose answer was lost.
  private func adopt(_ stored: MirrorLaunchProfile) -> MirrorLaunchProfile? {
    // Without a record the Profile is from the request that was just answered or read.
    let made = unconfirmedAdd ?? AddOrigin(runtime: stored.runtime, sourceID: source?.id)
    let sameOrigin = stored.runtime == runtimeID && made.sourceID == source?.id
    if sameOrigin, draftMatches(stored) { return stored }
    if sameOrigin {
      continueAsEdit(of: stored)
    } else {
      newProfileID = UUID()
      unconfirmedAdd = nil
      notice = String(
        localized: """
          The Mac already saved “\(stored.name)” from your earlier try, and it stays as it is. \
          Save again to add this draft as another Profile.
          """)
    }
    return nil
  }

  /// The stored Profile is what the draft says, in the stored form of each field.
  private func draftMatches(_ stored: MirrorLaunchProfile) -> Bool {
    trimmed(name) == stored.name
      && (runtime?.supportsModel != true || trimmed(model) == (stored.model ?? ""))
      && (runtime?.supportsReasoningEffort != true || trimmed(effort) == (stored.effort ?? ""))
      && (executionModes.isEmpty || executionMode == (stored.executionMode ?? Self.standardMode))
  }

  /// The Mac has the new Profile already, and the draft differs from it. The sheet goes on
  /// as an edit of that Profile, so the next Save sends the differences with its revision.
  private func continueAsEdit(of stored: MirrorLaunchProfile) {
    isEditing = true
    base = stored
    source = nil
    notice = String(
      localized: "The Mac already saved this Profile from your earlier try. Save again to apply your latest changes.")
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
