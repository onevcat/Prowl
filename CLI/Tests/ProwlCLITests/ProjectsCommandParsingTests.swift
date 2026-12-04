import Foundation
import ProwlCLIShared
import XCTest

@testable import prowl

final class ProjectsCommandParsingTests: XCTestCase {
  func testRootRoutesTheLeaves() throws {
    XCTAssertTrue(try ProwlCommand.parseAsRoot(["projects", "suggest", "--json"]) is ProjectsSuggestCommand)
    XCTAssertTrue(try ProwlCommand.parseAsRoot(["projects", "resolve", "/tmp/app"]) is ProjectsResolveCommand)
    XCTAssertTrue(
      try ProwlCommand.parseAsRoot(["projects", "add", "/tmp/app", "--expected-root", "/tmp"]) is ProjectsAddCommand)
    XCTAssertTrue(try ProwlCommand.parseAsRoot(["folders", "list"]) is FoldersListCommand)
    XCTAssertTrue(try ProwlCommand.parseAsRoot(["folders", "list", "/tmp", "--json"]) is FoldersListCommand)
  }

  func testResolveAndAddNeedAPath() {
    XCTAssertThrowsError(try ProjectsResolveCommand.parse([]))
    XCTAssertThrowsError(try ProjectsAddCommand.parse(["--expected-root", "/tmp"]))
  }

  func testAnAbsolutePathGoesAsTypedWithoutATrailingSlash() throws {
    XCTAssertEqual(
      try ProjectsResolveCommand.parse(["/Users/me/Projects/app/"]).makeInput(currentDirectory: "/elsewhere"),
      ProjectsResolveInput(path: "/Users/me/Projects/app"))
    XCTAssertEqual(
      try FoldersListCommand.parse(["/"]).makeInput(currentDirectory: "/elsewhere"),
      FoldersListInput(path: "/"))
  }

  func testARelativePathStartsAtTheCurrentDirectory() throws {
    let cwd = "/Users/me/Projects/app"
    XCTAssertEqual(
      try ProjectsResolveCommand.parse(["Sources/./Core"]).makeInput(currentDirectory: cwd),
      ProjectsResolveInput(path: "/Users/me/Projects/app/Sources/Core"))
    XCTAssertEqual(
      try ProjectsAddCommand.parse(["."]).makeInput(currentDirectory: cwd),
      ProjectsAddInput(path: "/Users/me/Projects/app"))
    XCTAssertEqual(
      try FoldersListCommand.parse([".."]).makeInput(currentDirectory: cwd),
      FoldersListInput(path: "/Users/me/Projects"))
    XCTAssertEqual(
      try FoldersListCommand.parse(["../other/"]).makeInput(currentDirectory: cwd),
      FoldersListInput(path: "/Users/me/Projects/other"))
  }

  func testFoldersListWithoutAPathAsksForTheHomeFolder() throws {
    XCTAssertEqual(try FoldersListCommand.parse([]).makeInput(currentDirectory: "/tmp"), FoldersListInput())
  }

  func testAddCarriesTheExpectedRoot() throws {
    let command = try ProjectsAddCommand.parse([
      "/Users/me/Projects/app/Sources", "--expected-root", "/Users/me/Projects/app/",
    ])

    XCTAssertEqual(
      command.makeInput(currentDirectory: "/tmp"),
      ProjectsAddInput(path: "/Users/me/Projects/app/Sources", expectedRoot: "/Users/me/Projects/app"))
  }

  func testWireFormUsesSnakeCaseAndOmitsAbsentFields() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

    let add = CommandEnvelope(
      output: .json,
      command: .projectsAdd(ProjectsAddInput(path: "/Users/me/app/Sources", expectedRoot: "/Users/me/app")))
    XCTAssertEqual(
      String(data: try encoder.encode(add), encoding: .utf8),
      #"{"command":{"projectsAdd":{"_0":{"expected_root":"/Users/me/app","path":"/Users/me/app/Sources"}}},"output":"json"}"#
    )
    let list = CommandEnvelope(output: .text, command: .foldersList(FoldersListInput()))
    XCTAssertEqual(
      String(data: try encoder.encode(list), encoding: .utf8),
      #"{"command":{"foldersList":{"_0":{}}},"output":"text"}"#
    )

    XCTAssertEqual(add.command.name, "projects.add")
    XCTAssertEqual(list.command.name, "folders.list")
    XCTAssertEqual(Command.projectsSuggest(ProjectsSuggestInput()).name, "projects.suggest")
    XCTAssertEqual(Command.projectsResolve(ProjectsResolveInput(path: "/")).name, "projects.resolve")

    // A request without `expected_root` adds the root that the folder makes.
    let decoded = try JSONDecoder().decode(ProjectsAddInput.self, from: Data(#"{"path":"/Users/me/app"}"#.utf8))
    XCTAssertEqual(decoded, ProjectsAddInput(path: "/Users/me/app"))
  }
}
