import Foundation
import ProwlCLIShared
import XCTest

/// `prowl sync setup|status|disconnect` against real Git, with local bare repositories as remotes
/// (docs-ai 102). Each test checks the files, refs and remote, not only the result.
final class ConfigSyncSetupTests: XCTestCase {
  private var fixture: SyncFixture!

  override func setUpWithError() throws {
    fixture = try SyncFixture()
  }

  override func tearDownWithError() throws {
    fixture.remove()
  }

  // MARK: - Status before setup

  func testStatusWithoutConfigFolderIsNotSetUp() async throws {
    let status = try await fixture.sync().status()
    XCTAssertEqual(status.state, .notSetUp)
    XCTAssertEqual(status.fileCount, 0)
    XCTAssertNil(status.remote)
  }

  func testStatusOfARepositoryWithoutStateIsNotConnectedAndNeedsNoNetwork() async throws {
    try fixture.writeProfile("A")
    try fixture.run(["init", "-q", "-b", "main"], in: fixture.paths.config)
    try fixture.run(["remote", "add", "origin", "/nonexistent/remote.git"], in: fixture.paths.config)

    let status = try await fixture.sync().status()
    XCTAssertEqual(status.state, .notConnected)
    XCTAssertEqual(status.origin, "/nonexistent/remote.git")
    XCTAssertNil(status.remote)
  }

  // MARK: - Setup rows

  func testFirstMacCommitsAndConnectsWithoutPushing() async throws {
    try fixture.writeProfile("A")
    let remote = try fixture.bareRemote("first")

    let setup = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))

    XCTAssertEqual(setup.row, .commit)
    XCTAssertTrue(setup.remoteEmpty)
    XCTAssertEqual(setup.branch, "main")
    XCTAssertEqual(try fixture.output(["log", "--format=%s"], in: fixture.paths.config).count, 1)
    XCTAssertEqual(try fixture.output(["remote", "get-url", "origin"], in: fixture.paths.config), [remote.path])
    XCTAssertEqual(try fixture.output(["branch", "-r"], in: fixture.paths.config), [])
    XCTAssertEqual(try fixture.remoteBranches(remote), [], "setup never pushes")
    XCTAssertTrue(try fixture.exclude().contains(".DS_Store"))
    let state = try XCTUnwrap(ConfigSyncState.load(from: fixture.paths.state))
    XCTAssertEqual(state.git, ConfigSyncGitState(branch: "main", remoteBranchSeen: false, firstMerge: false))

    let status = try await fixture.sync().status()
    XCTAssertEqual(status.state, .connected)
    XCTAssertEqual(status.pending, .firstPush)
    XCTAssertEqual(status.remote?.branchExists, false)
  }

  func testEmptyConfigClonesTheRemote() async throws {
    let remote = try fixture.populatedRemote("shared", profiles: ["A"])

    let setup = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))

    XCTAssertEqual(setup.row, .clone)
    XCTAssertTrue(fixture.profileExists("A"))
    XCTAssertEqual(try fixture.output(["tag"], in: fixture.paths.config), [])
    XCTAssertEqual(try ConfigSyncState.load(from: fixture.paths.state)?.git?.remoteBranchSeen, true)
    let status = try await fixture.sync().status()
    XCTAssertEqual(status.remote?.ahead, 0)
    XCTAssertEqual(status.remote?.behind, 0)
    XCTAssertNil(status.pending)
  }

  func testUnrelatedSettingsNeedAChoiceAndChangeNothingWithoutOne() async throws {
    let remote = try fixture.populatedRemote("shared", profiles: ["A"])
    try fixture.writeProfile("B")

    await assertSyncError(ConfigSyncErrorCode.choiceRequired) {
      _ = try await self.fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    }
    XCTAssertFalse(fixture.exists(".git"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.state.path(percentEncoded: false)))
  }

  func testMergeChoiceIsStoredForTheFirstSyncAndSurvivesARetry() async throws {
    let remote = try fixture.populatedRemote("shared", profiles: ["A"])
    try fixture.writeProfile("B")
    let request = GitSyncSetupRequest(remote: .url(remote.path), choice: .merge)

    let setup = try await fixture.sync().setupGit(request)
    XCTAssertEqual(setup.choice, .merge)
    // A repeated setup (for example after a stop) reaches the same state from the histories.
    _ = try await fixture.sync().setupGit(request)

    XCTAssertEqual(try ConfigSyncState.load(from: fixture.paths.state)?.git?.firstMerge, true)
    XCTAssertEqual(try fixture.output(["log", "--format=%s"], in: fixture.paths.config).count, 1)
    let pending = try await fixture.sync().status().pending
    XCTAssertEqual(pending, .firstMerge)
  }

  func testReplaceLocalPutsTheCloneInPlaceAndTrashesTheOldFolder() async throws {
    let remote = try fixture.populatedRemote("shared", profiles: ["A"])
    try fixture.writeProfile("B")

    let setup = try await fixture.sync().setupGit(
      GitSyncSetupRequest(remote: .url(remote.path), choice: .replaceLocal))

    XCTAssertEqual(setup.choice, .replace)
    XCTAssertTrue(fixture.profileExists("A"))
    XCTAssertFalse(fixture.profileExists("B"))
    XCTAssertEqual(fixture.trashed.value.count, 1)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.paths.root.path(percentEncoded: false))
      .filter { $0.hasPrefix("config.sync-") }
    XCTAssertEqual(leftovers, [], "the trash closure removed the old folder; no temporary folder stays")
  }

  func testFailedCloneLeavesConfigAsItWas() async throws {
    let remote = try fixture.populatedRemote("shared", profiles: ["A"])
    try fixture.writeProfile("B")
    let request = GitSyncSetupRequest(remote: .url(remote.path), choice: .replaceLocal)
    _ = try await fixture.sync().status()
    // The checks pass, but the clone cannot make its temporary folder next to config/.
    try fixture.setRootWritable(false)
    defer { try? fixture.setRootWritable(true) }

    await assertSyncError(ConfigSyncErrorCode.remoteUnreachable) { _ = try await self.fixture.sync().setupGit(request) }
    try fixture.setRootWritable(true)

    XCTAssertTrue(fixture.profileExists("B"))
    XCTAssertFalse(fixture.exists(".git"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.state.path(percentEncoded: false)))
    XCTAssertEqual(fixture.trashed.value, [])
  }

  func testReconnectingARelatedRepositoryNeedsNoChoice() async throws {
    let remote = try fixture.populatedRemote("shared", profiles: ["A"])
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    _ = try fixture.sync().disconnect(dryRun: false)
    try fixture.writeProfile("C")

    let setup = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))

    XCTAssertEqual(setup.row, .commit)
    XCTAssertEqual(setup.choice, .none)
    XCTAssertEqual(try fixture.output(["log", "--format=%s"], in: fixture.paths.config).count, 2)
  }

  func testDryRunChangesNothing() async throws {
    let remote = try fixture.bareRemote("first")
    try fixture.writeProfile("A")

    let setup = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path), dryRun: true))

    XCTAssertTrue(setup.dryRun)
    XCTAssertEqual(setup.row, .commit)
    XCTAssertFalse(fixture.exists(".git"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.state.path(percentEncoded: false)))
  }

  // MARK: - Boundary

  func testConfigLinkIsRefused() async throws {
    let target = fixture.base.appending(path: "elsewhere")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: fixture.paths.root, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      atPath: fixture.configLinkPath, withDestinationPath: target.path(percentEncoded: false))

    await assertSyncError(ConfigSyncErrorCode.configNotDedicated) { _ = try await self.fixture.sync().status() }
  }

  func testConfigInsideAnotherRepositoryIsRefusedAndThatRepositoryDoesNotChange() async throws {
    try fixture.run(["init", "-q", "-b", "main"], in: fixture.base)
    try fixture.writeProfile("A")
    try fixture.run(["add", "-A"], in: fixture.base)
    let remote = try fixture.bareRemote("first")
    let before = try fixture.output(["diff", "--cached", "--name-status"], in: fixture.base)

    await assertSyncError(ConfigSyncErrorCode.configInOtherRepository) {
      _ = try await self.fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    }
    XCTAssertEqual(try fixture.output(["diff", "--cached", "--name-status"], in: fixture.base), before)
    XCTAssertFalse(fixture.exists(".git"))
  }

  func testInheritedGitDirectoryDoesNotRedirectGit() async throws {
    try fixture.run(["init", "-q", "-b", "main"], in: fixture.base.appending(path: "other"))
    try fixture.writeProfile("A")
    let remote = try fixture.bareRemote("first")
    let other = fixture.base.appending(path: "other/.git").path(percentEncoded: false)

    _ = try await fixture.sync(extraEnvironment: ["GIT_DIR": other, "GIT_WORK_TREE": "/"]).setupGit(
      GitSyncSetupRequest(remote: .url(remote.path)))

    XCTAssertTrue(fixture.exists(".git"))
    XCTAssertEqual(try fixture.output(["rev-list", "--all", "--count"], in: fixture.base.appending(path: "other")), ["0"])
  }

  func testLinksInConfigAreReported() async throws {
    try fixture.writeProfile("A")
    let target = fixture.base.appending(path: "dotfiles/workflows")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      at: fixture.paths.config.appending(path: "workflows"), withDestinationURL: target)

    let status = try await fixture.sync().status()
    XCTAssertEqual(status.warnings.map(\.code), [SyncWarning.linkedContent])
    XCTAssertEqual(status.warnings.first?.path, "workflows")
  }

  // MARK: - Checks

  func testDifferentOriginIsRefused() async throws {
    try fixture.writeProfile("A")
    try fixture.run(["init", "-q", "-b", "main"], in: fixture.paths.config)
    try fixture.run(["remote", "add", "origin", "/somewhere/else.git"], in: fixture.paths.config)
    let remote = try fixture.bareRemote("first")

    await assertSyncError(ConfigSyncErrorCode.originMismatch) {
      _ = try await self.fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    }
  }

  func testMergeInProgressStopsSetup() async throws {
    try fixture.writeProfile("A")
    try fixture.run(["init", "-q", "-b", "main"], in: fixture.paths.config)
    try fixture.run(["add", "-A"], in: fixture.paths.config)
    try fixture.run(["commit", "-qm", "base"], in: fixture.paths.config)
    try Data().write(to: fixture.paths.config.appending(path: ".git/MERGE_HEAD"))
    let remote = try fixture.bareRemote("first")

    await assertSyncError(ConfigSyncErrorCode.mergeInProgress) {
      _ = try await self.fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.state.path(percentEncoded: false)))
  }

  func testMissingIdentityStopsBeforeAnyWrite() async throws {
    try fixture.writeProfile("A")
    let remote = try fixture.bareRemote("first")
    let empty = fixture.base.appending(path: "empty-gitconfig")
    try Data().write(to: empty)

    await assertSyncError(ConfigSyncErrorCode.identityMissing) {
      _ = try await self.fixture.sync(extraEnvironment: ["GIT_CONFIG_GLOBAL": empty.path(percentEncoded: false)])
        .setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    }
    XCTAssertFalse(fixture.exists(".git"))
  }

  func testBranchRules() async throws {
    let trunk = try fixture.populatedRemote("trunk", profiles: ["A"], branch: "trunk")
    let setup = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(trunk.path), dryRun: true))
    XCTAssertEqual(setup.branch, "trunk")

    await assertSyncError(ConfigSyncErrorCode.branchNotFound) {
      _ = try await self.fixture.sync().setupGit(
        GitSyncSetupRequest(remote: .url(trunk.path), branch: "main", dryRun: true))
    }
  }

  func testUnreachableRemoteKeepsTheLocalStatus() async throws {
    let remote = try fixture.bareRemote("first")
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    try FileManager.default.removeItem(at: remote)
    try fixture.writeProfile("B")

    let status = try await fixture.sync().status()
    XCTAssertEqual(status.state, .connected)
    XCTAssertEqual(status.remote?.state, .unreachable)
    XCTAssertEqual(status.changedPaths, ["profiles/B/profile.json"])
  }

  func testLockAllowsOneOperation() async throws {
    let lock = try ConfigSyncLock(paths: fixture.paths)
    await assertSyncError(ConfigSyncErrorCode.busy) { _ = try await self.fixture.sync().status() }
    withExtendedLifetime(lock) {}
  }

  func testDisconnectKeepsTheRepository() async throws {
    let remote = try fixture.bareRemote("first")
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))

    XCTAssertTrue(try fixture.sync().disconnect(dryRun: true).removed)
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.paths.state.path(percentEncoded: false)))
    XCTAssertTrue(try fixture.sync().disconnect(dryRun: false).removed)
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.state.path(percentEncoded: false)))
    XCTAssertTrue(fixture.exists(".git"))
    let state = try await fixture.sync().status().state
    XCTAssertEqual(state, .notConnected)
  }

  // MARK: - Review round 1

  func testReplaceLocalWithACommonHistoryKeepsLocalCommits() async throws {
    let remote = try fixture.populatedRemote("shared", profiles: ["A"])
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    try fixture.writeProfile("C")
    try fixture.run(["add", "-A"], in: fixture.paths.config)
    try fixture.run(["commit", "-qm", "local"], in: fixture.paths.config)

    let setup = try await fixture.sync().setupGit(
      GitSyncSetupRequest(remote: .url(remote.path), choice: .replaceLocal))

    XCTAssertEqual(setup.row, .commit)
    XCTAssertEqual(setup.choice, .none)
    XCTAssertEqual(fixture.trashed.value, [])
    XCTAssertTrue(fixture.profileExists("C"))
  }

  func testFinderFilesAreNotCommitted() async throws {
    try fixture.writeProfile("A")
    try Data().write(to: fixture.paths.config.appending(path: ".DS_Store"))
    try Data().write(to: fixture.paths.config.appending(path: "profiles/A/.DS_Store"))
    let remote = try fixture.bareRemote("first")

    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))

    XCTAssertEqual(try fixture.output(["ls-files"], in: fixture.paths.config), ["profiles/A/profile.json"])
  }

  func testRemoteTimeoutKeepsTheLocalStatus() async throws {
    let remote = try fixture.bareRemote("first")
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    try fixture.run(["remote", "set-url", "origin", "ssh://example.invalid/r.git"], in: fixture.paths.config)
    try fixture.writeProfile("B")

    let status = try await fixture.sync(extraEnvironment: ["GIT_SSH_COMMAND": "sleep 10; :"], networkTimeout: 1).status()

    XCTAssertEqual(status.remote?.state, .unreachable)
    XCTAssertEqual(status.remote?.errorCode, ConfigSyncErrorCode.timedOut)
    XCTAssertEqual(status.changedPaths, ["profiles/B/profile.json"])
  }

  func testGitFileInsteadOfAFolderIsRefused() async throws {
    try fixture.writeProfile("A")
    try "gitdir: /nonexistent/worktree\n".write(
      to: fixture.paths.config.appending(path: ".git"), atomically: true, encoding: .utf8)
    let remote = try fixture.bareRemote("first")

    await assertSyncError(ConfigSyncErrorCode.configNotDedicated) { _ = try await self.fixture.sync().status() }
    await assertSyncError(ConfigSyncErrorCode.configNotDedicated) {
      _ = try await self.fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path), dryRun: true))
    }
  }

  func testDamagedIndexIsAnErrorNotACleanTree() async throws {
    let remote = try fixture.bareRemote("first")
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    try Data("damaged".utf8).write(to: fixture.paths.config.appending(path: ".git/index"))

    await assertSyncError(ConfigSyncErrorCode.gitFailed) { _ = try await self.fixture.sync().status() }
  }

  func testReadsDoNotRefreshTheIndex() async throws {
    let remote = try fixture.bareRemote("first")
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    let profile = fixture.paths.config.appending(path: "profiles/A/profile.json")
    try FileManager.default.setAttributes(
      [.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: profile.path(percentEncoded: false))
    let index = fixture.paths.config.appending(path: ".git/index")
    let before = try Data(contentsOf: index)

    _ = try await fixture.sync().status()
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path), dryRun: true))

    XCTAssertEqual(try Data(contentsOf: index), before)
  }

  func testInvalidBranchNameIsRefusedBeforeAnyWrite() async throws {
    try fixture.writeProfile("A")
    let remote = try fixture.bareRemote("first")
    let gh = try fixture.fakeGH(
      repositoryURL: String(remote.path(percentEncoded: false).dropLast(4)), visibility: "PRIVATE",
      existsAfterCreate: true)

    await assertSyncError(CLIErrorCode.invalidArgument) {
      _ = try await self.fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path), branch: "bad name"))
    }
    await assertSyncError(CLIErrorCode.invalidArgument) {
      _ = try await self.fixture.sync(ghPath: gh).setupGit(
        GitSyncSetupRequest(remote: .create("me/new"), branch: "bad..name"))
    }
    XCTAssertFalse(fixture.exists(".git"))
    XCTAssertEqual(try fixture.ghLog(), [])
  }

  func testCloneReportsTheLinksOfTheClonedTree() async throws {
    let remote = try fixture.populatedRemote("linked", profiles: ["A"]) { seed in
      try FileManager.default.createSymbolicLink(
        atPath: seed.appending(path: "workflows").path(percentEncoded: false), withDestinationPath: "../elsewhere")
    }

    let setup = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))

    XCTAssertEqual(setup.warnings.compactMap(\.path), ["workflows"])
  }

  // MARK: - Review round 2

  func testUnreadableConfigFolderIsNotEmpty() async throws {
    let remote = try fixture.populatedRemote("shared", profiles: ["A"])
    try fixture.writeProfile("B")
    let config = fixture.paths.config.path(percentEncoded: false)
    try FileManager.default.setAttributes([.posixPermissions: 0o311], ofItemAtPath: config)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: config) }

    await assertSyncError(ConfigSyncErrorCode.failed) {
      _ = try await self.fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path), dryRun: true))
    }
  }

  func testExistingExcludeRulesStay() async throws {
    try fixture.writeProfile("A")
    try fixture.run(["init", "-q", "-b", "main"], in: fixture.paths.config)
    let original = Data("# caf".utf8) + Data([0xE9]) + Data("\nlocal.json\n".utf8)
    try original.write(to: fixture.paths.config.appending(path: ".git/info/exclude"))
    try Data("secret".utf8).write(to: fixture.paths.config.appending(path: "local.json"))
    let remote = try fixture.bareRemote("first")

    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))

    let exclude = try Data(contentsOf: fixture.paths.config.appending(path: ".git/info/exclude"))
    XCTAssertEqual(exclude.prefix(original.count), original)
    XCTAssertEqual(try fixture.output(["ls-files"], in: fixture.paths.config), ["profiles/A/profile.json"])
  }

  func testANewOriginIsANewDestination() async throws {
    let first = try fixture.populatedRemote("first", profiles: ["A"])
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(first.path)))
    try fixture.run(["remote", "remove", "origin"], in: fixture.paths.config)
    let second = try fixture.bareRemote("second")

    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(second.path)))

    XCTAssertEqual(try ConfigSyncState.load(from: fixture.paths.state)?.git?.remoteBranchSeen, false)
    let pending = try await fixture.sync().status().pending
    XCTAssertEqual(pending, .firstPush)
  }

  func testEmbeddedRepositoriesAreReported() async throws {
    try fixture.writeProfile("A")
    let inner = fixture.paths.config.appending(path: "workflows/mine", directoryHint: .isDirectory)
    try fixture.run(["init", "-q", "-b", "main"], in: inner)
    try Data("x".utf8).write(to: inner.appending(path: "workflow.yaml"))
    try fixture.run(["add", "-A"], in: inner)
    try fixture.run(["commit", "-qm", "inner"], in: inner)
    let remote = try fixture.bareRemote("first")

    let setup = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    XCTAssertEqual(setup.warnings.filter { $0.path != nil }.map(\.code), [SyncWarning.embeddedRepository])
    XCTAssertEqual(setup.warnings.compactMap(\.path), ["workflows/mine"])

    // A clone has only the gitlink, an empty folder; the index still reports it.
    try fixture.run(["push", "-q", "origin", "main"], in: fixture.paths.config)
    try FileManager.default.removeItem(at: fixture.paths.config)
    try FileManager.default.removeItem(at: fixture.paths.state)
    let clone = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    XCTAssertEqual(clone.row, .clone)
    XCTAssertEqual(clone.warnings.compactMap(\.path), ["workflows/mine"])
  }

  func testRewrittenURLsAreTheSameRemote() async throws {
    try fixture.writeProfile("A")
    let remote = try fixture.bareRemote("first")
    let config = fixture.base.appending(path: "gitconfig-rewrite")
    try (try String(contentsOf: fixture.gitConfig, encoding: .utf8)
      + "[url \"\(remote.path(percentEncoded: false))\"]\n\tinsteadOf = https://example.invalid/me/conf.git\n")
      .write(to: config, atomically: true, encoding: .utf8)
    let sync = fixture.sync(extraEnvironment: ["GIT_CONFIG_GLOBAL": config.path(percentEncoded: false)])
    let request = GitSyncSetupRequest(remote: .url("https://example.invalid/me/conf.git"))

    _ = try await sync.setupGit(request)
    _ = try await sync.setupGit(request)

    await assertSyncError(ConfigSyncErrorCode.originMismatch) {
      _ = try await sync.setupGit(GitSyncSetupRequest(remote: .url(self.fixture.base.appending(path: "other.git").path)))
    }
  }

  func testFailedCommitCanBeRetried() async throws {
    try fixture.writeProfile("A")
    let remote = try fixture.bareRemote("first")
    let hooks = fixture.base.appending(path: "failing-hooks")
    try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
    let hook = hooks.appending(path: "pre-commit")
    try "#!/bin/sh\nexit 1\n".write(to: hook, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path(percentEncoded: false))
    let failing = fixture.base.appending(path: "gitconfig-failing-hook")
    try (try String(contentsOf: fixture.gitConfig, encoding: .utf8)
      + "[core]\n\thooksPath = \(hooks.path(percentEncoded: false))\n")
      .write(to: failing, atomically: true, encoding: .utf8)

    await assertSyncError(ConfigSyncErrorCode.gitFailed) {
      _ = try await self.fixture.sync(extraEnvironment: ["GIT_CONFIG_GLOBAL": failing.path(percentEncoded: false)])
        .setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.state.path(percentEncoded: false)))

    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    XCTAssertEqual(try fixture.output(["log", "--format=%s"], in: fixture.paths.config).count, 1)
    XCTAssertEqual(try fixture.output(["remote"], in: fixture.paths.config), ["origin"])
  }

  func testSetupWaitsUntilTheAppMovedTheSettingsOfAnEarlierVersion() async throws {
    let remote = try fixture.bareRemote("first")
    // An earlier Prowl left global.user.json, and this version of the app did not run yet.
    try FileManager.default.createDirectory(at: fixture.paths.root, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: fixture.paths.legacyUserSettings)

    await assertSyncError(ConfigSyncErrorCode.settingsNotMigrated) {
      _ = try await self.fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    }
    await assertSyncError(ConfigSyncErrorCode.settingsNotMigrated) {
      _ = try await self.fixture.sync().transfer(.pull, dryRun: true)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.config.appending(path: ".git").path))

    // The app split the file: global.local.json records it.
    try fixture.writeProfile("A")
    try Data("{}".utf8).write(to: fixture.paths.localSettings)
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    XCTAssertEqual(try fixture.output(["remote"], in: fixture.paths.config), ["origin"])
  }

  func testCommitsDoNotSignWhenTheUserConfigSigns() async throws {
    try fixture.writeProfile("A")
    let remote = try fixture.bareRemote("first")
    // A signing program that cannot sign, as a pinentry or 1Password prompt that nobody answers.
    let signing = fixture.base.appending(path: "gitconfig-signing")
    try (try String(contentsOf: fixture.gitConfig, encoding: .utf8) + "[commit]\n\tgpgsign = true\n[gpg]\n\tprogram = false\n")
      .write(to: signing, atomically: true, encoding: .utf8)

    _ = try await fixture.sync(extraEnvironment: ["GIT_CONFIG_GLOBAL": signing.path(percentEncoded: false)])
      .setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    XCTAssertEqual(try fixture.output(["log", "--format=%G?"], in: fixture.paths.config), ["N"])
  }

  func testConflictOfACherryPickIsNotAMerge() async throws {
    try fixture.writeProfile("A")
    let config = fixture.paths.config
    try fixture.run(["init", "-q", "-b", "main"], in: config)
    try fixture.run(["add", "-A"], in: config)
    try fixture.run(["commit", "-qm", "base"], in: config)
    try fixture.run(["checkout", "-qb", "other"], in: config)
    try "{\"name\":\"other\"}\n".write(to: config.appending(path: "profiles/A/profile.json"), atomically: true, encoding: .utf8)
    try fixture.run(["commit", "-qam", "other"], in: config)
    try fixture.run(["checkout", "-q", "main"], in: config)
    try "{\"name\":\"main\"}\n".write(to: config.appending(path: "profiles/A/profile.json"), atomically: true, encoding: .utf8)
    try fixture.run(["commit", "-qam", "main"], in: config)
    _ = try? fixture.run(["cherry-pick", "other"], in: config)
    let index = try Data(contentsOf: config.appending(path: ".git/index"))
    let remote = try fixture.bareRemote("first")

    await assertSyncError(ConfigSyncErrorCode.gitOperationInProgress) {
      _ = try await self.fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    }
    XCTAssertEqual(try Data(contentsOf: config.appending(path: ".git/index")), index)
  }

  // MARK: - Review round 3

  func testChangedOriginIsANewDestination() async throws {
    let first = try fixture.populatedRemote("first", profiles: ["A"])
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(first.path)))
    let second = try fixture.bareRemote("second")
    try fixture.run(["remote", "set-url", "origin", second.path], in: fixture.paths.config)

    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(second.path)))

    XCTAssertEqual(try ConfigSyncState.load(from: fixture.paths.state)?.git?.remoteBranchSeen, false)
    let pending = try await fixture.sync().status().pending
    XCTAssertEqual(pending, .firstPush)
  }

  func testPushRewriteToAnotherURLStopsSetupBeforeItConnects() async throws {
    let remote = try fixture.populatedRemote("shared", profiles: ["A"])
    let config = fixture.base.appending(path: "gitconfig-push-rewrite")
    try (try String(contentsOf: fixture.gitConfig, encoding: .utf8)
      + "[url \"/elsewhere/\"]\n\tpushInsteadOf = \(fixture.base.path(percentEncoded: false))\n")
      .write(to: config, atomically: true, encoding: .utf8)
    let sync = fixture.sync(extraEnvironment: ["GIT_CONFIG_GLOBAL": config.path(percentEncoded: false)])

    // The clone row: config/ is not replaced.
    await assertSyncError(ConfigSyncErrorCode.pushURLUnsupported) {
      _ = try await sync.setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.config.path(percentEncoded: false)))

    // A fresh commit row: the check comes before any write, also in a dry run.
    try fixture.writeProfile("B")
    let empty = try fixture.bareRemote("empty")
    for dryRun in [true, false] {
      await assertSyncError(ConfigSyncErrorCode.pushURLUnsupported) {
        _ = try await sync.setupGit(GitSyncSetupRequest(remote: .url(empty.path), dryRun: dryRun))
      }
    }
    XCTAssertFalse(fixture.exists(".git"))

    // A dirty repository without origin: no new commit.
    try fixture.run(["init", "-q", "-b", "main"], in: fixture.paths.config)
    try fixture.run(["add", "-A"], in: fixture.paths.config)
    try fixture.run(["commit", "-qm", "base"], in: fixture.paths.config)
    try fixture.writeProfile("C")
    let head = try fixture.output(["rev-parse", "HEAD"], in: fixture.paths.config)
    await assertSyncError(ConfigSyncErrorCode.pushURLUnsupported) {
      _ = try await sync.setupGit(GitSyncSetupRequest(remote: .url(empty.path)))
    }
    XCTAssertEqual(try fixture.output(["rev-parse", "HEAD"], in: fixture.paths.config), head)
    XCTAssertEqual(try fixture.output(["remote"], in: fixture.paths.config), [])
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.state.path(percentEncoded: false)))
  }

  func testCloneNamesItsRemoteOrigin() async throws {
    let remote = try fixture.populatedRemote("shared", profiles: ["A"])
    let config = fixture.base.appending(path: "gitconfig-remote-name")
    try (try String(contentsOf: fixture.gitConfig, encoding: .utf8) + "[clone]\n\tdefaultRemoteName = upstream\n")
      .write(to: config, atomically: true, encoding: .utf8)
    let sync = fixture.sync(extraEnvironment: ["GIT_CONFIG_GLOBAL": config.path(percentEncoded: false)])

    _ = try await sync.setupGit(GitSyncSetupRequest(remote: .url(remote.path)))

    XCTAssertEqual(try fixture.output(["remote"], in: fixture.paths.config), ["origin"])
    let status = try await sync.status()
    XCTAssertEqual(status.remote?.state, .reachable)
  }

  func testEmbeddedRepositoryAdviceKeepsItsHistory() async throws {
    try fixture.writeProfile("A")
    let inner = fixture.paths.config.appending(path: "workflows/mine", directoryHint: .isDirectory)
    try fixture.run(["init", "-q", "-b", "main"], in: inner)

    let status = try await fixture.sync().status()

    let message = try XCTUnwrap(status.warnings.first { $0.code == SyncWarning.embeddedRepository }?.message)
    XCTAssertFalse(message.contains("remove"))
  }

  // MARK: - GitHub through gh

  func testCreateUsesAnExistingPrivateRepository() async throws {
    let remote = try fixture.populatedRemote("existing", profiles: ["A"])
    let gh = try fixture.fakeGH(repositoryURL: String(remote.path(percentEncoded: false).dropLast(4)), visibility: "PRIVATE")

    let setup = try await fixture.sync(ghPath: gh).setupGit(GitSyncSetupRequest(remote: .create("me/existing")))

    XCTAssertFalse(setup.createsRepository)
    XCTAssertEqual(setup.row, .clone)
    XCTAssertEqual(try fixture.ghLog(), ["repo view", "config get"])
  }

  func testCreateMakesTheRepositoryOneTime() async throws {
    let remote = try fixture.bareRemote("created")
    let gh = try fixture.fakeGH(
      repositoryURL: String(remote.path(percentEncoded: false).dropLast(4)), visibility: "PRIVATE", existsAfterCreate: true)
    try fixture.writeProfile("A")

    let dryRun = try await fixture.sync(ghPath: gh).setupGit(GitSyncSetupRequest(remote: .create("me/created"), dryRun: true))
    XCTAssertTrue(dryRun.createsRepository)
    let setup = try await fixture.sync(ghPath: gh).setupGit(GitSyncSetupRequest(remote: .create("me/created")))
    XCTAssertTrue(setup.createsRepository)
    _ = try await fixture.sync(ghPath: gh).setupGit(GitSyncSetupRequest(remote: .create("me/created")))

    XCTAssertEqual(try fixture.ghLog().filter { $0 == "repo create" }.count, 1)
    XCTAssertEqual(try fixture.output(["remote", "get-url", "origin"], in: fixture.paths.config), [remote.path(percentEncoded: false)])
  }

  func testCreateRefusesAPublicRepository() async throws {
    let remote = try fixture.bareRemote("public")
    let gh = try fixture.fakeGH(repositoryURL: String(remote.path(percentEncoded: false).dropLast(4)), visibility: "PUBLIC")

    await assertSyncError(ConfigSyncErrorCode.remotePublic) {
      _ = try await self.fixture.sync(ghPath: gh).setupGit(GitSyncSetupRequest(remote: .create("me/public")))
    }
  }

  // MARK: - Helpers

  private func assertSyncError(
    _ code: String, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void
  ) async {
    do {
      try await body()
      XCTFail("Expected \(code)", file: file, line: line)
    } catch let error as ConfigSyncError {
      XCTAssertEqual(error.code, code, error.message, file: file, line: line)
    } catch {
      XCTFail("Unexpected error \(error)", file: file, line: line)
    }
  }
}

final class ConfigSyncGitRemoteTests: XCTestCase {
  func testRedactionRemovesCredentialsOnly() {
    XCTAssertEqual(ConfigSyncGitRemote.redacted("https://me:token@github.com/a/b.git"), "https://github.com/a/b.git")
    XCTAssertEqual(ConfigSyncGitRemote.redacted("https://token@github.com/a/b.git"), "https://github.com/a/b.git")
    XCTAssertEqual(ConfigSyncGitRemote.redacted("ssh://git@github.com/a/b.git"), "ssh://git@github.com/a/b.git")
    XCTAssertEqual(ConfigSyncGitRemote.redacted("git@github.com:a/b.git"), "git@github.com:a/b.git")
  }

  func testGitHubRepositoryNames() {
    XCTAssertEqual(ConfigSyncGitRemote.githubRepository("git@github.com:me/conf.git"), "me/conf")
    XCTAssertEqual(ConfigSyncGitRemote.githubRepository("https://github.com/me/conf"), "me/conf")
    XCTAssertEqual(ConfigSyncGitRemote.githubRepository("ssh://git@github.com/me/conf.git"), "me/conf")
    XCTAssertNil(ConfigSyncGitRemote.githubRepository("git@gitlab.com:me/conf.git"))
    XCTAssertNil(ConfigSyncGitRemote.githubRepository("/local/conf.git"))
  }

  func testBranchTipNeedsTheExactRef() {
    let output = "1111\trefs/heads/archive/main\n2222\trefs/heads/mainline\n"
    XCTAssertNil(ConfigSyncGitRemote.tip(of: "main", lsRemoteOutput: output))
    XCTAssertEqual(ConfigSyncGitRemote.tip(of: "main", lsRemoteOutput: output + "3333\trefs/heads/main\n"), "3333")
  }

  func testBranchSelection() throws {
    XCTAssertEqual(try ConfigSyncGitRemote.selectBranch(requested: nil, remoteBranches: [], defaultBranch: nil), "main")
    XCTAssertEqual(
      try ConfigSyncGitRemote.selectBranch(requested: nil, remoteBranches: ["main", "trunk"], defaultBranch: "trunk"),
      "trunk")
    XCTAssertEqual(
      try ConfigSyncGitRemote.selectBranch(requested: nil, remoteBranches: ["main", "x"], defaultBranch: nil), "main")
    XCTAssertThrowsError(try ConfigSyncGitRemote.selectBranch(requested: nil, remoteBranches: ["x"], defaultBranch: nil))
  }
}
