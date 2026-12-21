import Foundation
import ProwlCLIShared
import SQLite3
import Testing

@testable import Prowl

/// The pane callbacks of `WorktreeTerminalManager` decide why held lines are dropped.
@MainActor
struct HeldMessageCallbackTests {
  @Test func closingAPaneWithAnAgentRecordsOnePaneClose() throws {
    let fixture = try Fixture()
    let surfaceID = try fixture.agentPane()
    try fixture.hold(for: surfaceID)
    // Closing removes the surface, then the agent entry, then reports the close.
    #expect(fixture.state.closeSurface(id: surfaceID, confirmation: .skip))
    #expect(!fixture.manager.heldMessages.holds(target: surfaceID.uuidString))
    #expect(try fixture.drops() == [[HeldMessageQueue.paneClosedCause]])
  }

  @Test func agentThatExitsInALivePaneRecordsAgentGone() throws {
    let fixture = try Fixture()
    let surfaceID = try fixture.agentPane()
    try fixture.hold(for: surfaceID)
    fixture.state.cleanupAgentDetectionState(forSurfaceId: surfaceID)
    #expect(fixture.state.surfaceView(for: surfaceID) != nil)
    #expect(!fixture.manager.heldMessages.holds(target: surfaceID.uuidString))
    #expect(try fixture.drops() == [[HeldMessageQueue.agentGoneCause]])
  }
}

@MainActor
private final class Fixture {
  let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  let manager: WorktreeTerminalManager
  let state: WorktreeTerminalState

  init() throws {
    let store = AgentDispatchStore(coordination: try CoordinationStore(baseDirectory: root))
    manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(), agentDispatchStore: store, skipsSurfaceCreationForTesting: true)
    state = manager.state(
      for: Worktree(
        id: "/tmp/repo/held", name: "held", detail: "", workingDirectory: URL(fileURLWithPath: "/tmp/repo/held"),
        repositoryRootURL: URL(fileURLWithPath: "/tmp/repo")))
  }

  deinit {
    try? FileManager.default.removeItem(at: root)
  }

  /// A pane whose agent entry the app already published.
  func agentPane() throws -> UUID {
    let tabID = try #require(state.createTab())
    let surfaceID = try #require(state.focusedSurfaceId(in: tabID))
    state.lastEmittedAgentEntriesBySurface[surfaceID] = ActiveAgentEntry(
      id: surfaceID, worktreeID: "/tmp/repo/held", worktreeName: "held", workingDirectory: nil, tabID: tabID,
      paneTitle: "Agent", surfaceID: surfaceID, paneIndex: 0, iconLookupToken: "claude", agent: .claude,
      rawState: .blocked, displayState: .blocked, lastChangedAt: Date())
    return surfaceID
  }

  func hold(for surfaceID: UUID) throws {
    try manager.heldMessages.enqueue(.init(id: "m", sender: "s", target: surfaceID.uuidString, text: "x"))
  }

  /// Read beside the live store: its folder lock keeps `CoordinationDatabase` out.
  func drops() throws -> [[String]] {
    var handle: OpaquePointer?
    let path = root.appending(path: "state/coordination.sqlite").path
    guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
      throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_close(handle) }
    var statement: OpaquePointer?
    let query = "SELECT actor FROM events WHERE kind = 'message.dropped' ORDER BY sequence"
    guard sqlite3_prepare_v2(handle, query, -1, &statement, nil) == SQLITE_OK else {
      throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_finalize(statement) }
    var rows: [[String]] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      rows.append([String(cString: sqlite3_column_text(statement, 0))])
    }
    return rows
  }
}
