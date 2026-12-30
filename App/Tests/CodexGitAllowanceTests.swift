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

  @Test func aLinkedWorktreeOpensNoHooksAndNoConfiguration() {
    let paths = CodexGitAllowance.paths(gitDirectory: "/r/.git/worktrees/w", commonDirectory: "/r/.git")
    #expect(paths.first == "/r/.git/worktrees/w" && paths.contains("/r/.git/refs"))
    #expect(!paths.contains("/r/.git") && !paths.contains { $0.contains("hooks") || $0.contains("config") })
    #expect(CodexGitAllowance.paths(gitDirectory: "/r/.git", commonDirectory: "/r/.git") == ["/r/.git"])
    // The agent changed the file that names the common folder.
    #expect(CodexGitAllowance.paths(gitDirectory: "/r/.git/worktrees/w", commonDirectory: "/other/.git").isEmpty)
  }

  @Test func onlyTheTopOfAWorktreeHasPaths() async throws {
    let root = FileManager.default.temporaryDirectory
      .appending(path: "prowl-tests-codex-git-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let (main, linked) = (root.appending(path: "main"), root.appending(path: "linked"))
    try FileManager.default.createDirectory(at: main.appending(path: "folder"), withIntermediateDirectories: true)
    let git = try await GitExecutableResolver.shared.resolve()
    for arguments in [
      ["init", "-q"],
      ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "First"],
      ["worktree", "add", "-q", linked.path(percentEncoded: false)],
    ] {
      _ = try await git.run(["-C", main.path(percentEncoded: false)] + arguments, shell: .live)
    }
    func suffixes(_ folder: URL) async -> [String] {
      await CodexGitAllowance.paths(in: folder).map { String($0.split(separator: root.lastPathComponent).last ?? "") }
    }
    #expect(await suffixes(main) == ["/main/.git"])
    let paths = await suffixes(linked)
    #expect(paths.count == 7 && paths.first == "/main/.git/worktrees/linked" && paths.contains("/main/.git/objects"))
    #expect(await suffixes(main.appending(path: "folder")).isEmpty)
    #expect(await suffixes(root).isEmpty)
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
