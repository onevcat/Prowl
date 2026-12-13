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
