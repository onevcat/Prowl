import Foundation

/// The write layer for stored Agent Profiles (docs-ai 099 A1). A writer (the Settings pane,
/// and the CLI commands of 099 B1) adds, changes or removes a Profile through these methods,
/// inside one `withLock` of `@Shared(.userGlobalSettings)`. A method changes only the
/// Profile it names, so a write never replaces a change that another writer made to a
/// different Profile or a different setting.
nonisolated extension UserGlobalSettings {
  /// Appends a Profile. A Profile with a blank name or a known ID is not stored.
  mutating func addAgentProfile(_ profile: AgentProfile) {
    agentProfiles = AgentProfile.normalizedProfiles(agentProfiles + [profile])
  }

  /// Applies `change` to the stored Profile with this ID and returns the result, or nil
  /// when there is no such Profile. `change` gets the stored value, so the caller sets only
  /// the fields it means to change.
  ///
  /// A blank name is not stored: decode-time normalization drops a Profile with a blank
  /// name, which would delete it (and orphan a bound home) on the next load. The Profile
  /// keeps its last stored name instead.
  @discardableResult
  mutating func updateAgentProfile(
    _ id: AgentProfile.ID,
    _ change: (inout AgentProfile) -> Void
  ) -> AgentProfile? {
    guard let index = agentProfiles.firstIndex(where: { $0.id == id }) else { return nil }
    let stored = agentProfiles[index]
    var profile = stored
    change(&profile)
    profile.id = stored.id
    profile.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
    if profile.name.isEmpty {
      profile.name = stored.name
    }
    agentProfiles[index] = profile
    return profile
  }

  mutating func removeAgentProfile(_ id: AgentProfile.ID) {
    agentProfiles.removeAll { $0.id == id }
  }
}

nonisolated extension AgentProfile {
  /// Changes the runtime. Model, effort, literal CLI arguments, environment overrides, the
  /// unrestricted approval and folder trust belong to the runtime that was selected, so they
  /// are reset: the new CLI needs its own explicit confirmation before it can bypass safeguards.
  mutating func changeRuntime(to newRuntime: AgentProfileRuntime) {
    guard runtime != newRuntime else { return }
    runtime = newRuntime
    model = nil
    reasoningEffort = nil
    extraArguments = ""
    environmentOverrides = []
    executionMode = .standard
    trustsProjectFolders = false
    if AgentRuntimeAdapterRegistry.profileAdapter(for: newRuntime)?.supportsAccountIsolation != true {
      bindsDedicatedHome = false
    }
  }
}
