import Foundation
import ProwlCLIShared
import XCTest

final class ConfigSyncProfileFilesTests: XCTestCase {
  private let id = UUID()
  private var fixture: SyncFixture!
  private var remote: URL!
  private let files = FileManager.default

  override func setUpWithError() throws {
    fixture = try SyncFixture()
    remote = try fixture.bareRemote("profiles")
  }

  override func tearDownWithError() throws {
    fixture.remove()
  }

  private func home(_ paths: ConfigSyncPaths) -> URL {
    paths.root.appending(path: "agent-profiles/\(id.uuidString)")
  }

  private var portable: URL { fixture.paths.config.appending(path: "profiles/\(id.uuidString)") }

  private func write(_ text: String, to url: URL) throws {
    try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
  }

  private func connect(_ runtime: String) async throws -> ConfigSync {
    let profile = """
      {"id":"\(id.uuidString)","name":"Work","runtime":"\(runtime)","bindsDedicatedHome":true}
      """
    try write(profile, to: portable.appending(path: "profile.json"))
    let sync = fixture.sync()
    _ = try await sync.setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    return sync
  }

  func testCodexMovesOnlyChosenFilesAndClonesLinks() async throws {
    let sync = try await connect("codex")
    let local = home(sync.paths)
    try write("private", to: local.appending(path: "auth.json"))
    try write("instructions", to: local.appending(path: "AGENTS.md"))
    try write("generated", to: local.appending(path: "skills/.system/cache"))
    try write("skill", to: local.appending(path: "skills/example/SKILL.md"))
    for file in sync.paths.profileFiles() {
      try await sync.moveProfileFile(file)
      XCTAssertEqual(
        try files.destinationOfSymbolicLink(atPath: local.appending(path: file.filename).path),
        portable.appending(path: file.filename).path)
    }
    _ = try await sync.transfer(.sync, dryRun: false)
    let tree = try fixture.run(["ls-tree", "-r", "--name-only", "main"], in: remote)
    XCTAssertFalse(tree.contains("auth.json"))
    XCTAssertFalse(tree.contains(".system"))
    XCTAssertTrue(tree.contains("skills/example/SKILL.md"))
    let other = fixture.sync(paths: fixture.otherMac())
    _ = try await other.setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    let second = home(other.paths)
    XCTAssertEqual(try String(contentsOf: second.appending(path: "AGENTS.md"), encoding: .utf8), "instructions")
    XCTAssertEqual(try String(contentsOf: second.appending(path: "skills/example/SKILL.md"), encoding: .utf8), "skill")
    XCTAssertFalse(files.fileExists(atPath: second.appending(path: "auth.json").path))
    try write("updated", to: second.appending(path: "skills/example/SKILL.md"))
    _ = try await other.transfer(.sync, dryRun: false)
    _ = try await sync.transfer(.pull, dryRun: false)
    XCTAssertEqual(try String(contentsOf: local.appending(path: "skills/example/SKILL.md"), encoding: .utf8), "updated")
  }

  /// An icon image of a profile (docs-ai 053.007) is a binary file next to `profile.json`.
  func testIconImageSyncsUnchangedAndItsReplacementRemovesTheOldFile() async throws {
    let sync = try await connect("claude")
    let image = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0xFF]) + Data((0...255).map(UInt8.init))
    try image.write(to: portable.appending(path: "icon-a.png"))
    _ = try await sync.transfer(.sync, dryRun: false)
    let other = fixture.sync(paths: fixture.otherMac())
    _ = try await other.setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    let second = other.paths.config.appending(path: "profiles/\(id.uuidString)")
    XCTAssertEqual(try Data(contentsOf: second.appending(path: "icon-a.png")), image)

    try files.removeItem(at: portable.appending(path: "icon-a.png"))
    try image.write(to: portable.appending(path: "icon-b.png"))
    _ = try await sync.transfer(.sync, dryRun: false)
    _ = try await other.transfer(.pull, dryRun: false)
    XCTAssertEqual(try files.contentsOfDirectory(atPath: second.path).sorted(), ["icon-b.png", "profile.json"])
  }

  func testClaudePullLeavesExistingInstructionsAloneAndRetries() async throws {
    let sync = try await connect("claude")
    _ = try await sync.transfer(.sync, dryRun: false)
    let other = fixture.sync(paths: fixture.otherMac())
    _ = try await other.setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    let second = home(other.paths)
    let instructions = second.appending(path: "CLAUDE.md")
    try write("local", to: instructions)
    let choices = sync.paths.profileFiles()
    XCTAssertEqual(choices.map(\.filename), ["CLAUDE.md", "skills"])
    for file in choices { try await sync.moveProfileFile(file) }
    try write("remote", to: portable.appending(path: "CLAUDE.md"))
    _ = try await sync.transfer(.sync, dryRun: false)
    _ = try await other.transfer(.pull, dryRun: true)
    XCTAssertFalse(files.fileExists(atPath: second.appending(path: "skills").path))
    let report = try await other.transfer(.pull, dryRun: false)
    XCTAssertTrue(report.warnings.contains { $0.code == "PROFILE_FILE_CONFLICT" })
    XCTAssertEqual(try String(contentsOf: instructions, encoding: .utf8), "local")
    XCTAssertNoThrow(try files.destinationOfSymbolicLink(atPath: second.appending(path: "skills").path))
    try files.moveItem(at: instructions, to: second.appending(path: "local.md"))
    _ = try await other.status()
    XCTAssertFalse(files.fileExists(atPath: instructions.path))
    _ = try await other.transfer(.pull, dryRun: false)
    XCTAssertEqual(try String(contentsOf: instructions, encoding: .utf8), "remote")
    XCTAssertFalse(files.fileExists(atPath: second.appending(path: "AGENTS.md").path))
  }

  func testAutomaticPullReplacesOnlyGeneratedSkillsAndPreservesLocalCopy() async throws {
    let sync = try await connect("codex")
    _ = try await sync.transfer(.sync, dryRun: false)
    let other = fixture.sync(paths: fixture.otherMac())
    _ = try await other.setupGit(GitSyncSetupRequest(remote: .url(remote.path), enablesAutomaticSync: true))
    let local = home(other.paths)
    try write("generated", to: local.appending(path: "skills/.system/cache"))
    try write("private", to: local.appending(path: "AGENTS.md"))
    let skills = try XCTUnwrap(sync.paths.profileFiles().last)
    try await sync.moveProfileFile(skills)
    _ = try await sync.transfer(.sync, dryRun: false)
    guard case .synced = try await other.automaticSync() else { return XCTFail("Expected a sync") }
    XCTAssertNoThrow(try files.destinationOfSymbolicLink(atPath: local.appending(path: "skills").path))
    let backup = try XCTUnwrap(
      try files.contentsOfDirectory(atPath: local.path).first { $0.hasPrefix("skills.local-") })
    XCTAssertTrue(files.fileExists(atPath: local.appending(path: "\(backup)/.system/cache").path))
    XCTAssertFalse(files.fileExists(atPath: portable.appending(path: "AGENTS.md").path))
    XCTAssertEqual(try String(contentsOf: local.appending(path: "AGENTS.md"), encoding: .utf8), "private")
    let status = try await other.status()
    XCTAssertTrue(status.changedPaths.isEmpty)
  }

  func testIgnoredSkillRollsBackAndForeignLinksAreRejected() async throws {
    let sync = try await connect("claude")
    let local = home(sync.paths).appending(path: "skills")
    try write("local", to: local.appending(path: "example/SKILL.md"))
    let skills = try XCTUnwrap(sync.paths.profileFiles().last)
    try write("SKILL.md\n", to: fixture.paths.config.appending(path: ".gitignore"))
    do {
      try await sync.moveProfileFile(skills)
      XCTFail("Expected an ignored file to stop the move")
    } catch let error as ConfigSyncError {
      XCTAssertTrue(error.message.contains("ignores"))
    }
    XCTAssertFalse(files.fileExists(atPath: portable.appending(path: "skills").path))
    XCTAssertFalse(files.fileExists(atPath: local.appending(path: ".gitignore").path))
    XCTAssertEqual(try String(contentsOf: local.appending(path: "example/SKILL.md"), encoding: .utf8), "local")
    try files.createSymbolicLink(at: local.appending(path: "external"), withDestinationURL: fixture.base)
    do {
      try await sync.moveProfileFile(skills)
      XCTFail("Expected link rejection")
    } catch let error as ConfigSyncError {
      XCTAssertTrue(error.message.contains("links"))
    }
  }

  func testPullCannotUseSymlinkedHomeOrPortableTarget() async throws {
    let sync = try await connect("claude")
    let local = home(sync.paths)
    let external = fixture.base.appending(path: "external")
    try files.createDirectory(at: external, withIntermediateDirectories: true)
    try files.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
    try files.createSymbolicLink(at: local, withDestinationURL: external)
    try write("remote", to: portable.appending(path: "CLAUDE.md"))
    try files.createSymbolicLink(at: portable.appending(path: "skills"), withDestinationURL: external)
    let report = try await sync.transfer(.pull, dryRun: false)
    XCTAssertEqual(report.warnings.filter { $0.code == SyncWarning.profileFileConflict }.count, 2)
    XCTAssertTrue(try files.contentsOfDirectory(atPath: external.path).isEmpty)
    try files.removeItem(at: local)
    _ = try await sync.transfer(.pull, dryRun: false)
    XCTAssertFalse(files.fileExists(atPath: local.appending(path: "skills").path))
    XCTAssertEqual(try String(contentsOf: local.appending(path: "CLAUDE.md"), encoding: .utf8), "remote")
  }

  func testStaleBindingAndDisconnectedMovesFailClosed() async throws {
    let sync = try await connect("codex")
    let file = try XCTUnwrap(sync.paths.profileFiles().first)
    let profile = portable.appending(path: "profile.json")
    let json = try String(contentsOf: profile, encoding: .utf8)
    try write(json.replacing("true", with: "false"), to: profile)
    XCTAssertTrue(sync.paths.profileFiles().isEmpty)
    do {
      try await sync.moveProfileFile(file)
      XCTFail("Expected a stale choice")
    } catch let error as ConfigSyncError {
      XCTAssertEqual(error.code, ConfigSyncErrorCode.changedDuringRun)
    }
    try write(json, to: profile)
    _ = try sync.disconnect(dryRun: false)
    do {
      try await sync.moveProfileFile(file)
      XCTFail("Expected a connection check")
    } catch let error as ConfigSyncError {
      XCTAssertEqual(error.code, ConfigSyncErrorCode.notConnected)
    }
    XCTAssertFalse(files.fileExists(atPath: home(sync.paths).path))
  }

  func testInstructionFindingsStillStopTheCommit() async throws {
    let sync = try await connect("codex")
    try write("ghp_" + String(repeating: "x", count: 36), to: home(sync.paths).appending(path: "AGENTS.md"))
    try await sync.moveProfileFile(XCTUnwrap(sync.paths.profileFiles().first))
    do {
      _ = try await sync.transfer(.sync, dryRun: false)
      XCTFail("Expected a finding")
    } catch let error as ConfigSyncError {
      XCTAssertEqual(error.code, ConfigSyncErrorCode.findingsBlockCommit)
    }
    XCTAssertTrue(try fixture.remoteBranches(remote).isEmpty)
  }

  func testPullRemovesOnlyAnExactManagedLinkWhenItsTargetGoesAway() async throws {
    let sync = try await connect("claude")
    let file = try XCTUnwrap(sync.paths.profileFiles().first)
    try await sync.moveProfileFile(file)
    _ = try await sync.transfer(.sync, dryRun: false)
    let other = fixture.sync(paths: fixture.otherMac())
    _ = try await other.setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    let link = home(other.paths).appending(path: file.filename)
    try files.removeItem(at: portable.appending(path: file.filename))
    _ = try await sync.transfer(.sync, dryRun: false)
    _ = try await other.transfer(.pull, dryRun: false)
    XCTAssertThrowsError(try files.destinationOfSymbolicLink(atPath: link.path))
    try write("private", to: link)
    _ = try await other.transfer(.pull, dryRun: false)
    XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), "private")
  }

  func testLinkStatusAndRuntimeSwitch() async throws {
    let sync = try await connect("codex")
    let local = home(sync.paths)
    let instructions = local.appending(path: "AGENTS.md")
    XCTAssertEqual(sync.paths.profileFiles().map(\.linkState), [.missing, .missing])
    try write("rules", to: instructions)
    XCTAssertEqual(sync.paths.profileFiles().first?.linkState, .local)
    for item in sync.paths.profileFiles() {
      try await sync.moveProfileFile(item)
    }
    XCTAssertEqual(sync.paths.profileFiles().map(\.linkState), [.linked, .linked])
    let profile = portable.appending(path: "profile.json")
    let json = try String(contentsOf: profile, encoding: .utf8)
    try write(json.replacing("codex", with: "claude"), to: profile)
    _ = try await sync.transfer(.sync, dryRun: false)
    let current = sync.paths.profileFiles()
    XCTAssertEqual(current.filter(\.isActive).map(\.filename), ["CLAUDE.md", "skills"])
    XCTAssertEqual(current.filter(\.isActive).map(\.linkState), [.missing, .linked])
    XCTAssertEqual(current.filter { !$0.isActive }.map(\.linkState), [.linked])
    XCTAssertEqual(try String(contentsOf: instructions, encoding: .utf8), "rules")

    let other = fixture.sync(paths: fixture.otherMac())
    _ = try await other.setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    XCTAssertEqual(other.paths.profileFiles().first { !$0.isActive }?.linkState, .unlinked)
    XCTAssertFalse(files.fileExists(atPath: home(other.paths).appending(path: "AGENTS.md").path))
    try files.removeItem(at: instructions)
    try write("local", to: instructions)
    try write(json, to: profile)
    XCTAssertEqual(sync.paths.profileFiles().first?.linkState, .conflict)
    try files.removeItem(at: instructions)
    try files.createSymbolicLink(at: instructions, withDestinationURL: fixture.base)
    XCTAssertEqual(sync.paths.profileFiles().first?.linkState, .conflict)
  }

  func testSwitchingFromClaudeToCodexKeepsGeneratedSkillsOutOfGit() async throws {
    let sync = try await connect("claude")
    try await sync.moveProfileFile(XCTUnwrap(sync.paths.profileFiles().last))
    let profile = portable.appending(path: "profile.json")
    let json = try String(contentsOf: profile, encoding: .utf8)
    try write(json.replacing("claude", with: "codex"), to: profile)
    try write("generated", to: home(sync.paths).appending(path: "skills/.system/cache"))
    _ = try await sync.transfer(.sync, dryRun: false)
    let tree = try fixture.run(["ls-tree", "-r", "--name-only", "main"], in: remote)
    XCTAssertFalse(tree.contains(".system"))
  }
}
