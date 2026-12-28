import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

final class WorktreeSchemaTests: XCTestCase {
  private let worktree = ListCommandWorktree(
    id: "/Users/me/Projects/app-worktrees/swift-otter/",
    name: "swift-otter",
    path: "/Users/me/Projects/app-worktrees/swift-otter/",
    rootPath: "/Users/me/Projects/app/",
    kind: .git
  )

  func testSchemaAcceptsTheEncodedPayloads() throws {
    try assertValid(WorktreeCreateCommandPayload(worktree: worktree))
    try assertValid(WorktreeCreateCommandPayload(worktree: worktree, baseRef: "origin/main"))
    try assertValid(
      WorktreeCreateCommandPayload(
        worktree: worktree,
        baseRef: "origin/main",
        warnings: [
          WorktreeCommandWarning(code: .fetchFailed, message: "git fetch failed: network unreachable")
        ]
      ))
    // A worktree in a remote folder carries its host.
    try assertValid(
      WorktreeCreateCommandPayload(
        worktree: ListCommandWorktree(
          id: "ssh:1f0c7a52-0000-4000-8000-000000000001:/srv/app-worktrees/swift-otter",
          name: "swift-otter",
          path: "/srv/app-worktrees/swift-otter",
          rootPath: "/srv/app",
          kind: .git,
          host: ListCommandHost(profileID: "1f0c7a52-0000-4000-8000-000000000001", label: "mini")
        )))
  }

  func testAnEmptyWarningListIsNotEncoded() throws {
    let payload = WorktreeCreateCommandPayload(worktree: worktree, warnings: [])
    XCTAssertNil(payload.warnings)
    let text = try XCTUnwrap(String(data: JSONEncoder().encode(payload), encoding: .utf8))
    XCTAssertFalse(text.contains("warnings"), text)
    XCTAssertFalse(text.contains("base_ref"), text)
  }

  func testSchemaAcceptsTheErrorsWithDetails() throws {
    let failed = CommandError(
      code: CLIErrorCode.worktreeCreateFailed,
      message: "git could not create the worktree.",
      details: try RawJSON(
        encoding: WorktreeOutputTailDetails(outputTail: ["fatal: 'x' is already checked out at '/tmp/x'"]))
    )
    try assertValidity(try encoded(errorResponse(failed)), expected: true)
    // A branch that the cleanup kept, also when the creation printed nothing.
    let kept = CommandError(
      code: CLIErrorCode.worktreeCreateFailed,
      message: "The worktree could not be created: The remote host could not be reached.",
      details: try RawJSON(encoding: WorktreeOutputTailDetails(outputTail: [], keptBranch: "topic"))
    )
    try assertValidity(try encoded(errorResponse(kept)), expected: true)
    // A branch that exists after a failed `git branch`: git can have written it.
    let exists = CommandError(
      code: CLIErrorCode.branchAlreadyExists,
      message: "git branch failed, and the branch 'topic' exists now.",
      details: try RawJSON(
        encoding: WorktreeOutputTailDetails(outputTail: ["error: could not lock config file"], keptBranch: "topic"))
    )
    try assertValidity(try encoded(errorResponse(exists)), expected: true)
    let notLoaded = CommandError(
      code: CLIErrorCode.worktreeCreateFailed,
      message: "The worktree exists, but Prowl did not load it in time.",
      details: try RawJSON(
        encoding: WorktreeCreatedDetails(path: "/Users/me/Projects/app-worktrees/swift-otter/", name: "swift-otter"))
    )
    try assertValidity(try encoded(errorResponse(notLoaded)), expected: true)
    for code in [
      CLIErrorCode.targetNotFound, CLIErrorCode.targetNotUnique, CLIErrorCode.branchNameInvalid,
      CLIErrorCode.branchAlreadyExists, CLIErrorCode.baseRefNotFound, CLIErrorCode.notGitRepository,
      CLIErrorCode.invalidArgument,
    ] {
      try assertValidity(
        try encoded(errorResponse(CommandError(code: code, message: "No."))), expected: true)
    }
  }

  func testDetailsUseSnakeCase() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    XCTAssertEqual(
      String(data: try encoder.encode(WorktreeOutputTailDetails(outputTail: ["a", "b"])), encoding: .utf8),
      #"{"output_tail":["a","b"]}"#)
    XCTAssertEqual(
      String(
        data: try encoder.encode(WorktreeOutputTailDetails(outputTail: [], keptBranch: "feature/x")),
        encoding: .utf8),
      #"{"kept_branch":"feature/x","output_tail":[]}"#)
    XCTAssertEqual(
      String(data: try encoder.encode(WorktreeCreatedDetails(path: "/x", name: "n")), encoding: .utf8),
      #"{"created":true,"name":"n","path":"/x"}"#)
    let remote = WorktreeCreatedDetails(
      path: "/srv/x", name: "n", id: "ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/x",
      host: ListCommandHost(profileID: "5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42", label: "mini"))
    XCTAssertEqual(
      String(data: try encoder.encode(remote), encoding: .utf8),
      #"{"created":true,"host":{"label":"mini","profile_id":"5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42"},"id":"ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/x","name":"n","path":"/srv/x"}"#)
    XCTAssertEqual(remote.displayPath, "mini:/srv/x")
    XCTAssertEqual(try JSONDecoder().decode(WorktreeCreatedDetails.self, from: encoder.encode(remote)), remote)
  }

  func testSchemaRejectsUnknownFieldsAndValues() throws {
    let worktree = #"{"id":"/a/wt","name":"wt","path":"/a/wt","root_path":"/a","kind":"git"}"#
    func response(_ data: String, version: String = "prowl.cli.worktree.create.v1") -> String {
      #"{"ok":true,"command":"worktree.create","schema_version":"\#(version)","data":\#(data)}"#
    }
    let invalid = [
      // The worktree is required.
      response(#"{"base_ref":"origin/main"}"#),
      response(#"{"worktree":\#(worktree),"branch":"wt"}"#),
      response(#"{"worktree":\#(worktree),"base_ref":""}"#),
      response(#"{"worktree":\#(worktree),"warnings":[]}"#),
      response(#"{"worktree":\#(worktree),"warnings":[{"code":"unknown","message":"x"}]}"#),
      response(#"{"worktree":\#(worktree),"warnings":[{"code":"fetch_failed"}]}"#),
      response(#"{"worktree":{"id":"/a/wt","name":"wt","path":"/a/wt"}}"#),
      response(#"{"worktree":\#(worktree)}"#, version: "prowl.cli.create.v1"),
    ]
    for instance in invalid {
      try assertValidity(instance, expected: false)
    }
    try assertValidity(response(#"{"worktree":\#(worktree)}"#), expected: true)
  }

  // MARK: - archive

  func testSchemaAcceptsTheArchivePayloads() throws {
    try assertValidArchive(WorktreeArchiveCommandPayload(worktree: worktree))
    try assertValidArchive(
      WorktreeArchiveCommandPayload(
        worktree: worktree,
        warnings: [
          WorktreeCommandWarning(code: .alreadyArchived, message: "The worktree was archived before."),
          WorktreeCommandWarning(code: .archiveScriptSkipped, message: "The archive script did not run."),
          WorktreeCommandWarning(code: .unseenResult, message: "The archive closed 1 pane with an unseen result."),
        ]))
    XCTAssertNil(WorktreeArchiveCommandPayload(worktree: worktree, warnings: []).warnings)
  }

  func testSchemaAcceptsTheArchiveErrorsWithDetails() throws {
    let errors = [
      CommandError(
        code: CLIErrorCode.worktreeProtected, message: "Protected.",
        details: try RawJSON(
          encoding: WorktreeProtectedDetails(panes: [
            .init(id: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764", tabID: "2FC00CF0-3974-4E1B-BEF8-7A08A8E3B7C0",
              reasons: [.agentActive, .longRunningCommand])
          ]))),
      CommandError(
        code: CLIErrorCode.worktreeBusy, message: "Busy.",
        details: try RawJSON(encoding: WorktreeBusyDetails(reason: .repositoryRemoving))),
      CommandError(
        code: CLIErrorCode.worktreeBusy, message: "In use by a Mission.",
        details: try RawJSON(encoding: WorktreeBusyDetails(reason: .mission, missionIDs: ["a", "b"]))),
      CommandError(
        code: CLIErrorCode.archiveScriptFailed, message: "Failed.",
        details: try RawJSON(encoding: WorktreeOutputTailDetails(outputTail: ["boom"]))),
      CommandError(
        code: CLIErrorCode.worktreeArchiveFailed, message: "Archived, not settled.",
        details: try RawJSON(encoding: WorktreeArchivedDetails(id: "/a/wt/", path: "/a/wt/", name: "wt"))),
      CommandError(code: CLIErrorCode.worktreeIsMain, message: "Main."),
      CommandError(code: CLIErrorCode.notGitRepository, message: "Plain."),
      CommandError(code: CLIErrorCode.targetNotUnique, message: "Two."),
    ]
    for error in errors {
      let response = CommandResponse(
        ok: false, command: "worktree.archive", schemaVersion: "prowl.cli.worktree.archive.v1", error: error)
      try assertValidity(try encoded(response), expected: true)
    }
  }

  func testArchiveDetailsUseSnakeCase() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    XCTAssertEqual(
      String(
        data: try encoder.encode(
          WorktreeProtectedDetails(panes: [.init(id: "p", tabID: "t", reasons: [.recentInput, .agentActive])])),
        encoding: .utf8),
      #"{"panes":[{"id":"p","reasons":["recent_input","agent_active"],"tab_id":"t"}]}"#)
    XCTAssertEqual(
      String(data: try encoder.encode(WorktreeBusyDetails(reason: .repositoryRemoving)), encoding: .utf8),
      #"{"reason":"repository_removing"}"#)
    XCTAssertEqual(
      String(data: try encoder.encode(WorktreeBusyDetails(reason: .mission, missionIDs: ["a", "b"])), encoding: .utf8),
      #"{"mission_ids":["a","b"],"reason":"mission"}"#)
    XCTAssertEqual(
      String(data: try encoder.encode(WorktreeArchivedDetails(id: "/a/wt/", path: "/a/wt/", name: "wt")), encoding: .utf8),
      #"{"archived":true,"id":"/a/wt/","name":"wt","path":"/a/wt/"}"#)
  }

  func testSchemaRejectsUnknownArchiveFieldsAndValues() throws {
    let worktree = #"{"id":"/a/wt","name":"wt","path":"/a/wt","root_path":"/a","kind":"git"}"#
    func response(_ data: String, version: String = "prowl.cli.worktree.archive.v1") -> String {
      #"{"ok":true,"command":"worktree.archive","schema_version":"\#(version)","data":\#(data)}"#
    }
    let invalid = [
      response(#"{}"#),
      response(#"{"worktree":\#(worktree),"base_ref":"origin/main"}"#),
      response(#"{"worktree":\#(worktree),"warnings":[]}"#),
      // `fetch_failed` is a warning of `create`.
      response(#"{"worktree":\#(worktree),"warnings":[{"code":"fetch_failed","message":"x"}]}"#),
      response(#"{"worktree":\#(worktree)}"#, version: "prowl.cli.worktree.create.v1"),
    ]
    for instance in invalid {
      try assertValidity(instance, expected: false)
    }
    try assertValidity(response(#"{"worktree":\#(worktree)}"#), expected: true)
    // An archive warning is not a warning of `create`.
    try assertValidity(
      #"{"ok":true,"command":"worktree.create","schema_version":"prowl.cli.worktree.create.v1","data":{"worktree":\#(worktree),"warnings":[{"code":"already_archived","message":"x"}]}}"#,
      expected: false)
  }

  // MARK: - list

  func testSchemaAcceptsTheListPayloads() throws {
    let main = ListCommandWorktree(
      id: "/Users/me/Projects/app/", name: "main", path: "/Users/me/Projects/app/", rootPath: "/Users/me/Projects/app/",
      kind: .git)
    let remote = ListCommandWorktree(
      id: "ssh:1f0c7a52-0000-4000-8000-000000000001:/srv/app", name: "main", path: "/srv/app", rootPath: "/srv/app",
      kind: .git, host: ListCommandHost(profileID: "1f0c7a52-0000-4000-8000-000000000001", label: "mini"))
    try assertValidList(WorktreeListCommandPayload(items: []))
    try assertValidList(
      WorktreeListCommandPayload(items: [
        WorktreeListItem(worktree: main, isMain: true),
        WorktreeListItem(worktree: worktree, isMain: false),
        WorktreeListItem(worktree: worktree, isMain: false, archivedAt: "2026-12-05T08:00:00Z"),
        WorktreeListItem(worktree: remote, isMain: true),
      ]))
  }

  func testListItemsUseSnakeCaseAndOmitAnAbsentArchiveDate() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let worktree = ListCommandWorktree(id: "/a/wt", name: "wt", path: "/a/wt", rootPath: "/a", kind: .git)
    let payload = WorktreeListCommandPayload(items: [
      WorktreeListItem(worktree: worktree, isMain: false),
      WorktreeListItem(worktree: worktree, isMain: false, archivedAt: "2026-12-05T08:00:00Z"),
    ])
    let item = #""worktree":{"id":"/a/wt","kind":"git","name":"wt","path":"/a/wt","root_path":"/a"}"#
    XCTAssertEqual(
      String(data: try encoder.encode(payload), encoding: .utf8),
      #"{"count":2,"items":[{"archived":false,"is_main":false,\#(item)},"#
        + #"{"archived":true,"archived_at":"2026-12-05T08:00:00Z","is_main":false,\#(item)}]}"#)
    XCTAssertEqual(try JSONDecoder().decode(WorktreeListCommandPayload.self, from: encoder.encode(payload)), payload)
  }

  func testSchemaRejectsUnknownListFieldsAndValues() throws {
    let worktree = #"{"id":"/a/wt","name":"wt","path":"/a/wt","root_path":"/a","kind":"git"}"#
    func response(_ data: String, version: String = "prowl.cli.worktree.list.v1") -> String {
      #"{"ok":true,"command":"worktree.list","schema_version":"\#(version)","data":\#(data)}"#
    }
    func item(_ fields: String) -> String { #"{"count":1,"items":[{"worktree":\#(worktree),\#(fields)}]}"# }
    let invalid = [
      response(#"{"items":[]}"#),
      response(#"{"count":0}"#),
      response(#"{"count":0,"items":[],"repository":"app"}"#),
      response(item(#""is_main":true"#)),
      response(item(#""archived":false"#)),
      response(item(#""is_main":true,"archived":false,"pinned":true"#)),
      // An archived item has its archive date, and only an archived item has one.
      response(item(#""is_main":false,"archived":true"#)),
      response(item(#""is_main":false,"archived":false,"archived_at":"2026-12-05T08:00:00Z""#)),
      response(#"{"count":1,"items":[{"worktree":{"id":"/a/wt","name":"wt","path":"/a/wt"},"is_main":true,"archived":false}]}"#),
      response(item(#""is_main":true,"archived":false"#), version: "prowl.cli.worktree.create.v1"),
    ]
    for instance in invalid {
      try assertValidity(instance, expected: false)
    }
    try assertValidity(response(item(#""is_main":true,"archived":false"#)), expected: true)
    try assertValidity(
      response(item(#""is_main":false,"archived":true,"archived_at":"2026-12-05T08:00:00Z""#)), expected: true)
    for code in [
      CLIErrorCode.targetNotFound, CLIErrorCode.targetNotUnique, CLIErrorCode.notGitRepository,
      CLIErrorCode.invalidArgument, CLIErrorCode.worktreeListFailed,
    ] {
      let error = CommandResponse(
        ok: false, command: "worktree.list", schemaVersion: "prowl.cli.worktree.list.v1",
        error: CommandError(code: code, message: "No."))
      try assertValidity(try encoded(error), expected: true)
    }
    let candidates = CommandResponse(
      ok: false, command: "worktree.list", schemaVersion: "prowl.cli.worktree.list.v1",
      error: CommandError(
        code: CLIErrorCode.targetNotUnique, message: "Two.",
        details: try RawJSON(
          encoding: WorktreeCandidatesDetails(candidates: [.init(id: "/a/", name: "a", path: "/a/")]))))
    try assertValidity(try encoded(candidates), expected: true)
  }

  private func assertValidList(_ payload: WorktreeListCommandPayload) throws {
    let response = try CommandResponse(
      ok: true, command: "worktree.list", schemaVersion: "prowl.cli.worktree.list.v1",
      data: RawJSON(encoding: payload))
    try assertValidity(try encoded(response), expected: true)
  }

  private func assertValidArchive(_ payload: WorktreeArchiveCommandPayload) throws {
    let response = try CommandResponse(
      ok: true, command: "worktree.archive", schemaVersion: "prowl.cli.worktree.archive.v1",
      data: RawJSON(encoding: payload))
    try assertValidity(try encoded(response), expected: true)
  }

  private func errorResponse(_ error: CommandError) -> CommandResponse {
    CommandResponse(
      ok: false, command: "worktree.create", schemaVersion: "prowl.cli.worktree.create.v1", error: error)
  }

  private func assertValid(_ payload: WorktreeCreateCommandPayload) throws {
    let response = try CommandResponse(
      ok: true, command: "worktree.create", schemaVersion: "prowl.cli.worktree.create.v1",
      data: RawJSON(encoding: payload))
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
