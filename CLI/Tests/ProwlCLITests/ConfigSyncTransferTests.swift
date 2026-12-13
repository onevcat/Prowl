import Foundation
import ProwlCLIShared
import XCTest

/// `prowl sync`, `pull`, `push` and `abort` with two data roots (two Macs) and a local bare remote
/// (docs-ai 102 S2). Each test checks files, refs and the remote, not only the result.
final class ConfigSyncTransferTests: XCTestCase {
  private var fixture: SyncFixture!
  private var remote: URL!
  private var mac2: ConfigSyncPaths!

  override func setUpWithError() throws {
    fixture = try SyncFixture()
    remote = try fixture.bareRemote("shared")
    mac2 = fixture.otherMac()
  }

  override func tearDownWithError() throws {
    fixture.remove()
  }

  private func connectFirstMac(profiles: [String] = ["A"]) async throws {
    for profile in profiles { try fixture.writeProfile(profile) }
    try writeIndex(profiles, in: fixture.paths.config)
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    _ = try await fixture.sync().transfer(.sync, dryRun: false)
  }

  private func writeIndex(_ order: [String], in config: URL) throws {
    let folder = config.appending(path: "profiles", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let text = "{\"did_seed\":true,\"order\":[\(order.map { "\"\($0)\"" }.joined(separator: ","))]}\n"
    try text.write(to: folder.appending(path: "index.json"), atomically: true, encoding: .utf8)
  }

  private func remoteHead() throws -> [String] {
    try fixture.output(["rev-parse", "refs/heads/main"], in: remote)
  }

  /// The second Mac with its own profile `B`, connected with `--merge`.
  private func connectSecondMacWithMerge() async throws {
    try fixture.writeProfile("B", in: mac2.config)
    try writeIndex(["B"], in: mac2.config)
    _ = try await fixture.sync(paths: mac2).setupGit(GitSyncSetupRequest(remote: .url(remote.path), choice: .merge))
  }

  private func conflict(_ body: () async throws -> Void) async throws -> SyncConflictDetails {
    do {
      try await body()
    } catch let error as ConfigSyncError where error.code == ConfigSyncErrorCode.mergeConflict {
      return try XCTUnwrap(error.conflict)
    }
    XCTFail("Expected MERGE_CONFLICT")
    throw CancellationError()
  }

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

  // MARK: - First push and first merge

  func testFirstSyncPushesAndRecordsTheBranch() async throws {
    try await connectFirstMac()

    XCTAssertEqual(try fixture.remoteBranches(remote), ["main"])
    let state = try XCTUnwrap(ConfigSyncState.load(from: fixture.paths.state))
    XCTAssertEqual(state.git?.remoteBranchSeen, true)
    XCTAssertEqual(state.lastRun?.result, "ok")
    let status = try await fixture.sync().status()
    XCTAssertNil(status.pending)
    XCTAssertEqual(status.remote?.ahead, 0)
  }

  func testSecondMacMergesThroughAConflictThatTheUserResolves() async throws {
    try await connectFirstMac()
    try await connectSecondMacWithMerge()
    let second = fixture.sync(paths: mac2)

    let prediction = try await second.transfer(.sync, dryRun: true)
    XCTAssertEqual(prediction.pull?.predictedConflicts, ["profiles/index.json"])

    let details = try await conflict { _ = try await second.transfer(.sync, dryRun: false) }
    XCTAssertEqual(details.paths, [SyncConflictPath(path: "profiles/index.json", kind: .bothAdded)])
    XCTAssertTrue(details.continueCommand.hasSuffix("prowl sync"))
    XCTAssertTrue(details.resolvePrompt.contains(mac2.config.path(percentEncoded: false).trimmingCharacters(in: ["/"])))
    XCTAssertEqual(try ConfigSyncState.load(from: mac2.state)?.pendingConflict?.action, "sync")

    // Untouched: still the conflict. Staged with markers: refused. Not staged: refused.
    _ = try await conflict { _ = try await second.transfer(.sync, dryRun: false) }
    try fixture.run(["add", "profiles/index.json"], in: mac2.config)
    let markers = try await conflict { _ = try await second.transfer(.sync, dryRun: false) }
    XCTAssertEqual(markers.paths.map(\.kind), [.markersStaged])
    try writeIndex(["A", "B"], in: mac2.config)
    await assertSyncError(ConfigSyncErrorCode.resolutionNotStaged) {
      _ = try await second.transfer(.sync, dryRun: false)
    }

    try fixture.run(["add", "profiles/index.json"], in: mac2.config)
    let done = try await second.transfer(.sync, dryRun: false)
    XCTAssertEqual(done.pull?.result, .mergeCompleted)
    XCTAssertEqual(done.push?.result, .pushed)
    XCTAssertNil(try ConfigSyncState.load(from: mac2.state)?.pendingConflict)
    XCTAssertEqual(try ConfigSyncState.load(from: mac2.state)?.git?.firstMerge, false)

    let first = try await fixture.sync().transfer(.sync, dryRun: false)
    XCTAssertEqual(first.pull?.result, .fastForward)
    XCTAssertTrue(fixture.profileExists("B"))
  }

  func testUnrelatedHistoriesWithoutAChoiceStop() async throws {
    try await connectFirstMac()
    // The remote is replaced with a new root (for example by a force push from elsewhere).
    let seed = fixture.base.appending(path: "seeds/other", directoryHint: .isDirectory)
    try fixture.run(["init", "-q", "-b", "main"], in: seed)
    try fixture.writeProfile("Z", in: seed)
    try fixture.run(["add", "-A"], in: seed)
    try fixture.run(["commit", "-qm", "other root"], in: seed)
    try fixture.run(["push", "-qf", remote.path(percentEncoded: false), "main"], in: seed)

    await assertSyncError(ConfigSyncErrorCode.choiceRequired) {
      _ = try await self.fixture.sync().transfer(.pull, dryRun: false)
    }
    XCTAssertFalse(fixture.profileExists("Z"))
  }

  // MARK: - Directions

  func testPullNeverPushes() async throws {
    try await connectFirstMac()
    let before = try remoteHead()
    try fixture.writeProfile("C")

    let pull = try await fixture.sync().transfer(.pull, dryRun: false)

    XCTAssertEqual(pull.committedPaths, ["profiles/C/profile.json"])
    XCTAssertNil(pull.push)
    XCTAssertEqual(try remoteHead(), before)
  }

  func testPullOnlyConflictContinuesWithPull() async throws {
    try await connectFirstMac()
    try await connectSecondMacWithMerge()

    let details = try await conflict { _ = try await self.fixture.sync(paths: self.mac2).transfer(.pull, dryRun: false) }

    XCTAssertTrue(details.continueCommand.hasSuffix("prowl sync pull"))
    XCTAssertTrue(details.continueCommand.hasPrefix(ConfigSyncPaths.debugDataDirectoryVariable))
  }

  func testPushBehindTheRemoteStopsAndLeavesTheRemote() async throws {
    try await connectFirstMac()
    _ = try await fixture.sync(paths: mac2).setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    try fixture.writeProfile("B", in: mac2.config)
    _ = try await fixture.sync(paths: mac2).transfer(.sync, dryRun: false)
    let before = try remoteHead()
    try fixture.writeProfile("C")

    await assertSyncError(ConfigSyncErrorCode.behindRemote) {
      _ = try await self.fixture.sync().transfer(.push, dryRun: false)
    }
    XCTAssertEqual(try remoteHead(), before)
    XCTAssertEqual(try ConfigSyncState.load(from: fixture.paths.state)?.lastRun?.errorCode, ConfigSyncErrorCode.behindRemote)
  }

  func testUnbornBranchTakesTheRemote() async throws {
    _ = try await fixture.sync(paths: mac2).setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    try await connectFirstMac()

    let pull = try await fixture.sync(paths: mac2).transfer(.pull, dryRun: false)

    XCTAssertEqual(pull.pull?.result, .fastForward)
    XCTAssertTrue(FileManager.default.fileExists(atPath: mac2.config.appending(path: "profiles/A/profile.json").path))
  }

  func testDeletedRemoteBranchIsNotCreatedAgain() async throws {
    try await connectFirstMac()
    try fixture.run(["update-ref", "-d", "refs/heads/main"], in: remote)
    try fixture.writeProfile("C")

    await assertSyncError(ConfigSyncErrorCode.remoteBranchMissing) {
      _ = try await self.fixture.sync().transfer(.sync, dryRun: false)
    }
    XCTAssertEqual(try fixture.remoteBranches(remote), [])
  }

  // MARK: - Dry run, abort, gate

  func testDryRunChangesNothing() async throws {
    try await connectFirstMac()
    try await connectSecondMacWithMerge()
    let config = mac2.config
    let index = try Data(contentsOf: config.appending(path: ".git/index"))
    let head = try fixture.output(["rev-parse", "HEAD"], in: config)
    let state = try Data(contentsOf: mac2.state)
    let before = try remoteHead()
    try fixture.writeProfile("D", in: config)

    for action in [SyncTransferAction.pull, .push, .sync] {
      _ = try? await fixture.sync(paths: mac2).transfer(action, dryRun: true)
    }

    XCTAssertEqual(try Data(contentsOf: config.appending(path: ".git/index")), index)
    XCTAssertEqual(try fixture.output(["rev-parse", "HEAD"], in: config), head)
    XCTAssertEqual(try Data(contentsOf: mac2.state), state)
    XCTAssertEqual(try remoteHead(), before)
  }

  func testAbortUndoesTheMerge() async throws {
    try await connectFirstMac()
    try await connectSecondMacWithMerge()
    let second = fixture.sync(paths: mac2)
    let head = try fixture.output(["rev-parse", "HEAD"], in: mac2.config)
    _ = try await conflict { _ = try await second.transfer(.sync, dryRun: false) }

    let preview = try await second.abort(dryRun: true)
    XCTAssertTrue(preview.aborted)
    XCTAssertTrue(preview.discardedPaths.contains("profiles/index.json"))
    let status = try await second.status()
    XCTAssertEqual(status.gitOperation, "merge")

    _ = try await second.abort(dryRun: false)
    XCTAssertEqual(try fixture.output(["rev-parse", "HEAD"], in: mac2.config), head)
    XCTAssertNil(try ConfigSyncState.load(from: mac2.state)?.pendingConflict)
    let again = try await second.abort(dryRun: false)
    XCTAssertFalse(again.aborted)
  }

  func testAcceptingADeletionIsAResolution() async throws {
    try await connectFirstMac()
    try await connectSecondMacWithMerge()
    let second = fixture.sync(paths: mac2)
    _ = try await conflict { _ = try await second.transfer(.pull, dryRun: false) }

    try fixture.run(["rm", "-q", "profiles/index.json"], in: mac2.config)
    let done = try await second.transfer(.pull, dryRun: false)

    XCTAssertEqual(done.pull?.result, .mergeCompleted)
  }

  // MARK: - Review round 1

  /// The second Mac as a clone of the first one, so the histories are related.
  private func cloneSecondMac() async throws -> ConfigSync {
    _ = try await fixture.sync(paths: mac2).setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    return fixture.sync(paths: mac2)
  }

  private func write(_ text: String, _ relative: String, in config: URL) throws {
    let url = config.appending(path: relative)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  func testIncomingPathsAreOnlyTheRemoteChanges() async throws {
    try await connectFirstMac()
    let second = try await cloneSecondMac()
    try fixture.writeProfile("B", in: mac2.config)
    _ = try await second.transfer(.pull, dryRun: false)
    try fixture.writeProfile("C")
    _ = try await fixture.sync().transfer(.sync, dryRun: false)

    let preview = try await second.transfer(.pull, dryRun: true)
    let pulled = try await second.transfer(.pull, dryRun: false)

    XCTAssertEqual(preview.pull?.incomingPaths, ["profiles/C/profile.json"])
    XCTAssertEqual(pulled.pull?.incomingPaths, ["profiles/C/profile.json"])
    XCTAssertEqual(pulled.pull?.result, .merged)
  }

  func testIgnoredLocalFileIsNotOverwritten() async throws {
    try await connectFirstMac()
    let second = try await cloneSecondMac()
    try Data("\nlocal.txt\n".utf8).write(to: mac2.config.appending(path: ".git/info/exclude"), options: .atomic)
    try write("only copy", "local.txt", in: mac2.config)
    try write("remote", "local.txt", in: fixture.paths.config)
    _ = try await fixture.sync().transfer(.sync, dryRun: false)

    // A fast-forward, then a divergent merge (a local profile on this Mac), each with a dry run.
    for divergent in [false, true] {
      if divergent { try fixture.writeProfile("D", in: mac2.config) }
      for dryRun in [true, false] {
        await assertSyncError(ConfigSyncErrorCode.ignoredFileInTheWay) {
          _ = try await second.transfer(.pull, dryRun: dryRun)
        }
      }
      XCTAssertEqual(try String(contentsOf: mac2.config.appending(path: "local.txt"), encoding: .utf8), "only copy")
    }
  }

  func testIgnoredLocalFileIsNotOverwrittenOnAnUnbornBranch() async throws {
    _ = try await fixture.sync(paths: mac2).setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    try Data("\nlocal.txt\n".utf8).write(to: mac2.config.appending(path: ".git/info/exclude"), options: .atomic)
    try write("only copy", "local.txt", in: mac2.config)
    try write("remote", "local.txt", in: fixture.paths.config)
    try await connectFirstMac()

    await assertSyncError(ConfigSyncErrorCode.ignoredFileInTheWay) {
      _ = try await self.fixture.sync(paths: self.mac2).transfer(.pull, dryRun: false)
    }
    XCTAssertEqual(try String(contentsOf: mac2.config.appending(path: "local.txt"), encoding: .utf8), "only copy")
  }

  func testFinderFilesInAFolderDoNotBlockItsRemoteFiles() async throws {
    try await connectFirstMac()
    let second = try await cloneSecondMac()
    try Data(".DS_Store\nlocal.txt\n".utf8).write(to: mac2.config.appending(path: ".git/info/exclude"), options: .atomic)
    try write("finder", "workflows/.DS_Store", in: mac2.config)
    try write("only copy", "workflows/local.txt", in: mac2.config)
    try write("name: demo\n", "workflows/demo.pwlworkflow/workflow.yaml", in: fixture.paths.config)
    _ = try await fixture.sync().transfer(.sync, dryRun: false)

    _ = try await second.transfer(.pull, dryRun: true)
    let pulled = try await second.transfer(.pull, dryRun: false)

    XCTAssertEqual(pulled.pull?.result, .fastForward)
    XCTAssertEqual(try String(contentsOf: mac2.config.appending(path: "workflows/local.txt"), encoding: .utf8), "only copy")
  }

  func testIgnoredFileWithAnotherCaseIsInTheWay() async throws {
    try await connectFirstMac()
    let second = try await cloneSecondMac()
    try Data("\nLocal.txt\n".utf8).write(to: mac2.config.appending(path: ".git/info/exclude"), options: .atomic)
    try write("only copy", "Local.txt", in: mac2.config)
    try write("remote", "local.txt", in: fixture.paths.config)
    _ = try await fixture.sync().transfer(.sync, dryRun: false)
    try fixture.writeProfile("D", in: mac2.config)
    let ignoresCase = try fixture.output(["config", "--bool", "core.ignorecase"], in: mac2.config) == ["true"]
    try XCTSkipUnless(ignoresCase, "The temporary volume is case-sensitive.")

    await assertSyncError(ConfigSyncErrorCode.ignoredFileInTheWay) { _ = try await second.transfer(.pull, dryRun: false) }
    XCTAssertEqual(try String(contentsOf: mac2.config.appending(path: "Local.txt"), encoding: .utf8), "only copy")
  }

  func testRecordOfTheSameRemoteTipWithANewLocalCommitDoesNotPublish() async throws {
    try await connectFirstMac()
    try await connectSecondMacWithMerge()
    let second = fixture.sync(paths: mac2)
    _ = try await conflict { _ = try await second.transfer(.sync, dryRun: false) }
    try fixture.run(["merge", "--abort"], in: mac2.config)
    try fixture.writeProfile("E", in: mac2.config)
    try fixture.run(["add", "-A"], in: mac2.config)
    try fixture.run(["commit", "-qm", "local fix"], in: mac2.config)
    _ = try? fixture.run(
      ["merge", "--allow-unrelated-histories", "refs/prowl-sync/remote/main"], in: mac2.config)
    let before = try remoteHead()

    let details = try await conflict { _ = try await second.transfer(.pull, dryRun: false) }
    XCTAssertTrue(details.continueCommand.hasSuffix("prowl sync pull"))
    XCTAssertEqual(try remoteHead(), before)
  }

  func testRecordOfAnotherMergeDoesNotPublish() async throws {
    try await connectFirstMac()
    try await connectSecondMacWithMerge()
    let second = fixture.sync(paths: mac2)
    _ = try await conflict { _ = try await second.transfer(.sync, dryRun: false) }
    // The user aborts with Git, and starts a different merge of a newer remote tip by hand.
    try fixture.run(["merge", "--abort"], in: mac2.config)
    try writeIndex(["A", "C"], in: fixture.paths.config)
    _ = try await fixture.sync().transfer(.sync, dryRun: false)
    try fixture.run(["fetch", "-q", "origin", "main"], in: mac2.config)
    _ = try? fixture.run(["merge", "--allow-unrelated-histories", "FETCH_HEAD"], in: mac2.config)
    let before = try remoteHead()

    let details = try await conflict { _ = try await second.transfer(.pull, dryRun: false) }
    XCTAssertTrue(details.continueCommand.hasSuffix("prowl sync pull"))
    let status = try await second.status()
    XCTAssertNil(status.pendingConflict)
    XCTAssertEqual(try remoteHead(), before)
  }

  func testStagedMarkersWithWindowsLineEndsAreRefused() async throws {
    try await connectFirstMac()
    try await connectSecondMacWithMerge()
    let second = fixture.sync(paths: mac2)
    _ = try await conflict { _ = try await second.transfer(.sync, dryRun: false) }
    try write("{\r\n<<<<<<< HEAD\r\n\"B\"\r\n=======\r\n\"A\"\r\n>>>>>>> remote\r\n}\r\n", "profiles/index.json", in: mac2.config)
    try fixture.run(["add", "profiles/index.json"], in: mac2.config)
    let before = try remoteHead()

    let details = try await conflict { _ = try await second.transfer(.sync, dryRun: false) }

    XCTAssertEqual(details.paths.map(\.kind), [.markersStaged])
    XCTAssertEqual(try remoteHead(), before)
  }

  func testFastForwardOnlyConfigDoesNotStopTheMerge() async throws {
    try await connectFirstMac()
    let second = try await cloneSecondMac()
    try fixture.writeProfile("B", in: mac2.config)
    _ = try await second.transfer(.pull, dryRun: false)
    try fixture.writeProfile("C")
    _ = try await fixture.sync().transfer(.sync, dryRun: false)
    let config = fixture.base.appending(path: "gitconfig-ff-only")
    try (try String(contentsOf: fixture.gitConfig, encoding: .utf8) + "[merge]\n\tff = only\n[rerere]\n\tenabled = true\n")
      .write(to: config, atomically: true, encoding: .utf8)

    let pulled = try await fixture.sync(paths: mac2, extraEnvironment: ["GIT_CONFIG_GLOBAL": config.path(percentEncoded: false)])
      .transfer(.pull, dryRun: false)

    XCTAssertEqual(pulled.pull?.result, .merged)
  }

  func testPredictedConflictPathsAreExact() async throws {
    try await connectFirstMac()
    let second = try await cloneSecondMac()
    let path = "workflows/部署.pwlworkflow/workflow.yaml"
    try write("name: base\n", path, in: fixture.paths.config)
    _ = try await fixture.sync().transfer(.sync, dryRun: false)
    _ = try await second.transfer(.pull, dryRun: false)
    try write("name: first\n", path, in: fixture.paths.config)
    _ = try await fixture.sync().transfer(.sync, dryRun: false)
    try write("name: second\n", path, in: mac2.config)

    let preview = try await second.transfer(.pull, dryRun: true)
    let details = try await conflict { _ = try await second.transfer(.pull, dryRun: false) }

    XCTAssertEqual(preview.pull?.predictedConflicts, [path])
    XCTAssertEqual(details.paths.map(\.path), [path])
  }

  func testNotConnectedStops() async throws {
    try fixture.writeProfile("A")
    await assertSyncError(ConfigSyncErrorCode.notConnected) {
      _ = try await self.fixture.sync().transfer(.sync, dryRun: false)
    }
  }
}
