import ProwlCLIShared
import XCTest

@testable import prowl

final class ProfilesCommandParsingTests: XCTestCase {
  func testListParsesAsTheProfilesLeaf() throws {
    _ = try ProfilesListCommand.parse(["--json"])
  }

  func testRootRoutesProfilesListToTheListLeaf() throws {
    let command = try ProwlCommand.parseAsRoot(["profiles", "list"])

    XCTAssertTrue(command is ProfilesListCommand)
  }

  func testRootRoutesTheSetupLeaves() throws {
    XCTAssertTrue(try ProwlCommand.parseAsRoot(["profiles", "runtimes", "--json"]) is ProfilesRuntimesCommand)
    XCTAssertTrue(
      try ProwlCommand.parseAsRoot(["profiles", "add", "--runtime", "claude", "--name", "Reviewer"])
        is ProfilesAddCommand)
    XCTAssertTrue(
      try ProwlCommand.parseAsRoot([
        "profiles", "update", UUID().uuidString, "--base-revision", "rev", "--model", "opus",
      ]) is ProfilesUpdateCommand)
  }

  func testAddFromFieldsMakesAnIDAndCarriesTheFields() throws {
    let newID = UUID()
    let command = try ProfilesAddCommand.parse([
      "--runtime", "claude", "--name", "Reviewer", "--model", "opus", "--reasoning-effort", "high",
      "--execution-mode", "unrestricted", "--confirm-unrestricted",
    ])

    let input = try command.makeInput(newID: { newID })

    XCTAssertEqual(
      input,
      ProfilesAddInput(
        id: newID.uuidString, name: "Reviewer", runtime: "claude", model: "opus", reasoningEffort: "high",
        executionMode: "unrestricted", confirmUnrestricted: true))
  }

  func testAddAsADuplicateNeedsTheSourceRevision() throws {
    let source = UUID().uuidString
    let id = UUID().uuidString
    let command = try ProfilesAddCommand.parse(["--duplicate-of", source, "--source-revision", "rev", "--id", id])

    XCTAssertEqual(
      try command.makeInput(),
      ProfilesAddInput(id: id, duplicateOf: source, sourceRevision: "rev"))
    assertInvalidArgument(try ProfilesAddCommand.parse(["--duplicate-of", source]).makeInput())
  }

  func testAddRefusesIncompleteFieldsAndABadID() throws {
    assertInvalidArgument(try ProfilesAddCommand.parse(["--runtime", "claude"]).makeInput())
    assertInvalidArgument(try ProfilesAddCommand.parse(["--name", "Reviewer"]).makeInput())
    assertInvalidArgument(
      try ProfilesAddCommand.parse(["--runtime", "claude", "--name", "R", "--source-revision", "rev"]).makeInput())
    assertInvalidArgument(
      try ProfilesAddCommand.parse(["--runtime", "claude", "--name", "R", "--id", "not-a-uuid"]).makeInput())
  }

  func testUpdateCarriesOnlyTheGivenFieldsAndAnEmptyValueClears() throws {
    let id = UUID().uuidString
    let command = try ProfilesUpdateCommand.parse([id, "--base-revision", "rev", "--model", ""])

    XCTAssertEqual(try command.makeInput(), ProfilesUpdateInput(id: id, baseRevision: "rev", model: ""))
  }

  func testUpdateNeedsAUUIDAndAFieldAndARevision() throws {
    let id = UUID().uuidString
    assertInvalidArgument(
      try ProfilesUpdateCommand.parse(["Reviewer", "--base-revision", "rev", "--model", "opus"]).makeInput())
    assertInvalidArgument(try ProfilesUpdateCommand.parse([id, "--base-revision", "rev"]).makeInput())
    XCTAssertThrowsError(try ProfilesUpdateCommand.parse([id, "--model", "opus"]))
  }

  func testFolderTrustIsAFieldOfBothWrites() throws {
    let id = UUID().uuidString
    let update = try ProfilesUpdateCommand.parse([id, "--base-revision", "rev", "--trust-project-folders", "true"])
    XCTAssertEqual(
      try update.makeInput(), ProfilesUpdateInput(id: id, baseRevision: "rev", trustProjectFolders: true))

    let newID = UUID()
    let add = try ProfilesAddCommand.parse([
      "--runtime", "pi", "--name", "Pi", "--trust-project-folders", "false",
    ])
    XCTAssertEqual(
      try add.makeInput(newID: { newID }),
      ProfilesAddInput(id: newID.uuidString, name: "Pi", runtime: "pi", trustProjectFolders: false))
    XCTAssertThrowsError(
      try ProfilesUpdateCommand.parse([id, "--base-revision", "rev", "--trust-project-folders", "yes"]))

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    XCTAssertEqual(
      String(data: try encoder.encode(try update.makeInput()), encoding: .utf8),
      #"{"base_revision":"rev","confirm_unrestricted":false,"id":"\#(id)","trust_project_folders":true}"#
    )
  }

  func testWireFormUsesSnakeCaseAndOmitsAbsentFields() throws {
    let id = UUID().uuidString
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let update = CommandEnvelope(
      output: .json,
      command: .profilesUpdate(ProfilesUpdateInput(id: id, baseRevision: "rev", reasoningEffort: "high")))

    XCTAssertEqual(
      String(data: try encoder.encode(update), encoding: .utf8),
      #"{"command":{"profilesUpdate":{"_0":{"base_revision":"rev","confirm_unrestricted":false,"id":"\#(id)","reasoning_effort":"high"}}},"output":"json"}"#
    )
    XCTAssertEqual(update.command.name, "profiles.update")
    XCTAssertEqual(Command.profilesAdd(ProfilesAddInput(id: id)).name, "profiles.add")
    XCTAssertEqual(Command.profilesRuntimes(ProfilesRuntimesInput()).name, "profiles.runtimes")

    // A request without `confirm_unrestricted` reads as not confirmed.
    let decoded = try JSONDecoder().decode(
      ProfilesAddInput.self,
      from: Data(#"{"id":"\#(id)","duplicate_of":"\#(id)","source_revision":"rev"}"#.utf8))
    XCTAssertEqual(decoded, ProfilesAddInput(id: id, duplicateOf: id, sourceRevision: "rev"))
  }

  private func assertInvalidArgument(
    _ expression: @autoclosure () throws -> some Any,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    XCTAssertThrowsError(try expression(), file: file, line: line) { error in
      XCTAssertEqual((error as? ExitError)?.code, CLIErrorCode.invalidArgument, file: file, line: line)
    }
  }
}
