import Foundation

/// Lets the `prowl` commands of a Mission member reach Prowl from the sandbox of Codex (docs-ai 103.045).
///
/// The sandbox blocks each socket while its network is off, so Codex asks the person at each command. These
/// values let one socket through and nothing else: no TCP, no other socket. Codex opens the network of the
/// sandbox and puts its proxy in front of it, so a version that does not know the proxy must never get them.
nonisolated enum CodexSocketAllowance {
  /// The first version in which the values were measured.
  private static let minimumVersion = [0, 179, 0]

  /// A preview of the minimum was not measured.
  static func isSupported(versionOutput: String) -> Bool {
    CodexVersionProbe.isAtLeast(minimumVersion, versionOutput: versionOutput, countsPreview: false)
  }

  /// Stands in the typed command. The real value has the path, and rides in the environment of the pane.
  static let socketsPlaceholder = "features.network_proxy.unix_sockets={}"
  private static let socketsKey = "features.network_proxy.unix_sockets="

  /// Whether a pane with this environment has the values, so its agent reaches nothing but Prowl.
  static func isIn(environment: [String: String]) -> Bool {
    environment.contains { $0.key.hasPrefix("PROWL_LAUNCH_HOOK_ARG_") && $0.value.hasPrefix(socketsKey) }
  }

  static func applying(
    socketPath: String, to invocation: AgentInvocation, promptArgumentIndex: Int?
  ) -> AgentHookPreparedInvocation? {
    guard
      let data = try? JSONSerialization.data(
        withJSONObject: socketPath, options: [.fragmentsAllowed, .withoutEscapingSlashes]),
      let path = String(data: data, encoding: .utf8)
    else { return nil }
    var arguments = invocation.arguments
    let index = ManagedHookSettings.insertionIndex(promptArgumentIndex: promptArgumentIndex, arguments: arguments)
    let values = [
      "-c", "sandbox_workspace_write.network_access=true",
      "-c", "features.network_proxy.enabled=true",
      "-c", socketsPlaceholder,
    ]
    arguments.insert(contentsOf: values, at: index)
    return AgentHookPreparedInvocation(
      invocation: AgentInvocation(executable: invocation.executable, arguments: arguments),
      argumentValues: [
        index + values.count - 1:
          "features.network_proxy.unix_sockets={\(path)=\"allow\"}"
      ])
  }
}

/// The part of the settings that decides about the sandbox.
nonisolated struct CodexSandboxSettings: Equatable, Sendable {
  /// Nil when nothing sets it. Codex then uses `workspace-write` as soon as the person answered its folder question.
  var mode: String?
  var opensNetwork = false
  /// A permission profile, a network proxy, or settings of a folder that Codex does not use yet.
  var hasOtherRules = false
  /// The folders that the person added, with full paths. Nil when a Codex profile makes them unclear.
  var writableRoots: [String]? = []

  /// True only when the sandbox can write in the worktree and has no network. Then nothing of the person gets lost.
  var needsSocketAllowance: Bool {
    (mode == nil || mode == "workspace-write") && !opensNetwork && !hasOtherRules
  }

  /// The folders that must stay writable when Prowl adds its own. Nil when Prowl must not change the list.
  var extendableWritableRoots: [String]? {
    (mode == nil || mode == "workspace-write") && !hasOtherRules ? writableRoots : nil
  }

  /// A profile of Codex adds to the base. Each value that forbids the allowance counts, also when the other
  /// file replaces it.
  func adding(profile: CodexSandboxSettings) -> CodexSandboxSettings {
    CodexSandboxSettings(
      mode: profile.mode ?? mode,
      opensNetwork: opensNetwork || profile.opensNetwork,
      hasOtherRules: hasOtherRules || profile.hasOtherRules,
      // An empty list of the profile can replace the base or say nothing. Codex answers both in the same way.
      writableRoots: profile.writableRoots == [] && writableRoots != [] ? nil : profile.writableRoots)
  }

  /// Nil when the answer of `config/read` is not readable.
  static func decode(from transcript: Data) -> CodexSandboxSettings? {
    guard let result = try? CodexConfigReadProtocol.result(from: transcript),
      let config = result["config"] as? [String: Any]
    else { return nil }
    func isSet(_ value: Any?) -> Bool { value != nil && !(value is NSNull) }

    var settings = CodexSandboxSettings()
    if isSet(config["sandbox_mode"]) {
      guard let mode = config["sandbox_mode"] as? String else { return nil }
      settings.mode = mode
    }
    if isSet(config["sandbox_workspace_write"]) {
      guard let values = config["sandbox_workspace_write"] as? [String: Any] else { return nil }
      if isSet(values["network_access"]) {
        guard let isOpen = values["network_access"] as? Bool else { return nil }
        settings.opensNetwork = isOpen
      }
      if isSet(values["writable_roots"]) {
        guard let roots = values["writable_roots"] as? [String] else { return nil }
        settings.writableRoots = roots
      }
    }
    let features = config["features"] as? [String: Any]
    let layers = result["layers"] as? [[String: Any]] ?? []
    settings.hasOtherRules =
      isSet(config["default_permissions"]) || isSet(config["permissions"]) || isSet(config["profile"])
      || isSet(features?["network_proxy"]) || layers.contains { isSet($0["disabledReason"]) }
    return settings
  }
}
