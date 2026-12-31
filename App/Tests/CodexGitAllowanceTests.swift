import Foundation
import Testing

@testable import Prowl

struct CodexGitAllowanceTests {
  // MARK: - The settings of the person

  @Test(
    arguments: [
      (#"{"config":{}}"#, []),
      (#"{"config":{"sandbox_workspace_write":{"network_access":true}}}"#, []),
      (
        #"{"config":{"sandbox_mode":"workspace-write","sandbox_workspace_write":{"writable_roots":["/a","/b"]}}}"#,
        ["/a", "/b"]
      ),
      (#"{"config":{"sandbox_mode":"read-only"}}"#, nil),
      (#"{"config":{"sandbox_mode":"danger-full-access"}}"#, nil),
      (#"{"config":{"default_permissions":":workspace"}}"#, nil),
      (#"{"config":{"sandbox_workspace_write":{"writable_roots":"/a"}}}"#, nil),
      (#"{"config":{},"layers":[{"disabledReason":"not trusted"}]}"#, nil),
    ] as [(String, [String]?)])
  func onlyAReadableSandboxWithTheWorktreeCanGetMore(answer: String, roots: [String]?) {
    #expect(CodexSandboxSettings.decode(from: transcript(answer))?.extendableWritableRoots == roots)
  }

  @Test func aCodexProfileReplacesTheFolders() {
    func roots(_ base: [String], _ profile: [String]) -> [String]? {
      CodexSandboxSettings(writableRoots: base).adding(profile: .init(writableRoots: profile)).extendableWritableRoots
    }
    #expect(roots([], []) == [] && roots([], ["/b"]) == ["/b"] && roots(["/a"], ["/b"]) == ["/b"])
    // The profile can say nothing, or it can remove the folders of the base.
    #expect(roots(["/a"], []) == nil)
  }

  // MARK: - The value

  @Test func theFoldersOfThePersonStay() throws {
    let prepared = try #require(
      CodexGitAllowance.applying(
        paths: ["/r/.git", "/a"], keeping: ["/a", #"/b "c""#],
        to: AgentInvocation(executable: "codex", arguments: ["--model", "m", "Prompt"]), promptArgumentIndex: 2))
    #expect(
      prepared.invocation.arguments == ["--model", "m", "-c", "sandbox_workspace_write.writable_roots=[]", "Prompt"])
    #expect(prepared.argumentValues == [3: #"sandbox_workspace_write.writable_roots=["/a","/b \"c\"","/r/.git"]"#])
  }

  // MARK: - The paths

  @Test func onlyTheTopOfAWorktreeHasPaths() async throws {
    let world = try await GitWorld()
    defer { world.remove() }
    #expect(await world.paths("main") == ["/main/.git"])
    #expect(await world.paths("main/folder").isEmpty)
    #expect(await world.paths("").isEmpty)
  }

  @Test(arguments: [[], ["--relative-paths"]])
  func aLinkedWorktreeOpensNoHooksAndNoConfiguration(options: [String]) async throws {
    let world = try await GitWorld()
    defer { world.remove() }
    // Older versions of Git do not know the option.
    guard (try? await world.git(["worktree", "add", "-q"] + options + [world.path("other")])) != nil else { return }
    #expect(
      await world.paths("other") == [
        "/main/.git/worktrees/other", "/main/.git/objects", "/main/.git/refs", "/main/.git/logs",
        "/main/.git/packed-refs", "/main/.git/packed-refs.lock", "/main/.git/packed-refs.new",
      ])
  }

  @Test func theGitDataOfADifferentCheckoutStaysClosed() async throws {
    let world = try await GitWorld()
    defer { world.remove() }
    let files = FileManager.default
    // The copy names the Git folder of the original.
    try files.copyItem(atPath: world.path("linked"), toPath: world.path("copy"))
    #expect(await world.paths("copy").isEmpty)
    #expect(await !world.paths("linked").isEmpty)
    try await world.git(["init", "-q", "--separate-git-dir=\(world.path("data"))", world.path("separate")])
    #expect(await world.paths("separate").isEmpty)
    try files.createDirectory(atPath: world.path("link"), withIntermediateDirectories: true)
    try files.createSymbolicLink(atPath: world.path("link/.git"), withDestinationPath: world.path("main/.git"))
    #expect(await world.paths("link").isEmpty)
    // The agent can write this file.
    try await world.git(["init", "-q", world.path("foreign")])
    let common = world.path("main/.git/worktrees/linked/commondir")
    try "\(world.path("foreign/.git"))\n".write(toFile: common, atomically: true, encoding: .utf8)
    #expect(await world.paths("linked").isEmpty)
  }

  @Test func aLinkInTheCommonFolderStaysClosed() async throws {
    let world = try await GitWorld()
    defer { world.remove() }
    let logs = world.path("main/.git/logs")
    try FileManager.default.moveItem(atPath: logs, toPath: world.path("logs"))
    try FileManager.default.createSymbolicLink(atPath: logs, withDestinationPath: world.path("logs"))
    #expect(await world.paths("linked").isEmpty)
  }

  /// A repository `main` with a folder and a worktree `linked`.
  private struct GitWorld {
    let root = FileManager.default.temporaryDirectory
      .appending(path: "prowl-tests-codex-git-\(UUID().uuidString)", directoryHint: .isDirectory)

    init() async throws {
      try FileManager.default.createDirectory(atPath: path("main/folder"), withIntermediateDirectories: true)
      try await git(["init", "-q"])
      try await git([
        "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "First",
      ])
      try await git(["worktree", "add", "-q", path("linked")])
    }

    func path(_ name: String) -> String { root.appending(path: name).path(percentEncoded: false) }

    func git(_ arguments: [String]) async throws {
      _ = try await GitExecutableResolver.shared.resolve().run(["-C", path("main")] + arguments, shell: .live)
    }

    /// Without the path of the root.
    func paths(_ name: String) async -> [String] {
      await CodexGitAllowance.paths(in: root.appending(path: name, directoryHint: .isDirectory))
        .map { String($0.split(separator: root.lastPathComponent).last ?? "") }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
  }

  // MARK: - The launch

  @Test func aMemberGetsTheSocketAndItsGitData() async throws {
    let plan = try await prepare(
      answer: #"{"config":{"sandbox_workspace_write":{"writable_roots":["/mine"]}}}"#)
    #expect(plan.reachesOnlyProwl && plan.invocation.arguments.last == "Prompt")
    let values = plan.surfaceEnvironment.values
    #expect(values.contains(#"sandbox_workspace_write.writable_roots=["/mine","/r/.git"]"#))
    #expect(values.contains(#"features.network_proxy.unix_sockets={"/tmp/prowl test.sock"="allow"}"#))
    #expect(!plan.terminalInput.contains("writable_roots") && !plan.terminalInput.contains("/r/.git"))
  }

  /// To open the network is a choice of the person. The commit still needs the Git data.
  @Test func anOpenNetworkStillGetsTheGitData() async throws {
    let plan = try await prepare(answer: #"{"config":{"sandbox_workspace_write":{"network_access":true}}}"#)
    #expect(!plan.reachesOnlyProwl && plan.invocation.arguments.contains(CodexGitAllowance.placeholder))
  }

  @Test func otherLaunchesKeepTheirFolders() async throws {
    let trusted = #"{"config":{}}"#
    for plan in [
      try await prepare(answer: trusted, isMember: false),
      try await prepare(answer: trusted, version: "codex-cli 0.178.0"),
      try await prepare(answer: trusted, paths: []),
      try await prepare(answer: #"{"config":{"sandbox_mode":"read-only"}}"#),
    ] {
      #expect(!plan.invocation.arguments.contains(CodexGitAllowance.placeholder))
      #expect(!plan.surfaceEnvironment.values.contains { $0.contains("writable_roots") })
    }
  }

  /// The Profile can send Codex to a different repository, and a coordinator has no worktree.
  @Test func onlyTheWorktreeOfTheMissionOpens() async throws {
    let member = CodexSocketAllowanceTests()
    for plan in [
      try await member.prepare(
        answer: #"{"config":{}}"#, arguments: ["--cd", "/usr", "Prompt"], gitPaths: ["/r/.git"]),
      try await member.prepare(answer: #"{"config":{}}"#, gitPaths: ["/r/.git"], worktree: { _ in nil }),
    ] {
      #expect(plan.reachesOnlyProwl && !plan.invocation.arguments.contains(CodexGitAllowance.placeholder))
    }
  }

  private func prepare(
    answer: String, isMember: Bool = true, version: String = "codex-cli 0.179.0", paths: [String] = ["/r/.git"]
  ) async throws -> AgentProfileLaunchPlan {
    try await CodexSocketAllowanceTests().prepare(
      answer: answer, isMember: isMember, version: version, gitPaths: paths)
  }

  private func transcript(_ result: String) -> Data {
    Data("{\"id\":2,\"result\":\(result)}\n".utf8)
  }
}
