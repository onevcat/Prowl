import Foundation
import Testing

@testable import Prowl

struct CodexSocketAllowanceTests {
  nonisolated static let trusted = #"{"config":{"sandbox_mode":null,"features":{"memories":false}},"layers":[]}"#

  @Test(arguments: [
    // Codex uses workspace-write when nothing sets the mode.
    trusted,
    #"{"config":{"sandbox_mode":"workspace-write","sandbox_workspace_write":{"network_access":false}}}"#,
    #"{"config":{"sandbox_mode":"workspace-write","default_permissions":null,"permissions":null,"profile":null}}"#,
  ])
  func aSandboxWithoutNetworkNeedsIt(answer: String) throws {
    #expect(try #require(CodexSandboxSettings.decode(from: transcript(answer))).needsSocketAllowance)
  }

  @Test(arguments: [
    #"{"config":{"sandbox_mode":"workspace-write","sandbox_workspace_write":{"network_access":true}}}"#,
    #"{"config":{"sandbox_workspace_write":{"network_access":true}}}"#,
    #"{"config":{"sandbox_mode":"read-only"}}"#,
    #"{"config":{"sandbox_mode":"danger-full-access"}}"#,
    #"{"config":{"sandbox_mode":"a-new-mode"}}"#,
    #"{"config":{"default_permissions":":workspace"}}"#,
    #"{"config":{"permissions":{"x":{"network":{"enabled":true}}}}}"#,
    #"{"config":{"features":{"network_proxy":{"enabled":true}}}}"#,
    #"{"config":{"features":{"network_proxy":false}}}"#,
    #"{"config":{"profile":"old"}}"#,
    // The settings of the folder count only after the person trusts it.
    #"{"config":{},"layers":[{"name":{"type":"project"},"disabledReason":"not trusted"}]}"#,
  ])
  func otherSettingsStayAsTheyAre(answer: String) throws {
    #expect(try !#require(CodexSandboxSettings.decode(from: transcript(answer))).needsSocketAllowance)
  }

  @Test(arguments: [
    #"{"config":{"sandbox_mode":3}}"#, #"{"config":{"sandbox_workspace_write":true}}"#,
    #"{"config":{"sandbox_workspace_write":{"network_access":"yes"}}}"#, #"{}"#,
  ])
  func unreadableSettingsGiveNoAnswer(answer: String) {
    #expect(CodexSandboxSettings.decode(from: transcript(answer)) == nil)
  }

  @Test(arguments: [
    (["--sandbox", "workspace-write"], true), (["-s", "read-only"], false), (["--sandbox=danger-full-access"], false),
    (["--dangerously-bypass-approvals-and-sandbox"], false), (["--yolo"], false), (["-sread-only"], false),
    (["--enable", "network_proxy"], false), (["--disable=network_proxy"], false), (["--enable", "memories"], true),
    (["--remote", "ws://host"], false), (["-a", "never"], true), (["--sandbox"], false),
  ])
  func theOptionsOfTheProfileDecideToo(options: [String], isNeeded: Bool) async throws {
    let context = try CodexLaunchContext.capture(
      invocation: AgentInvocation(executable: "codex", arguments: options + ["--yolo is a word of the prompt"]),
      inheritedCWD: URL(filePath: "/tmp"), environment: ["HOME": "/tmp"], promptArgumentIndex: options.count)
    let resolver = CodexEffectiveNotifyResolver(query: { _ in transcript(Self.trusted) })
    #expect(await resolver.resolveWithSandbox(context).sandbox?.needsSocketAllowance == isNeeded)
  }

  @Test(arguments: [
    (#"{"config":{}}"#, true), (#"{"config":{"sandbox_mode":"read-only"}}"#, false),
    (#"{"config":{"sandbox_workspace_write":{"network_access":true}}}"#, false),
    (#"{"config":{"default_permissions":":workspace"}}"#, false), (#"{"config":{"sandbox_mode":3}}"#, false),
  ])
  func aCodexProfileAddsToTheBase(answer: String, isNeeded: Bool) async throws {
    let context = try CodexLaunchContext.capture(
      invocation: AgentInvocation(executable: "codex", arguments: ["--profile", "work"]),
      inheritedCWD: URL(filePath: "/tmp"), environment: ["HOME": "/tmp"])
    let resolver = CodexEffectiveNotifyResolver(query: { query in
      transcript(query.kind == .base ? Self.trusted : answer)
    })
    #expect((await resolver.resolveWithSandbox(context).sandbox?.needsSocketAllowance ?? false) == isNeeded)
  }

  @Test func theValuesNameOneSocketAndStayBeforeThePrompt() throws {
    let prepared = try #require(
      CodexSocketAllowance.applying(
        socketPath: #"/Users/a "b"/Application Support/cli.sock"#,
        to: AgentInvocation(executable: "codex", arguments: ["--model", "m", "Prompt"]), promptArgumentIndex: 2))
    #expect(
      prepared.invocation.arguments == [
        "--model", "m", "-c", "sandbox_workspace_write.network_access=true", "-c",
        "features.network_proxy.enabled=true", "-c", "features.network_proxy.unix_sockets={}", "Prompt",
      ])
    #expect(
      prepared.argumentValues == [
        7: #"features.network_proxy.unix_sockets={"/Users/a \"b\"/Application Support/cli.sock"="allow"}"#
      ])
  }

  @Test(arguments: [
    ("codex-cli 0.179.0", true), ("codex-cli 0.179.0+build.5", true), ("codex-cli 0.179.1-alpha.1", true),
    ("codex-cli 0.180.0", true), ("codex-cli 1.0.0", true), ("codex-cli 0.179.0-alpha.1", false),
    ("codex-cli 0.179.0-rc.1", false), ("codex-cli 0.178.9", false), ("codex-cli", false),
  ])
  func onlyAMeasuredVersionGetsTheValues(output: String, isSupported: Bool) {
    #expect(CodexSocketAllowance.isSupported(versionOutput: output) == isSupported)
  }

  // MARK: - The launch

  @Test func aMemberGetsTheSocketAndItsPlanSaysSo() async throws {
    let plan = try await prepare(answer: Self.trusted)
    #expect(plan.reachesOnlyProwl)
    #expect(plan.invocation.arguments.last == "Prompt")
    #expect(plan.invocation.arguments.contains("notify=[]"))
    let sockets = #"features.network_proxy.unix_sockets={"/tmp/prowl test.sock"="allow"}"#
    #expect(plan.surfaceEnvironment.values.contains(sockets))
    #expect(CodexSocketAllowance.isIn(environment: plan.surfaceEnvironment))
    // The typed line names the variable, not the path.
    #expect(!plan.terminalInput.contains("unix_sockets") && !plan.terminalInput.contains("prowl test.sock"))
  }

  @Test func aResumedMemberGetsTheSocket() async throws {
    let plan = try await prepare(answer: Self.trusted, arguments: ["resume", "session"], prompt: nil)
    #expect(plan.reachesOnlyProwl && plan.invocation.arguments.starts(with: ["resume", "session"]))
  }

  @Test func otherLaunchesDoNotGetIt() async throws {
    let other = try await prepare(answer: Self.trusted, isMember: false)
    #expect(!other.reachesOnlyProwl && !CodexSocketAllowance.isIn(environment: other.surfaceEnvironment))
    #expect(try await !prepare(answer: #"{"config":{"sandbox_mode":"read-only"}}"#).reachesOnlyProwl)
    // An older version could open the network without the proxy.
    #expect(try await !prepare(answer: Self.trusted, version: "codex-cli 0.178.0").reachesOnlyProwl)
    #expect(try await !prepare(answer: Self.trusted, version: nil).reachesOnlyProwl)
  }

  /// The form of New Mission asks before anything starts (docs-ai 103.045).
  @MainActor
  @Test(arguments: [
    (trusted, "", true), (trusted, "--sandbox read-only", false),
    (#"{"config":{"sandbox_workspace_write":{"network_access":true}}}"#, "", false),
  ])
  func theFormGetsTheAnswerOfTheLaunch(answer: String, options: String, isOnlyProwl: Bool) async throws {
    let (root, executable) = try makeCodex(answer: answer)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.path(percentEncoded: false)
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      codexConfigReadProcess: CodexConfigReadProcess(temporaryBaseDirectory: root, timeout: 15),
      codexShellEnvironmentResolver: { _, _ in
        CodexShellLaunchEnvironment(executableURL: executable, processEnvironment: ["HOME": home, "CODEX_HOME": home])
      },
      codexVersionQuery: { _, _ in "codex-cli 0.179.0" },
      hookResourcesProvider: { .init(bundledCLIPath: "/usr/bin/true", socketPath: "/tmp/prowl test.sock") },
      skipsSurfaceCreationForTesting: true)
    let codex = AgentProfile(name: "Codex", runtime: .codex, extraArguments: options)
    #expect(await manager.reachesOnlyProwl(codex, in: root) == isOnlyProwl)
    #expect(await !manager.reachesOnlyProwl(AgentProfile(name: "Claude", runtime: .claude), in: root))
  }

  /// A command that answers `config/read`.
  private func makeCodex(answer: String) throws -> (root: URL, executable: URL) {
    let root = FileManager.default.temporaryDirectory
      .appending(path: "prowl-tests-codex-socket-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let executable = root.appending(path: "codex", directoryHint: .notDirectory)
    try """
    #!/bin/sh
    for request in 1 2 3; do
      IFS= read -r line || exit 1
    done
    printf '%s\\n' '{"id":2,"result":\(answer)}'
    while IFS= read -r line; do :; done
    """.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    return (root, executable)
  }

  func prepare(
    answer: String, arguments: [String] = ["Prompt"], prompt: String? = "Prompt", isMember: Bool = true,
    version: String? = "codex-cli 0.179.0", gitPaths: [String] = [],
    worktree: (URL) -> URL? = { $0 }
  ) async throws -> AgentProfileLaunchPlan {
    let (root, executable) = try makeCodex(answer: answer)
    defer { try? FileManager.default.removeItem(at: root) }
    let base = AgentProfileLaunchPlan(
      profileID: UUID(), profileName: "Codex", runtime: .codex,
      invocation: AgentInvocation(executable: "codex", arguments: arguments), commandEnvironment: [],
      placement: .tab, splitDirection: .right,
      surfaceEnvironment: prompt.map { [AgentProfileLaunchPlanner.promptCarrierName: $0] } ?? [:], dedicatedHome: nil)
    let plan = isMember ? base.attachingMember() : base
    let resources = AgentHookResources(bundledCLIPath: "/usr/bin/true", socketPath: "/tmp/prowl test.sock")
    let home = root.path(percentEncoded: false)
    let preparation = await AgentManagedHookPreparer.prepare(
      plan: plan, inheritedCWD: root, gitWorktree: worktree(root), resources: resources,
      codexShellEnvironment: CodexShellLaunchEnvironment(
        executableURL: executable, processEnvironment: ["HOME": home, "CODEX_HOME": home]),
      codexConfigReadProcess: CodexConfigReadProcess(temporaryBaseDirectory: root, timeout: 15),
      codexVersionQuery: { _, _ in version }, codexGitPathsQuery: { _ in gitPaths })
    return plan.applyingManagedHook(
      try #require(preparation.preparedInvocation), resources: resources, launchCWD: root, token: "token",
      coveredEvents: [])
  }

  private func transcript(_ result: String) -> Data {
    Data("{\"id\":1,\"result\":{}}\n{\"id\":2,\"result\":\(result)}\n".utf8)
  }
}
