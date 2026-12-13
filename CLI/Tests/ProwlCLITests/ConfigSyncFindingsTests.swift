import Foundation
import ProwlCLIShared
import XCTest

@testable import ProwlCLIShared

/// The findings scan (docs-ai 102 S3): rules, the commit scan, and the push scan.
final class ConfigSyncScannerTests: XCTestCase {
  private func kinds(_ line: String) -> [SyncFinding.Kind] {
    ConfigSyncScanner.scan(line: line, stage: .commit, commit: nil, path: "x", line: 1).map(\.kind)
  }

  func testEveryRuleCompiles() {
    XCTAssertEqual(ConfigSyncScanner.expressions.count, ConfigSyncScanner.ruleCount)
  }

  func testTokensAreFound() {
    XCTAssertEqual(kinds("token=ghp_" + String(repeating: "a", count: 36)), [.githubToken])
    XCTAssertEqual(kinds("github_pat_" + String(repeating: "B", count: 40)), [.githubToken])
    XCTAssertEqual(kinds("--key sk-ant-" + String(repeating: "x", count: 30)), [.anthropicKey])
    XCTAssertEqual(kinds("\"sk-proj-" + String(repeating: "9", count: 30) + "\""), [.openAIKey])
    XCTAssertEqual(kinds("xoxb-" + String(repeating: "1", count: 24)), [.slackToken])
    XCTAssertEqual(kinds("AKIA" + String(repeating: "Q", count: 16)), [.awsKey])
    XCTAssertEqual(kinds("-----BEGIN OPENSSH PRIVATE KEY-----"), [.privateKey])
    XCTAssertEqual(kinds("-----BEGIN PRIVATE KEY-----"), [.privateKey])
  }

  func testOrdinaryTextIsNotAFinding() {
    XCTAssertEqual(kinds("run the task-runner with risk-free options"), [])
    XCTAssertEqual(kinds("ask-anthropic-model and sk-short"), [])
    XCTAssertEqual(kinds("skeleton-key-for-the-door-of-the-house"), [])
    XCTAssertEqual(kinds("-----BEGIN PUBLIC KEY-----"), [])
  }

  func testHomePathIsANoteThatDoesNotBlock() {
    let findings = ConfigSyncScanner.scan(
      line: "cd /Users/someone/work", stage: .commit, commit: nil, path: "commands.json", line: 3)
    XCTAssertEqual(findings.map(\.kind), [.homePath])
    XCTAssertFalse(findings[0].blocks)
  }

  func testPreviewDoesNotHoldTheValue() throws {
    let token = "ghp_" + String(repeating: "z", count: 36)
    let finding = try XCTUnwrap(
      ConfigSyncScanner.scan(line: token, stage: .commit, commit: nil, path: "x", line: 1).first)
    XCTAssertFalse(finding.preview.contains(token))
  }

  func testDiffGivesPathLineAndCommit() {
    let token = "ghp_" + String(repeating: "q", count: 36)
    let diff = """
      commit 1111111111111111111111111111111111111111
      diff --git a/commands.json b/commands.json
      --- a/commands.json
      +++ b/commands.json
      @@ -4,0 +5,2 @@
      +  "ok": true,
      +  "token": "\(token)"
      """
    let findings = ConfigSyncScanner.scan(diff: diff, stage: .push)
    XCTAssertEqual(findings.count, 1)
    XCTAssertEqual(findings[0].path, "commands.json")
    XCTAssertEqual(findings[0].line, 6)
    XCTAssertEqual(findings[0].commit, "1111111111111111111111111111111111111111")
  }
}

final class ConfigSyncFindingsTests: XCTestCase {
  private var fixture: SyncFixture!
  private var remote: URL!
  private let token = "ghp_" + String(repeating: "k", count: 36)

  override func setUpWithError() throws {
    fixture = try SyncFixture()
    remote = try fixture.bareRemote("shared")
  }

  override func tearDownWithError() throws {
    fixture.remove()
  }

  private func writeCommands(_ text: String) throws {
    try FileManager.default.createDirectory(at: fixture.paths.config, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: fixture.paths.config.appending(path: "commands.json"))
  }

  private func syncError(_ body: () async throws -> Void) async -> ConfigSyncError? {
    do {
      try await body()
    } catch let error as ConfigSyncError {
      return error
    } catch {
      XCTFail("Unexpected error \(error)")
    }
    return nil
  }

  func testSetupStopsBeforeAnyWriteAndBeforeCreate() async throws {
    try fixture.writeProfile("A")
    try writeCommands("{\"command\":\"deploy --token \(token)\"}\n")
    let gh = try fixture.fakeGH(
      repositoryURL: String(remote.path(percentEncoded: false).dropLast(4)), visibility: "PRIVATE",
      existsAfterCreate: true)

    let preview = try await fixture.sync(ghPath: gh).setupGit(
      GitSyncSetupRequest(remote: .create("me/new"), dryRun: true))
    XCTAssertEqual(preview.findings.map(\.kind), [.githubToken])
    let error = await syncError {
      _ = try await self.fixture.sync(ghPath: gh).setupGit(GitSyncSetupRequest(remote: .create("me/new")))
    }

    XCTAssertEqual(error?.code, ConfigSyncErrorCode.findingsBlockCommit)
    XCTAssertEqual(error?.findings?.findings.first?.path, "commands.json")
    XCTAssertFalse(fixture.exists(".git"))
    XCTAssertFalse(try fixture.ghLog().contains("repo create"))

    let allowed = try await fixture.sync(ghPath: gh).setupGit(
      GitSyncSetupRequest(remote: .create("me/new"), allowFindings: true))
    XCTAssertEqual(allowed.findings.map(\.kind), [.githubToken])
  }

  func testCommitScanLeavesNothingStaged() async throws {
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    _ = try await fixture.sync().transfer(.sync, dryRun: false)
    let head = try fixture.output(["rev-parse", "HEAD"], in: fixture.paths.config)
    try writeCommands("{\"command\":\"deploy --token \(token)\"}\n")

    let error = await syncError { _ = try await self.fixture.sync().transfer(.sync, dryRun: false) }

    XCTAssertEqual(error?.code, ConfigSyncErrorCode.findingsBlockCommit)
    XCTAssertEqual(try fixture.output(["rev-parse", "HEAD"], in: fixture.paths.config), head)
    XCTAssertEqual(try fixture.output(["diff", "--cached", "--name-only"], in: fixture.paths.config), [])

    try writeCommands("{\"command\":\"deploy\"}\n")
    let clean = try await fixture.sync().transfer(.sync, dryRun: false)
    XCTAssertEqual(clean.push?.result, .pushed)
  }

  func testPushScanFindsAHandMadeCommitAndGivesASafeReset() async throws {
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    _ = try await fixture.sync().transfer(.sync, dryRun: false)
    let tip = try fixture.output(["rev-parse", "refs/heads/main"], in: remote)
    try writeCommands("{\"command\":\"deploy --token \(token)\"}\n")
    try fixture.run(["add", "-A"], in: fixture.paths.config)
    try fixture.run(["commit", "-qm", "by hand"], in: fixture.paths.config)

    let preview = try await fixture.sync().transfer(.push, dryRun: true)
    XCTAssertEqual(preview.findings.map(\.stage), [.push])
    let error = await syncError { _ = try await self.fixture.sync().transfer(.push, dryRun: false) }

    XCTAssertEqual(error?.code, ConfigSyncErrorCode.findingsBlockPush)
    XCTAssertTrue(error?.findings?.advice.contains("reset --soft \(tip[0])") == true)
    XCTAssertEqual(try fixture.output(["rev-parse", "refs/heads/main"], in: remote), tip)

    // After the user checked the value, the push passes; a later unrelated edit is not blocked again.
    _ = try await fixture.sync().transfer(.push, dryRun: false, allowFindings: true)
    try fixture.writeProfile("B")
    let next = try await fixture.sync().transfer(.sync, dryRun: false)
    XCTAssertEqual(next.push?.result, .pushed)
    XCTAssertEqual(next.findings, [])
  }

  func testCleanMergeOfAnAllowedRemoteValueIsNotBlocked() async throws {
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    _ = try await fixture.sync().transfer(.sync, dryRun: false)
    let mac2 = fixture.otherMac()
    let second = fixture.sync(paths: mac2)
    _ = try await second.setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    // The other Mac pushes an allowed value; this Mac has its own change.
    try Data("{\"command\":\"\(token)\"}\n".utf8).write(to: mac2.config.appending(path: "commands.json"))
    _ = try await second.transfer(.sync, dryRun: false, allowFindings: true)
    try fixture.writeProfile("B")

    let merged = try await fixture.sync().transfer(.sync, dryRun: false)

    XCTAssertEqual(merged.pull?.result, .merged)
    XCTAssertEqual(merged.push?.result, .pushed)
  }
}
