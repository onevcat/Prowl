import Foundation
import Testing

@testable import Prowl

struct FolderTrustCheckTests {
  private let folder = URL(filePath: "/work/trees/one")
  private let root = URL(filePath: "/work/repo")

  private func question(
    _ runtime: AgentProfileRuntime,
    files: [String: String] = [:],
    environment: [String: String] = [:],
    home: String? = nil,
    trusts: Bool = false
  ) -> FolderTrustQuestion? {
    let check = FolderTrustCheck(
      userHome: URL(filePath: "/home"),
      environment: environment,
      read: { files[$0.path(percentEncoded: false)].map { Data($0.utf8) } },
      exists: { files[$0.path(percentEncoded: false)] != nil }
    )
    var profile = AgentProfile(name: "One", runtime: runtime)
    profile.trustsProjectFolders = trusts
    return check.question(
      for: profile,
      dedicatedHome: home.map { URL(filePath: $0) },
      folder: folder,
      repositoryRoot: root
    )
  }

  private let ask = FolderTrustQuestion.oncePerRepository(root: "/work/repo")

  @Test(arguments: ["/work/repo", "/work"])
  func claudeAsksOnlyWhenTheRepositoryIsNotTrusted(trusted: String) {
    let accepted = #"{"projects":{"\#(trusted)":{"hasTrustDialogAccepted":true}}}"#
    let declined = #"{"projects":{"\#(trusted)":{"hasTrustDialogAccepted":false}}}"#
    #expect(question(.claude, files: ["/home/.claude.json": accepted]) == nil)
    #expect(question(.claude, files: ["/home/.claude.json": declined]) == ask)
  }

  @Test func aSimilarFolderNameDoesNotCount() {
    let json = #"{"projects":{"/work/rep":{"hasTrustDialogAccepted":true},"/work/trees/one":{}}}"#
    #expect(question(.claude, files: ["/home/.claude.json": json]) == ask)
  }

  @Test func theSettingsOfTheAccountOfTheProfileCount() {
    let yes = #"{"projects":{"/work/repo":{"hasTrustDialogAccepted":true}}}"#
    #expect(question(.claude, files: ["/home/.claude.json": yes], home: "/account") == ask)
    #expect(question(.claude, files: ["/account/.claude.json": yes], home: "/account") == nil)
    let environment = ["CLAUDE_CONFIG_DIR": "/other"]
    #expect(question(.claude, files: ["/other/.claude.json": yes], environment: environment) == nil)
  }

  @Test(arguments: ["\"/work/repo\"", "'/work/repo'"], ["trusted", "untrusted"])
  func codexAsksOnlyWithNoEntry(key: String, level: String) {
    let toml = "model = \"x\"\n\n[projects.\(key)]\ntrust_level = \"\(level)\"\n"
    #expect(question(.codex, files: ["/home/.codex/config.toml": toml]) == nil)
  }

  @Test func anotherCodexTableDoesNotAnswer() {
    let toml = """
      [projects."/work/repo"]
      [projects."/work"]
      trust_level = "trusted"
      [other]
      trust_level = "trusted"
      """
    #expect(question(.codex, files: ["/home/.codex/config.toml": toml]) == ask)
  }

  @Test func copilotReadsItsFileWithComments() {
    let json = "// Managed by the CLI\n{\"trustedFolders\": [\"/work/repo/\"]}"
    #expect(question(.copilot, files: ["/home/.copilot/config.json": json]) == nil)
    #expect(question(.copilot, files: ["/home/.copilot/config.json": "{}"]) == ask)
  }

  @Test(arguments: [AgentProfileRuntime.claude, .codex, .copilot])
  func settingsThatCannotBeReadCountAsAQuestion(runtime: AgentProfileRuntime) {
    #expect(question(runtime) == ask)
    let broken = ["/home/.claude.json": "{", "/home/.codex/config.toml": "{", "/home/.copilot/config.json": "{"]
    #expect(question(runtime, files: broken) == ask)
  }

  @Test func piAsksOnlyForResourcesThatItsProfileDoesNotTrust() {
    #expect(question(.pi) == nil)
    #expect(question(.pi, files: ["/work/trees/one/.pi": ""]) == .perFolder)
    #expect(question(.pi, files: ["/work/.agents/skills": ""]) == .perFolder)
    #expect(question(.pi, files: ["/work/trees/one/.pi": ""], trusts: true) == nil)
  }

  @Test func theOthersFollowTheMeasuredTable() {
    #expect(question(.droid) == .perFolder)
    #expect(question(.qoder) == .perFolder)
    #expect(question(.omp) == nil)
    #expect(question(.opencode) == nil)
  }
}
