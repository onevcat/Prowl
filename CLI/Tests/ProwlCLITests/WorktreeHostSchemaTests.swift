import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

/// The app sends `worktree.host` for a folder on another machine (docs-ai 084 C2). The shared
/// `worktree` definition must accept the worktree with and without it.
final class WorktreeHostSchemaTests: XCTestCase {
  func testListAcceptsALocalWorktreeWithoutAHost() throws {
    let worktree = ListCommandWorktree(
      id: "/Users/me/Projects/app/", name: "main", path: "/Users/me/Projects/app/",
      rootPath: "/Users/me/Projects/app/", kind: .git)

    let text = try encodedList(worktree)

    XCTAssertFalse(text.contains(#""host""#), text)
    try assertValidity(text, expected: true)
  }

  func testListAcceptsARemoteWorktreeWithItsHost() throws {
    let worktree = ListCommandWorktree(
      id: "ssh:1f0c7a52-0000-4000-8000-000000000001:/srv/app",
      name: "main",
      path: "/srv/app",
      rootPath: "/srv/app",
      kind: .git,
      host: ListCommandHost(profileID: "1f0c7a52-0000-4000-8000-000000000001", label: "mini")
    )

    let text = try encodedList(worktree)

    XCTAssertTrue(text.contains(#""host":{"label":"mini","profile_id":"1f0c7a52-0000-4000-8000-000000000001"}"#), text)
    try assertValidity(text, expected: true)
  }

  func testTheHostIsClosed() throws {
    let host = #""profile_id":"1f0c7a52-0000-4000-8000-000000000001","label":"mini""#
    func list(host: String) -> String {
      """
      {"ok":true,"command":"list","schema_version":"prowl.cli.list.v1","data":{"count":1,"items":[{\
      "worktree":{"id":"ssh:x:/srv/app","name":"main","path":"/srv/app","root_path":"/srv/app","kind":"git",\
      "host":\(host)},\
      "tab":{"id":"2FC00CF0-3974-4E1B-BEF8-7A08A8E3B7C0","title":"main 1","selected":true},\
      "pane":{"id":"6E1A2A10-D99F-4E3F-920C-D93AA3C05764","title":"zsh","cwd":"/srv/app","focused":true,\
      "visible":true},"task":{"status":"idle"}}]}}
      """
    }

    try assertValidity(list(host: "{\(host)}"), expected: true)
    for invalid in [
      #"{\#(host),"port":22}"#,
      #"{"label":"mini"}"#,
      #"{"profile_id":"1f0c7a52-0000-4000-8000-000000000001"}"#,
      #"{"profile_id":"","label":"mini"}"#,
      #""mini""#,
    ] {
      try assertValidity(list(host: invalid), expected: false)
    }
  }

  private func encodedList(_ worktree: ListCommandWorktree) throws -> String {
    let payload = ListCommandPayload(
      count: 1,
      items: [
        ListCommandItem(
          worktree: worktree,
          tab: ListCommandTab(id: "2FC00CF0-3974-4E1B-BEF8-7A08A8E3B7C0", handle: 7, title: "main 1", selected: true),
          pane: ListCommandPane(
            id: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764", handle: 8, title: "zsh", cwd: worktree.path,
            focused: true, visible: true),
          task: ListCommandTask(status: .idle)
        )
      ]
    )
    let response = try CommandResponse(
      ok: true, command: "list", schemaVersion: "prowl.cli.list.v1", data: RawJSON(encoding: payload))
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try XCTUnwrap(String(data: encoder.encode(response), encoding: .utf8))
  }

  private func assertValidity(_ instance: String, expected: Bool) throws {
    let schemaText = try XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8))
    let result = try Schema(instance: schemaText).validate(instance: instance)
    XCTAssertEqual(result.isValid, expected, "Schema errors for \(instance): \(result.errors ?? [])")
  }
}
