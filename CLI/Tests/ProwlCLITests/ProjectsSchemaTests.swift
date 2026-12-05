import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

final class ProjectsSchemaTests: XCTestCase {
  func testSchemaAcceptsTheEncodedPayloadsOfEveryCommand() throws {
    try assertValid(
      command: "projects.suggest",
      ProjectsSuggestCommandPayload(
        count: 2,
        suggestions: [
          ProjectsSuggestion(
            path: "/Users/me/Projects/app", name: "app", parentPath: "/Users/me/Projects",
            modifiedAt: "2026-12-05T08:00:00Z"),
          ProjectsSuggestion(path: "/Users/me/Projects/lib", name: "lib", parentPath: "/Users/me/Projects", modifiedAt: nil),
        ]
      )
    )
    try assertValid(command: "projects.suggest", ProjectsSuggestCommandPayload(count: 0, suggestions: []))
    try assertValid(
      command: "folders.list",
      FoldersListCommandPayload(
        path: "/Users/me",
        home: "/Users/me",
        parentPath: "/Users",
        entries: [
          FoldersListEntry(
            name: "Documents", path: "/Users/me/Documents", isRepository: false, isAccessible: false,
            isHidden: false, alreadyAdded: false, needsMac: true),
          FoldersListEntry(
            name: "Projects", path: "/Users/me/Projects", isRepository: false, isAccessible: true,
            isHidden: false, alreadyAdded: false, needsMac: false),
        ],
        omittedCount: 0
      )
    )
    try assertValid(
      command: "folders.list",
      FoldersListCommandPayload(path: "/", home: "/Users/me", parentPath: nil, entries: [], omittedCount: 3)
    )
    try assertValid(
      command: "projects.resolve",
      ProjectsCommandProject(
        requestedPath: "/Users/me/Projects/app/Sources", root: "/Users/me/Projects/app", name: "app", kind: "git",
        alreadyAdded: false)
    )
    try assertValid(
      command: "projects.add",
      ProjectsCommandProject(
        requestedPath: "/Users/me/notes", root: "/Users/me/notes", name: "notes", kind: "plain", alreadyAdded: true,
        worktreeID: "/Users/me/notes")
    )
  }

  func testSchemaAcceptsTheErrorsWithDetails() throws {
    let needsMac = CommandError(
      code: CLIErrorCode.folderNeedsMac,
      message: "Protected.",
      details: try RawJSON(encoding: ProjectsFolderNeedsMacDetails(path: "/Users/me/Documents", reason: .denied))
    )
    for command in ["projects.resolve", "projects.add", "folders.list"] {
      try assertValidity(try encoded(errorResponse(command: command, needsMac)), expected: true)
    }
    let changed = CommandError(
      code: CLIErrorCode.projectTargetChanged,
      message: "Changed.",
      details: try RawJSON(
        encoding: ProjectsTargetChangedDetails(expectedRoot: "/Users/me/app", root: "/Users/me/app/vendor/lib"))
    )
    try assertValidity(try encoded(errorResponse(command: "projects.add", changed)), expected: true)
    let failed = CommandError(code: CLIErrorCode.projectsFailed, message: "Timed out while reading the folder.")
    try assertValidity(try encoded(errorResponse(command: "projects.suggest", failed)), expected: true)
  }

  func testSchemaRejectsUnknownFieldsAndValues() throws {
    let project = #""requested_path":"/a/b","root":"/a","name":"a","already_added":false"#
    let entry = #""name":"x","path":"/x","is_repository":false,"is_accessible":true,"is_hidden":false,"already_added":false"#
    let invalid = [
      // `resolve` has no worktree; `add` always has one.
      #"{"ok":true,"command":"projects.resolve","schema_version":"prowl.cli.projects.resolve.v1","data":{\#(project),"kind":"git","worktree_id":"w"}}"#,
      #"{"ok":true,"command":"projects.add","schema_version":"prowl.cli.projects.add.v1","data":{\#(project),"kind":"git"}}"#,
      #"{"ok":true,"command":"projects.resolve","schema_version":"prowl.cli.projects.resolve.v1","data":{\#(project),"kind":"svn"}}"#,
      // `needs_mac` is required.
      #"{"ok":true,"command":"folders.list","schema_version":"prowl.cli.folders.list.v1","data":{"path":"/","home":"/h","entries":[{\#(entry)}],"omitted_count":0}}"#,
      #"{"ok":true,"command":"folders.list","schema_version":"prowl.cli.folders.list.v1","data":{"path":"/","home":"/h","entries":[{\#(entry),"needs_mac":false,"size":1}],"omitted_count":0}}"#,
      #"{"ok":true,"command":"projects.suggest","schema_version":"prowl.cli.projects.suggest.v1","data":{"count":1,"suggestions":[{"path":"/a","name":"a"}]}}"#,
      #"{"ok":true,"command":"projects.add","schema_version":"prowl.cli.projects.resolve.v1","data":{\#(project),"kind":"git","worktree_id":"w"}}"#,
    ]
    for instance in invalid {
      try assertValidity(instance, expected: false)
    }
  }

  private func errorResponse(command: String, _ error: CommandError) -> CommandResponse {
    CommandResponse(ok: false, command: command, schemaVersion: "prowl.cli.\(command).v1", error: error)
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
