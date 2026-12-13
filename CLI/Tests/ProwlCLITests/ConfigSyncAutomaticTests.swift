import Foundation
import ProwlCLIShared
import XCTest

/// Automatic sync of the app (docs-ai 102 S5) with real Git, two data roots and a local bare remote.
final class ConfigSyncAutomaticTests: XCTestCase {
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

  private func appSetup(
    _ paths: ConfigSyncPaths? = nil, choice: GitSyncSetupRequest.Choice? = nil
  ) async throws {
    _ = try await fixture.sync(paths: paths).setupGit(
      GitSyncSetupRequest(remote: .url(remote.path), choice: choice, enablesAutomaticSync: true))
  }

  private func state(_ paths: ConfigSyncPaths? = nil) throws -> ConfigSyncAutoSync? {
    try ConfigSyncState.load(from: (paths ?? fixture.paths).state)?.autoSync
  }

  private func writeIndex(_ order: [String], in config: URL) throws {
    let folder = config.appending(path: "profiles", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let text = "{\"did_seed\":true,\"order\":[\(order.map { "\"\($0)\"" }.joined(separator: ","))]}\n"
    try text.write(to: folder.appending(path: "index.json"), atomically: true, encoding: .utf8)
  }

  /// The first Mac has `A` in the repository; the second has `B` and connects with Merge Both, so
  /// its first sync stops with a conflict in `profiles/index.json`.
  private func secondMacWithAConflictToCome() async throws {
    try fixture.writeProfile("A")
    try writeIndex(["A"], in: fixture.paths.config)
    try await appSetup()
    _ = try await fixture.sync().automaticSync()
    try fixture.writeProfile("B", in: mac2.config)
    try writeIndex(["B"], in: mac2.config)
    try await appSetup(mac2, choice: .merge)
  }

  // MARK: - The setting

  func testTheAppTurnsItOnForTheOriginAndTheCLITurnsItOff() async throws {
    try fixture.writeProfile("A")
    try await appSetup()
    XCTAssertEqual(try state()?.enabled, true)
    XCTAssertEqual(try state()?.destination, remote.path)

    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    XCTAssertEqual(try state()?.enabled, false)
    let outcome = try await fixture.sync().automaticSync()
    XCTAssertEqual(outcome, .skipped(.disabled))
    XCTAssertEqual(try fixture.remoteBranches(remote), [], "A CLI connection must not sync by itself")
  }

  func testACLIRunKeepsTheSetting() async throws {
    try fixture.writeProfile("A")
    try await appSetup()
    _ = try await fixture.sync().transfer(.push, dryRun: false)
    XCTAssertEqual(try state()?.enabled, true)
    XCTAssertEqual(try state()?.destination, remote.path)
  }

  // MARK: - Runs

  func testAutomaticSyncSendsAndBringsIn() async throws {
    try fixture.writeProfile("A")
    try await appSetup()
    guard case .synced = try await fixture.sync().automaticSync() else { return XCTFail("Expected a sync") }
    try await appSetup(mac2)
    _ = try await fixture.sync(paths: mac2).automaticSync()

    try fixture.writeProfile("C")
    _ = try await fixture.sync().automaticSync()
    guard case .synced(let payload) = try await fixture.sync(paths: mac2).automaticSync() else {
      return XCTFail("Expected a sync")
    }
    XCTAssertEqual(payload.pull?.result, .fastForward)
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: mac2.config.appending(path: "profiles/C").path(percentEncoded: false)))
  }

  func testAnOriginThatPointsElsewherePausesAndSendsNothing() async throws {
    try fixture.writeProfile("A")
    try await appSetup()
    let other = try fixture.bareRemote("other")
    _ = try fixture.run(["remote", "set-url", "origin", other.path], in: fixture.paths.config)

    let outcome = try await fixture.sync().automaticSync()
    guard case .paused(let code, _, let notify) = outcome else { return XCTFail("Expected a pause, got \(outcome)") }
    XCTAssertEqual(code, ConfigSyncErrorCode.originChanged)
    XCTAssertTrue(notify)
    XCTAssertEqual(try fixture.remoteBranches(other), [])
    do {
      let checked = try await fixture.sync().automaticSync()
      XCTAssertEqual(checked, .skipped(.paused))
    }

    // Resume is the consent to the new address.
    try await fixture.sync().resumeAutomaticSync()
    XCTAssertEqual(try state()?.destination, other.path)
    guard case .synced = try await fixture.sync().automaticSync() else { return XCTFail("Expected a sync") }
    XCTAssertEqual(try fixture.remoteBranches(other), ["main"])
  }

  func testAStagedMergeIsNotFinished() async throws {
    try await secondMacWithAConflictToCome()
    let second = fixture.sync(paths: mac2)
    do {
      _ = try await second.transfer(.sync, dryRun: false)
      XCTFail("Expected a conflict")
    } catch {}
    try writeIndex(["A", "B"], in: mac2.config)
    _ = try fixture.run(["add", "-A"], in: mac2.config)

    do {
      let checked = try await second.automaticSync()
      XCTAssertEqual(checked, .skipped(.gitWork))
    }
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: mac2.config.appending(path: ".git/MERGE_HEAD").path(percentEncoded: false)))
  }

  // MARK: - Pause and episode

  func testAConflictPausesWithOneNotificationUntilASync() async throws {
    try await secondMacWithAConflictToCome()
    let second = fixture.sync(paths: mac2)

    let first = try await second.automaticSync()
    XCTAssertEqual(first, .paused(code: ConfigSyncErrorCode.mergeConflict, message: messageOf(first), notify: true))

    // Undo says so in the pause; Resume ends it, and the same conflict does not notify again.
    _ = try await second.abort(dryRun: false)
    XCTAssertEqual(try state(mac2)?.pause?.code, ConfigSyncErrorCode.pullUndone)
    XCTAssertEqual(try state(mac2)?.episode?.notified, true)
    try await second.resumeAutomaticSync()
    let again = try await second.automaticSync()
    guard case .paused(_, _, let notify) = again else { return XCTFail("Expected a pause, got \(again)") }
    XCTAssertFalse(notify)

    // A successful sync from the page or the CLI ends the episode.
    try writeIndex(["A", "B"], in: mac2.config)
    _ = try fixture.run(["add", "-A"], in: mac2.config)
    _ = try await second.transfer(.sync, dryRun: false)
    XCTAssertNil(try state(mac2)?.pause)
    XCTAssertNil(try state(mac2)?.episode)
  }

  func testUndoOfAManualConflictPausesWithoutANotification() async throws {
    try await secondMacWithAConflictToCome()
    let second = fixture.sync(paths: mac2)
    do {
      _ = try await second.transfer(.sync, dryRun: false)
      XCTFail("Expected a conflict")
    } catch {}
    _ = try await second.abort(dryRun: false)

    XCTAssertEqual(try state(mac2)?.pause?.code, ConfigSyncErrorCode.pullUndone)
    XCTAssertNil(try state(mac2)?.episode, "Only an automatic run notifies")
    do {
      let checked = try await second.automaticSync()
      XCTAssertEqual(checked, .skipped(.paused))
    }
  }

  func testResumeChecksTheFolderUnderTheLock() async throws {
    try await secondMacWithAConflictToCome()
    let second = fixture.sync(paths: mac2)
    _ = try await second.automaticSync()
    do {
      try await second.resumeAutomaticSync()
      XCTFail("Expected a refusal during the merge")
    } catch let error as ConfigSyncError {
      XCTAssertEqual(error.code, ConfigSyncErrorCode.gitOperationInProgress)
    }
    XCTAssertNotNil(try state(mac2)?.pause)
    // The merge ends with Git only (no sync.json write): Resume works.
    _ = try fixture.run(["merge", "--abort"], in: mac2.config)
    try await second.resumeAutomaticSync()
    XCTAssertNil(try state(mac2)?.pause)
  }

  func testAnAbortWithNoMergeDoesNotPause() async throws {
    try fixture.writeProfile("A")
    try await appSetup()
    _ = try await fixture.sync().automaticSync()
    _ = try await fixture.sync().abort(dryRun: false)
    XCTAssertNil(try state()?.pause)
  }

  func testATransientFailureRetriesAndPausesAfterADay() async throws {
    try fixture.writeProfile("A")
    try await appSetup()
    try FileManager.default.moveItem(at: remote, to: remote.appendingPathExtension("away"))
    let start = Date()

    let first = try await fixture.sync().automaticSync(now: { start })
    guard case .retry = first else { return XCTFail("Expected a retry, got \(first)") }
    let later = try await fixture.sync().automaticSync(now: { start.addingTimeInterval(23 * 3600) })
    guard case .retry = later else { return XCTFail("Expected a retry, got \(later)") }
    let dayLater = try await fixture.sync().automaticSync(now: { start.addingTimeInterval(25 * 3600) })
    guard case .paused(_, _, let notify) = dayLater else { return XCTFail("Expected a pause, got \(dayLater)") }
    XCTAssertTrue(notify)
  }

  func testTurningItOffEndsThePauseAndTheEpisode() async throws {
    try fixture.writeProfile("A")
    try await appSetup()
    _ = try fixture.sync().pauseAutomaticSync(code: ConfigSyncErrorCode.autoSyncLoop, message: "Loop.")
    try await fixture.sync().setAutomaticSync(false)
    XCTAssertEqual(try state(), ConfigSyncAutoSync(enabled: false))
  }

  // MARK: - Local check

  func testLocalCheck() async throws {
    try await appSetup()
    let sync = fixture.sync()
    // A clean folder without a commit has nothing to send.
    do {
      let checked = await sync.localCheck()
      XCTAssertEqual(checked, .nothing)
    }
    try fixture.writeProfile("A")
    do {
      let checked = await sync.localCheck()
      XCTAssertEqual(checked, .edited)
    }
    _ = try fixture.run(["add", "-A"], in: fixture.paths.config)
    _ = try fixture.run(["commit", "-qm", "by hand"], in: fixture.paths.config)
    // A commit without a cache ref: only a run can tell.
    do {
      let checked = await sync.localCheck()
      XCTAssertEqual(checked, .unknown)
    }
    _ = try await sync.automaticSync()
    do {
      let checked = await sync.localCheck()
      XCTAssertEqual(checked, .nothing)
    }
    // A commit after the sync (by hand, or the merge of a manual pull): clean, but ahead.
    try fixture.writeProfile("B")
    _ = try fixture.run(["add", "-A"], in: fixture.paths.config)
    _ = try fixture.run(["commit", "-qm", "by hand"], in: fixture.paths.config)
    do {
      let checked = await sync.localCheck()
      XCTAssertEqual(checked, .committed)
    }
  }

  private func messageOf(_ outcome: AutomaticSyncOutcome) -> String {
    if case .paused(_, let message, _) = outcome { return message }
    return ""
  }
}
