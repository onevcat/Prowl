import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

final class ProfilesSchemaTests: XCTestCase {
  private let profile = ProfilesCommandProfile(
    id: UUID().uuidString,
    name: "Reviewer",
    enabled: true,
    runtime: "claude",
    availability: ProfilesCommandAvailability(status: .available),
    model: "opus",
    revision: "cmV2",
    executionMode: "standard",
    effectiveExecutionMode: .followsExtraArguments,
    hasAdvanced: true,
    description: "Reviews a change.\nNot for new code."
  )

  func testSchemaAcceptsTheEncodedPayloadsOfEveryProfilesCommand() throws {
    try assertValid(command: "profiles", ProfilesCommandPayload(count: 1, profiles: [profile]))
    try assertValid(
      command: "profiles.runtimes",
      ProfilesRuntimesCommandPayload(
        count: 2,
        runtimes: [
          ProfilesCommandRuntime(
            runtime: "claude",
            name: "Claude Code",
            availability: ProfilesCommandAvailability(status: .available),
            supportsModel: true,
            supportsReasoningEffort: true,
            executionModes: ["standard", "unrestricted"],
            models: [ProfilesCommandModel(id: "opus", reasoningEfforts: ["low", "high"]), ProfilesCommandModel(id: "x")],
            reasoningEfforts: ["low", "medium", "high"]
          ),
          ProfilesCommandRuntime(
            runtime: "pi",
            name: "Pi",
            availability: ProfilesCommandAvailability(status: .unavailable, reason: "Pi is not on your shell's PATH"),
            supportsModel: false,
            supportsReasoningEffort: false,
            executionModes: [],
            models: [],
            reasoningEfforts: []
          ),
        ]
      )
    )
    try assertValid(command: "profiles.add", ProfilesWriteCommandPayload(profile: profile, created: true))
    try assertValid(command: "profiles.update", ProfilesWriteCommandPayload(profile: profile))
  }

  func testSchemaAcceptsTheErrorsOfTheWrites() throws {
    let details = try RawJSON(
      encoding: ProfilesUnrestrictedDetails(effectiveExecutionMode: .unrestricted, cause: .extraArguments))
    for command in ["profiles.add", "profiles.update"] {
      for error in [
        CommandError(code: CLIErrorCode.profileConflict, message: "Changed."),
        CommandError(code: CLIErrorCode.unrestrictedNeedsConfirmation, message: "Confirm.", details: details),
      ] {
        let response = CommandResponse(
          ok: false, command: command, schemaVersion: "prowl.cli.\(command).v1", error: error)
        try assertValidity(try encoded(response), expected: true)
      }
    }
  }

  func testSchemaRejectsUnknownFieldsAndValues() throws {
    let id = UUID().uuidString
    let base = #""id":"\#(id)","name":"R","enabled":true,"runtime":"claude","availability":{"status":"available"}"#
    let invalid = [
      // `created` is required for `profiles.add`.
      #"{"ok":true,"command":"profiles.add","schema_version":"prowl.cli.profiles.add.v1","data":{"profile":{\#(base)}}}"#,
      #"{"ok":true,"command":"profiles.update","schema_version":"prowl.cli.profiles.update.v1","data":{"profile":{\#(base),"effective_execution_mode":"yolo"}}}"#,
      #"{"ok":true,"command":"profiles.update","schema_version":"prowl.cli.profiles.update.v1","data":{"profile":{\#(base),"environment":{}}}}"#,
      #"{"ok":true,"command":"profiles.runtimes","schema_version":"prowl.cli.profiles.runtimes.v1","data":{"count":1,"runtimes":[{"runtime":"claude"}]}}"#,
      #"{"ok":true,"command":"profiles.update","schema_version":"prowl.cli.profiles.add.v1","data":{"profile":{\#(base)}}}"#,
    ]
    for instance in invalid {
      try assertValidity(instance, expected: false)
    }
  }

  private func assertValid(command: String, _ payload: some Encodable) throws {
    let response = try CommandResponse(
      ok: true, command: command, schemaVersion: "prowl.cli.\(command).v1", data: RawJSON(encoding: payload))
    try assertValidity(try encoded(response), expected: true)
  }

  private func encoded(_ response: CommandResponse) throws -> String {
    try XCTUnwrap(String(data: JSONEncoder().encode(response), encoding: .utf8))
  }

  private func assertValidity(_ instance: String, expected: Bool) throws {
    let schemaText = try XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8))
    let result = try Schema(instance: schemaText).validate(instance: instance)
    XCTAssertEqual(result.isValid, expected, "Schema errors for \(instance): \(result.errors ?? [])")
  }
}
