import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

/// The `prowl.cli.sync.v1` schema against payloads that real operations produce.
final class SyncSchemaTests: XCTestCase {
  func testRealPayloadsMatchTheSchema() async throws {
    let fixture = try SyncFixture()
    defer { fixture.remove() }
    let sync = fixture.sync()
    let remote = try fixture.bareRemote("schema")

    var payloads: [SyncCommandPayload] = [.status(try await sync.status())]
    try fixture.writeProfile("A")
    try FileManager.default.createSymbolicLink(
      at: fixture.paths.config.appending(path: "workflows"), withDestinationURL: fixture.base)
    payloads.append(.setup(try await sync.setupGit(GitSyncSetupRequest(remote: .url(remote.path), dryRun: true))))
    payloads.append(.setup(try await sync.setupGit(GitSyncSetupRequest(remote: .url(remote.path)))))
    var state = try XCTUnwrap(ConfigSyncState.load(from: fixture.paths.state))
    state.lastRun = SyncLastRun(action: "sync", finishedAt: Date(), result: "failed", errorCode: "AUTH_FAILED")
    try state.save(to: fixture.paths.state)
    payloads.append(.status(try await sync.status()))
    payloads.append(.disconnect(try sync.disconnect(dryRun: true)))

    for payload in payloads {
      let response = CommandResponse(
        ok: true, command: "sync", schemaVersion: SyncCommandPayload.schemaVersion, data: try RawJSON(encoding: payload))
      try assertValidity(response, expected: true)
      XCTAssertEqual(try JSONDecoder().decode(SyncCommandPayload.self, from: JSONEncoder().encode(payload)), payload)
    }
    let error = CommandResponse(
      ok: false, command: "sync", schemaVersion: SyncCommandPayload.schemaVersion,
      error: CommandError(code: ConfigSyncErrorCode.choiceRequired, message: "Choose."))
    try assertValidity(error, expected: true)
  }

  func testTransferAbortAndConflictMatchTheSchema() async throws {
    let fixture = try SyncFixture()
    defer { fixture.remove() }
    let remote = try fixture.bareRemote("schema")
    try fixture.writeProfile("A")
    _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    var payloads: [SyncCommandPayload] = [
      .sync(try await fixture.sync().transfer(.sync, dryRun: true)),
      .sync(try await fixture.sync().transfer(.sync, dryRun: false)),
    ]
    let mac2 = fixture.otherMac()
    try fixture.writeProfile("A", in: mac2.config)
    try "{\"name\":\"other\"}\n".write(
      to: mac2.config.appending(path: "profiles/A/profile.json"), atomically: true, encoding: .utf8)
    let second = fixture.sync(paths: mac2)
    _ = try await second.setupGit(GitSyncSetupRequest(remote: .url(remote.path), choice: .merge))
    payloads.append(.pull(try await second.transfer(.pull, dryRun: true)))
    payloads.append(.push(try await fixture.sync().transfer(.push, dryRun: false)))

    var conflict: ConfigSyncError?
    do { _ = try await second.transfer(.pull, dryRun: false) } catch let error as ConfigSyncError { conflict = error }
    let error = try XCTUnwrap(conflict)
    XCTAssertEqual(error.code, ConfigSyncErrorCode.mergeConflict)
    payloads.append(.abort(try await second.abort(dryRun: true)))

    for payload in payloads {
      let response = CommandResponse(
        ok: true, command: "sync", schemaVersion: SyncCommandPayload.schemaVersion, data: try RawJSON(encoding: payload))
      try assertValidity(response, expected: true)
      XCTAssertEqual(try JSONDecoder().decode(SyncCommandPayload.self, from: JSONEncoder().encode(payload)), payload)
    }
    let envelope = CommandResponse(
      ok: false, command: "sync", schemaVersion: SyncCommandPayload.schemaVersion,
      error: CommandError(code: error.code, message: error.message, details: try error.conflict.map(RawJSON.init(encoding:))))
    try assertValidity(envelope, expected: true)
    let withoutDetails = CommandResponse(
      ok: false, command: "sync", schemaVersion: SyncCommandPayload.schemaVersion,
      error: CommandError(code: error.code, message: error.message))
    try assertValidity(withoutDetails, expected: false)
  }

  func testFindingsMatchTheSchema() async throws {
    let fixture = try SyncFixture()
    defer { fixture.remove() }
    let remote = try fixture.bareRemote("schema")
    try fixture.writeProfile("A")
    let token = "ghp_" + String(repeating: "s", count: 36)
    try Data("{\"command\":\"\(token) /Users/me/x\"}\n".utf8).write(to: fixture.paths.config.appending(path: "commands.json"))

    let preview = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path), dryRun: true))
    try assertValidity(
      CommandResponse(
        ok: true, command: "sync", schemaVersion: SyncCommandPayload.schemaVersion,
        data: try RawJSON(encoding: SyncCommandPayload.setup(preview))),
      expected: true)
    var blocked: ConfigSyncError?
    do {
      _ = try await fixture.sync().setupGit(GitSyncSetupRequest(remote: .url(remote.path)))
    } catch let error as ConfigSyncError { blocked = error }
    let error = try XCTUnwrap(blocked)
    try assertValidity(
      CommandResponse(
        ok: false, command: "sync", schemaVersion: SyncCommandPayload.schemaVersion,
        error: CommandError(code: error.code, message: error.message, details: try error.findings.map(RawJSON.init(encoding:)))),
      expected: true)
  }

  func testSchemaRejectsUnknownFields() throws {
    let instance =
      #"{"ok":true,"command":"sync","schema_version":"prowl.cli.sync.v1","data":{"action":"disconnect","dry_run":false,"config_path":"/x","removed":true,"extra":1}}"#
    let schemaText = try XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8))
    XCTAssertFalse(try Schema(instance: schemaText).validate(instance: instance).isValid)
  }

  private func assertValidity(_ response: CommandResponse, expected: Bool) throws {
    let instance = try XCTUnwrap(String(data: JSONEncoder().encode(response), encoding: .utf8))
    let schemaText = try XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8))
    let result = try Schema(instance: schemaText).validate(instance: instance)
    XCTAssertEqual(result.isValid, expected, "Schema errors for \(instance): \(result.errors ?? [])")
  }
}
