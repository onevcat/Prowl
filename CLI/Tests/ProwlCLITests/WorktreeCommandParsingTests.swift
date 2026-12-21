import Foundation
import ProwlCLIShared
import XCTest

@testable import prowl

final class WorktreeCommandParsingTests: XCTestCase {
  func testRootRoutesTheLeaf() throws {
    XCTAssertTrue(try ProwlCommand.parseAsRoot(["worktree", "create", "app"]) is WorktreeCreateCommand)
    XCTAssertTrue(
      try ProwlCommand.parseAsRoot([
        "worktree", "create", "/tmp/app", "--branch", "feature/x", "--base", "origin/main", "--fetch", "--json",
      ]) is WorktreeCreateCommand)
  }

  func testCreateNeedsARepository() {
    XCTAssertThrowsError(try WorktreeCreateCommand.parse([]))
    XCTAssertThrowsError(try WorktreeCreateCommand.parse(["--branch", "feature/x"]))
  }

  func testCreateWithoutOptionsLeavesTheNameTheBaseAndTheFetchToTheApp() throws {
    XCTAssertEqual(
      try WorktreeCreateCommand.parse(["app"]).makeInput(currentDirectory: "/elsewhere"),
      WorktreeCreateInput(repository: "app"))
  }

  func testCreateCarriesTheBranchTheBaseAndTheFetch() throws {
    let command = try WorktreeCreateCommand.parse([
      "app", "--branch", "feature/x", "--base", "origin/main", "--fetch",
    ])

    XCTAssertEqual(
      try command.makeInput(currentDirectory: "/elsewhere"),
      WorktreeCreateInput(repository: "app", branch: "feature/x", base: "origin/main", fetch: true))
  }

  /// As `create tab`: only the CLI knows the current directory, so it resolves `.` and `..`.
  /// Another relative spelling stays as typed, because it can be a branch name.
  func testOnlyDotPathsStartAtTheCurrentDirectory() throws {
    let cwd = "/Users/me/Projects/app"
    func repository(_ value: String) throws -> String {
      try WorktreeCreateCommand.parse([value]).makeInput(currentDirectory: cwd).repository
    }

    XCTAssertEqual(try repository("."), "/Users/me/Projects/app")
    XCTAssertEqual(try repository(".."), "/Users/me/Projects")
    XCTAssertEqual(try repository("./wt/"), "/Users/me/Projects/app/wt")
    XCTAssertEqual(try repository("../other"), "/Users/me/Projects/other")
    XCTAssertEqual(try repository("feature/x"), "feature/x")
    XCTAssertEqual(try repository("/Users/me/Projects/app/"), "/Users/me/Projects/app/")
    XCTAssertEqual(try repository("mini:/srv/app"), "mini:/srv/app")
  }

  func testEmptyValuesFailBeforeTransport() throws {
    for arguments in [["  "], ["app", "--branch", " "], ["app", "--base", ""]] {
      let command = try WorktreeCreateCommand.parse(arguments)
      XCTAssertThrowsError(try command.makeInput(currentDirectory: "/tmp")) { error in
        XCTAssertEqual((error as? ExitError)?.code, CLIErrorCode.invalidArgument, "\(arguments)")
      }
    }
  }

  func testABaseThatLooksLikeAnOptionNeedsTheEqualsForm() throws {
    XCTAssertThrowsError(try WorktreeCreateCommand.parse(["app", "--base", "--detach"]))
    XCTAssertEqual(
      try WorktreeCreateCommand.parse(["app", "--base=--detach"]).makeInput(currentDirectory: "/tmp").base,
      "--detach")
  }

  func testWireFormOmitsAbsentFields() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

    let minimal = CommandEnvelope(output: .json, command: .worktreeCreate(WorktreeCreateInput(repository: "app")))
    XCTAssertEqual(
      String(data: try encoder.encode(minimal), encoding: .utf8),
      #"{"command":{"worktreeCreate":{"_0":{"repository":"app"}}},"output":"json"}"#
    )
    let full = CommandEnvelope(
      output: .text,
      command: .worktreeCreate(
        WorktreeCreateInput(repository: "/Users/me/app", branch: "feature/x", base: "origin/main", fetch: true)))
    XCTAssertEqual(
      String(data: try encoder.encode(full), encoding: .utf8),
      #"{"command":{"worktreeCreate":{"_0":{"base":"origin/main","branch":"feature/x","fetch":true,"repository":"/Users/me/app"}}},"output":"text"}"#
    )
    XCTAssertEqual(minimal.command.name, "worktree.create")

    // A request without `fetch` leaves the fetch to the setting of the Mac.
    let decoded = try JSONDecoder().decode(WorktreeCreateInput.self, from: Data(#"{"repository":"app"}"#.utf8))
    XCTAssertEqual(decoded, WorktreeCreateInput(repository: "app"))
  }
}
