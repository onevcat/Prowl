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

  // MARK: - archive

  func testRootRoutesTheArchiveLeaf() throws {
    XCTAssertTrue(try ProwlCommand.parseAsRoot(["worktree", "archive", "feature/x"]) is WorktreeArchiveCommand)
    XCTAssertTrue(
      try ProwlCommand.parseAsRoot(["worktree", "archive", "/tmp/wt", "--force", "--json"]) is WorktreeArchiveCommand)
  }

  func testArchiveNeedsAWorktree() throws {
    XCTAssertThrowsError(try WorktreeArchiveCommand.parse([]))
    XCTAssertThrowsError(try WorktreeArchiveCommand.parse(["--force"]))
    XCTAssertThrowsError(try WorktreeArchiveCommand.parse(["  "]).makeInput(currentDirectory: "/tmp")) { error in
      XCTAssertEqual((error as? ExitError)?.code, CLIErrorCode.invalidArgument)
    }
  }

  func testArchiveCarriesTheWorktreeAndTheForce() throws {
    XCTAssertEqual(
      try WorktreeArchiveCommand.parse(["feature/x"]).makeInput(currentDirectory: "/elsewhere"),
      WorktreeArchiveInput(worktree: "feature/x"))
    XCTAssertEqual(
      try WorktreeArchiveCommand.parse(["feature/x", "--force"]).makeInput(currentDirectory: "/elsewhere"),
      WorktreeArchiveInput(worktree: "feature/x", force: true))
  }

  /// The rule of `worktree create`: only `.` and `..` start at the current directory.
  func testArchiveResolvesOnlyDotPaths() throws {
    let cwd = "/Users/me/Projects/app-worktrees/topic"
    func worktree(_ value: String) throws -> String {
      try WorktreeArchiveCommand.parse([value]).makeInput(currentDirectory: cwd).worktree
    }

    XCTAssertEqual(try worktree("."), "/Users/me/Projects/app-worktrees/topic")
    XCTAssertEqual(try worktree("../other/"), "/Users/me/Projects/app-worktrees/other")
    XCTAssertEqual(try worktree("feature/x"), "feature/x")
    XCTAssertEqual(try worktree("mini:/srv/wt"), "mini:/srv/wt")
  }

  func testArchiveWireFormOmitsTheForceWhenFalse() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

    let plain = CommandEnvelope(output: .json, command: .worktreeArchive(WorktreeArchiveInput(worktree: "topic")))
    XCTAssertEqual(
      String(data: try encoder.encode(plain), encoding: .utf8),
      #"{"command":{"worktreeArchive":{"_0":{"worktree":"topic"}}},"output":"json"}"#
    )
    let forced = CommandEnvelope(
      output: .text, command: .worktreeArchive(WorktreeArchiveInput(worktree: "/Users/me/wt", force: true)))
    XCTAssertEqual(
      String(data: try encoder.encode(forced), encoding: .utf8),
      #"{"command":{"worktreeArchive":{"_0":{"force":true,"worktree":"/Users/me/wt"}}},"output":"text"}"#
    )
    XCTAssertEqual(plain.command.name, "worktree.archive")
    XCTAssertEqual(
      try JSONDecoder().decode(WorktreeArchiveInput.self, from: Data(#"{"worktree":"topic"}"#.utf8)),
      WorktreeArchiveInput(worktree: "topic"))
  }

  // MARK: - list

  func testRootRoutesTheListLeaf() throws {
    XCTAssertTrue(try ProwlCommand.parseAsRoot(["worktree", "list"]) is WorktreeListCommand)
    XCTAssertTrue(
      try ProwlCommand.parseAsRoot(["worktree", "list", "app", "--include-archived", "--json"]) is WorktreeListCommand)
  }

  func testListWithoutARepositoryListsEachRepository() throws {
    XCTAssertEqual(try WorktreeListCommand.parse([]).makeInput(currentDirectory: "/elsewhere"), WorktreeListInput())
    XCTAssertEqual(
      try WorktreeListCommand.parse(["--include-archived"]).makeInput(currentDirectory: "/elsewhere"),
      WorktreeListInput(includeArchived: true))
  }

  func testListCarriesTheRepositoryAndTheArchivedFlag() throws {
    XCTAssertEqual(
      try WorktreeListCommand.parse(["app"]).makeInput(currentDirectory: "/elsewhere"),
      WorktreeListInput(repository: "app"))
    XCTAssertEqual(
      try WorktreeListCommand.parse(["mini:/srv/app", "--include-archived"]).makeInput(currentDirectory: "/elsewhere"),
      WorktreeListInput(repository: "mini:/srv/app", includeArchived: true))
  }

  /// The rule of `worktree create`: only `.` and `..` start at the current directory.
  func testListResolvesOnlyDotPaths() throws {
    let cwd = "/Users/me/Projects/app"
    func repository(_ value: String) throws -> String? {
      try WorktreeListCommand.parse([value]).makeInput(currentDirectory: cwd).repository
    }

    XCTAssertEqual(try repository("."), "/Users/me/Projects/app")
    XCTAssertEqual(try repository(".."), "/Users/me/Projects")
    XCTAssertEqual(try repository("./wt/"), "/Users/me/Projects/app/wt")
    XCTAssertEqual(try repository("../other"), "/Users/me/Projects/other")
    XCTAssertEqual(try repository("feature/x"), "feature/x")
    XCTAssertEqual(try repository("mini:/srv/app"), "mini:/srv/app")
  }

  func testListRefusesABlankRepositoryBeforeTransport() throws {
    for value in ["", "  "] {
      XCTAssertThrowsError(try WorktreeListCommand.parse([value]).makeInput(currentDirectory: "/tmp")) { error in
        XCTAssertEqual((error as? ExitError)?.code, CLIErrorCode.invalidArgument, "'\(value)'")
      }
    }
  }

  func testListWireFormOmitsAbsentFields() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

    let plain = CommandEnvelope(output: .json, command: .worktreeList(WorktreeListInput()))
    XCTAssertEqual(
      String(data: try encoder.encode(plain), encoding: .utf8),
      #"{"command":{"worktreeList":{"_0":{}}},"output":"json"}"#
    )
    let full = CommandEnvelope(
      output: .text, command: .worktreeList(WorktreeListInput(repository: "/Users/me/app", includeArchived: true)))
    XCTAssertEqual(
      String(data: try encoder.encode(full), encoding: .utf8),
      #"{"command":{"worktreeList":{"_0":{"include_archived":true,"repository":"/Users/me/app"}}},"output":"text"}"#
    )
    XCTAssertEqual(plain.command.name, "worktree.list")
    XCTAssertEqual(try JSONDecoder().decode(WorktreeListInput.self, from: Data("{}".utf8)), WorktreeListInput())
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
