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

  func testMoreProviderTokensAreFound() {
    XCTAssertEqual(kinds("ghr_" + String(repeating: "a", count: 36)), [.githubToken])
    XCTAssertEqual(kinds("ASIA" + String(repeating: "Q", count: 16)), [.awsKey])
    XCTAssertEqual(kinds("--api-key AIza" + String(repeating: "S", count: 35)), [.googleKey])
    XCTAssertEqual(kinds("XAI_API_KEY=xai-" + String(repeating: "k", count: 40)), [.xAIKey])
    XCTAssertEqual(kinds("glpat-" + String(repeating: "g", count: 20)), [.gitLabToken])
    XCTAssertEqual(kinds("hf_" + String(repeating: "h", count: 34)), [.huggingFaceToken])
    XCTAssertEqual(kinds("gsk_" + String(repeating: "q", count: 52)), [.groqKey])
    XCTAssertEqual(kinds("//registry.npmjs.org/:_authToken=npm_" + String(repeating: "n", count: 36)), [.npmToken])
    XCTAssertEqual(kinds("sk_live_" + String(repeating: "s", count: 24)), [.stripeKey])
    XCTAssertEqual(kinds("rk_live_" + String(repeating: "r", count: 24)), [.stripeKey])
    let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
    XCTAssertEqual(kinds("Authorization: Bearer \(jwt)"), [.jwt])
    XCTAssertEqual(kinds("https://deploy:hunter2secret@git.example.com/repo.git"), [.urlCredentials])
  }

  func testOrdinaryAddressesAreNotCredentials() {
    XCTAssertEqual(kinds("git@github.com:onevcat/Prowl.git"), [])
    XCTAssertEqual(kinds("https://user@example.com/repo.git"), [])
    XCTAssertEqual(kinds("http://localhost:8080/path@v2"), [])
    XCTAssertEqual(kinds("https://x-access-token:${GITHUB_TOKEN}@github.com/o/r.git"), [])
    XCTAssertEqual(kinds("hf_hub_download and npm_config_cache and AIzaShort"), [])
    XCTAssertEqual(kinds("eyJhbGciOiJIUzI1NiJ9 alone is a header"), [])
  }

  func testPlaceholdersPortsAndQueriesAreNotCredentials() {
    XCTAssertEqual(kinds("url = f\"https://x-access-token:{token}@github.com/o/r.git\""), [])
    XCTAssertEqual(kinds("https://x-access-token:{{inputs.token}}@github.com/o/r.git"), [])
    XCTAssertEqual(kinds("postgres://<user>:<password>@localhost/db"), [])
    XCTAssertEqual(kinds("https://x:%TOKEN%@host/r"), [])
    XCTAssertEqual(kinds("\"https://x:\\(token)@host/r\""), [])
    XCTAssertEqual(kinds("\"https://x:#{token}@host/r\""), [])
    XCTAssertEqual(kinds("docker://alpine:3.19@sha256:abc"), [])
    XCTAssertEqual(kinds("http://host:8080@foo"), [])
    XCTAssertEqual(kinds("https://www.google.com?q=foo:bar@baz"), [])
    XCTAssertEqual(kinds("--model xai-grok-4-fast-reasoning-latest"), [])
    // A real value next to the placeholders is still found.
    XCTAssertEqual(kinds("postgres://app:s3cretValue@db.internal/app"), [.urlCredentials])
  }

  func testALongLineWithoutBreaksScansInLinearTime() {
    let line = String(repeating: "a+", count: 50_000)
    let start = ContinuousClock.now
    XCTAssertEqual(kinds(line), [])
    XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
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

  func testRuleGrammarFollowsThePlan() {
    XCTAssertEqual(kinds("xoxb-" + String(repeating: "a_", count: 12)), [.slackToken])
    XCTAssertEqual(kinds("ghp_" + String(repeating: "a-", count: 12)), [.githubToken])
    XCTAssertEqual(kinds("-----BEGIN PRIVATE KEY----- is an example header in this text"), [])
    XCTAssertEqual(kinds("  -----BEGIN RSA PRIVATE KEY-----  "), [.privateKey])
  }

  func testTwoValuesOnOneLineAreTwoFindings() {
    let line = "{\"a\":\"ghp_\(String(repeating: "1", count: 30))\",\"b\":\"ghp_\(String(repeating: "2", count: 40))\"}"
    XCTAssertEqual(kinds(line), [.githubToken, .githubToken])
  }

  func testCRLFQuotedPathsAndHeaderLikeContent() {
    let token = "ghp_" + String(repeating: "c", count: 36)
    let diff =
      "diff --git a/x b/x\r\n--- a/x\r\n+++ \"b/w\\303\\244.txt\"\r\n@@ -1 +1,2 @@\r\n-old\r\n+++ heading\r\n+\(token)\r\n"
    let findings = ConfigSyncScanner.scan(diff: diff, stage: .commit)
    XCTAssertEqual(findings.map(\.path), ["wä.txt"])
    XCTAssertEqual(findings.map(\.line), [2])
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

  func testUnicodePathAndNoPrefixConfigStillBlockBothStages() async throws {
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    _ = try await fixture.sync().transfer(.sync, dryRun: false)
    let config = fixture.base.appending(path: "gitconfig-noprefix")
    try (try String(contentsOf: fixture.gitConfig, encoding: .utf8) + "[diff]\n\tnoprefix = true\n\tmnemonicPrefix = true\n")
      .write(to: config, atomically: true, encoding: .utf8)
    let sync = fixture.sync(extraEnvironment: ["GIT_CONFIG_GLOBAL": config.path(percentEncoded: false)])
    let path = "workflows/部署.pwlworkflow/workflow.yaml"
    let url = fixture.paths.config.appending(path: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("token: \(token)\n".utf8).write(to: url)

    let commitError = await syncError { _ = try await sync.transfer(.sync, dryRun: false) }
    XCTAssertEqual(commitError?.findings?.findings.map(\.path), [path])

    try fixture.run(["add", "-A"], in: fixture.paths.config)
    try fixture.run(["commit", "-qm", "by hand"], in: fixture.paths.config)
    let pushError = await syncError { _ = try await sync.transfer(.push, dryRun: false) }
    XCTAssertEqual(pushError?.code, ConfigSyncErrorCode.findingsBlockPush)
    XCTAssertEqual(pushError?.findings?.findings.map(\.path), [path])
  }

  func testWindowsLineEndsAreScanned() async throws {
    try fixture.writeProfile("A")
    try writeCommands("echo old\r\n")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    try writeCommands("echo \(token)\r\n")

    let error = await syncError { _ = try await self.fixture.sync().transfer(.sync, dryRun: false) }
    XCTAssertEqual(error?.code, ConfigSyncErrorCode.findingsBlockCommit)
  }

  func testFolderScanKeepsLineNumbersAndSkipsIgnoredFiles() async throws {
    try fixture.writeProfile("A")
    try writeCommands("\n\n\"\(token)\"\n")
    try Data(".env\n".utf8).write(to: fixture.paths.config.appending(path: ".gitignore"))
    try Data("TOKEN=\(token)\n".utf8).write(to: fixture.paths.config.appending(path: ".env"))

    let preview = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path), dryRun: true))

    XCTAssertEqual(preview.findings.map(\.path), ["commands.json"])
    XCTAssertEqual(preview.findings.map(\.line), [3])
  }

  func testForceStagedIgnoredFileIsScanned() async throws {
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    try Data(".DS_Store\nsecret.txt\n".utf8).write(
      to: fixture.paths.config.appending(path: ".git/info/exclude"), options: .atomic)
    try Data("\(token)\n".utf8).write(to: fixture.paths.config.appending(path: "secret.txt"))
    try fixture.run(["add", "-f", "secret.txt"], in: fixture.paths.config)

    let error = await syncError { _ = try await self.fixture.sync().transfer(.sync, dryRun: false) }

    XCTAssertEqual(error?.findings?.findings.map(\.path), ["secret.txt"])
  }

  func testDryRunSyncListsEachValueOnce() async throws {
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    _ = try await fixture.sync().transfer(.sync, dryRun: false)
    try writeCommands("\"\(token)\"\n")

    let preview = try await fixture.sync().transfer(.sync, dryRun: true)

    XCTAssertEqual(preview.findings.map(\.stage), [.commit])
  }

  // MARK: - Review round 2

  private func withConfig(_ extra: String) throws -> ConfigSync {
    let config = fixture.base.appending(path: "gitconfig-\(UUID().uuidString)")
    try (try String(contentsOf: fixture.gitConfig, encoding: .utf8) + extra).write(
      to: config, atomically: true, encoding: .utf8)
    return fixture.sync(extraEnvironment: ["GIT_CONFIG_GLOBAL": config.path(percentEncoded: false)])
  }

  func testJoinedHunksAndHiddenRootPatchesAreScanned() async throws {
    try fixture.writeProfile("A")
    try writeCommands("line 1\nline 2\nline 3\n")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    let sync = try withConfig("[diff]\n\tinterHunkContext = 10\n[log]\n\tshowRoot = false\n")
    // Two edits with one unchanged line between them; the second holds the value.
    try writeCommands("line 1 changed\nline 2\n\(token)\n")

    let commitError = await syncError { _ = try await sync.transfer(.sync, dryRun: false) }
    XCTAssertEqual(commitError?.findings?.findings.map(\.line), [3])

    try fixture.run(["add", "-A"], in: fixture.paths.config)
    try fixture.run(["commit", "-qm", "by hand"], in: fixture.paths.config)
    let pushError = await syncError { _ = try await sync.transfer(.push, dryRun: false) }
    XCTAssertEqual(pushError?.code, ConfigSyncErrorCode.findingsBlockPush)
  }

  func testFirstPushShowsTheRootPatch() async throws {
    try fixture.writeProfile("A")
    try writeCommands("\"\(token)\"\n")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path), allowFindings: true))
    let sync = try withConfig("[log]\n\tshowRoot = false\n")

    let error = await syncError { _ = try await sync.transfer(.sync, dryRun: false) }

    XCTAssertEqual(error?.code, ConfigSyncErrorCode.findingsBlockPush)
  }

  func testLinkIsScannedAsItsDestination() async throws {
    try fixture.writeProfile("A")
    let outside = fixture.base.appending(path: "outside.env")
    try Data("TOKEN=\(token)\n".utf8).write(to: outside)
    try FileManager.default.createSymbolicLink(
      at: fixture.paths.config.appending(path: "local.env"), withDestinationURL: outside)

    let preview = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path), dryRun: true))

    XCTAssertFalse(preview.findings.contains { $0.blocks })
    XCTAssertTrue(preview.warnings.contains { $0.code == SyncWarning.linkedContent })
  }

  func testTwoKeysOfTheSameShapeAreTwoFindings() async throws {
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    let first = "sk-proj-" + String(repeating: "1", count: 30)
    let second = "sk-proj-" + String(repeating: "2", count: 30)
    try writeCommands("{\"a\":\"\(first)\",\"b\":\"\(second)\"}\n")

    let preview = try await fixture.sync().transfer(.sync, dryRun: true)

    XCTAssertEqual(preview.findings.filter { $0.kind == .openAIKey }.count, 2)
  }

  func testSetupReportsWhatItCommitsAfterTheCreateWait() async throws {
    try fixture.writeProfile("A")
    let late = fixture.paths.config.appending(path: "late.json").path(percentEncoded: false)
    let gh = try fixture.fakeGH(
      repositoryURL: String(remote.path(percentEncoded: false).dropLast(4)), visibility: "PRIVATE",
      existsAfterCreate: true, onCreate: "echo '/Users/someone/work' > '\(late)'")

    let setup = try await fixture.sync(ghPath: gh).setupGit(GitSyncSetupRequest(remote: .create("me/new")))

    XCTAssertEqual(setup.findings.map(\.path), ["late.json"])
    XCTAssertEqual(setup.findings.map(\.kind), [.homePath])
  }

  // MARK: - Review round 3

  func testNoDiffAttributeDoesNotHideAddedLines() async throws {
    try fixture.writeProfile("A")
    try writeCommands("{}\n")
    try Data("commands.json -diff\n".utf8).write(to: fixture.paths.config.appending(path: ".gitattributes"))
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    _ = try await fixture.sync().transfer(.sync, dryRun: false)
    let before = try fixture.output(["rev-parse", "refs/heads/main"], in: remote)
    try writeCommands("{\"command\":\"\(token)\"}\n")

    let commitError = await syncError { _ = try await self.fixture.sync().transfer(.sync, dryRun: false) }
    XCTAssertEqual(commitError?.code, ConfigSyncErrorCode.findingsBlockCommit)

    try fixture.run(["commit", "-qam", "by hand"], in: fixture.paths.config)
    let pushError = await syncError { _ = try await self.fixture.sync().transfer(.push, dryRun: false) }
    XCTAssertEqual(pushError?.code, ConfigSyncErrorCode.findingsBlockPush)
    XCTAssertEqual(try fixture.output(["rev-parse", "refs/heads/main"], in: remote), before)
  }

  func testCommitStopsWhenTheStagedTreeIsNotTheScannedTree() async throws {
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    let head = try fixture.output(["rev-parse", "HEAD"], in: fixture.paths.config)
    try writeCommands("{\"command\":\"\(token)\"}\n")
    let backend = GitConfigSyncBackend(paths: fixture.paths, shell: fixture.sync().shell)

    // A file that changed after the scan: the scanned tree is not what `add -A` stages now.
    let error = await syncError { try await backend.commitLocalChanges(expectedTree: "0000000000000000000000000000000000000000") }

    XCTAssertEqual(error?.code, ConfigSyncErrorCode.changedDuringRun)
    XCTAssertEqual(try fixture.output(["rev-parse", "HEAD"], in: fixture.paths.config), head)
    XCTAssertEqual(try fixture.output(["diff", "--cached", "--name-only"], in: fixture.paths.config), [])
    XCTAssertTrue(fixture.exists("commands.json"))
  }

  func testApprovedFindingsPassButANewOneStillStops() async throws {
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    _ = try await fixture.sync().transfer(.sync, dryRun: false)
    try writeCommands("{\"command\":\"\(token)\"}\n")
    try fixture.run(["add", "-A"], in: fixture.paths.config)
    try fixture.run(["commit", "-qm", "by hand"], in: fixture.paths.config)
    let shown = await syncError { _ = try await self.fixture.sync().transfer(.push, dryRun: false) }
    let approved = try XCTUnwrap(shown?.findings?.findings)

    // Another value enters after the sheet was shown: it was not approved.
    let other = "ghp_" + String(repeating: "z", count: 36)
    try Data("{\"other\":\"\(other)\"}\n".utf8).write(to: fixture.paths.config.appending(path: "other.json"))
    try fixture.run(["add", "-A"], in: fixture.paths.config)
    try fixture.run(["commit", "-qm", "another"], in: fixture.paths.config)
    let again = await syncError {
      _ = try await self.fixture.sync().transfer(.push, dryRun: false, approvedPushFindings: approved)
    }
    XCTAssertEqual(again?.code, ConfigSyncErrorCode.findingsBlockPush)
    // The error lists the complete set, so the next approval covers both.
    let complete = try XCTUnwrap(again?.findings?.findings)
    XCTAssertEqual(Set(complete.map(\.path)), ["commands.json", "other.json"])

    let pushed = try await fixture.sync().transfer(.push, dryRun: false, approvedPushFindings: complete)
    XCTAssertEqual(pushed.push?.result, .pushed)

    // A commit finding is never covered by an approval.
    try writeCommands("{\"command\":\"\(other)\"}\n")
    let commit = await syncError {
      _ = try await self.fixture.sync().transfer(.sync, dryRun: false, approvedPushFindings: approved)
    }
    XCTAssertEqual(commit?.code, ConfigSyncErrorCode.findingsBlockCommit)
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
