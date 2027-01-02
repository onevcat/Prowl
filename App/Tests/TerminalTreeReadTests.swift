import AppKit
import SwiftUI
import Testing

@testable import Prowl

/// SwiftUI can evaluate a terminal view in the middle of a change of the terminal state, because a write of observed
/// data first flushes an animated update that waits for that view. The view can then see a tab without its split tree.
@MainActor
struct TerminalTreeReadTests {
  @Test(arguments: [false, true]) func aViewDoesNotCreateAMissingTerminal(isShelf: Bool) throws {
    let runtime = GhosttyRuntime()
    let manager = WorktreeTerminalManager(runtime: runtime, skipsSurfaceCreationForTesting: true)
    let root = URL(fileURLWithPath: "/tmp/prowl-tree-read")
    let state = manager.state(
      for: Worktree(id: root.path, name: "tree", detail: "", workingDirectory: root, repositoryRootURL: root))
    let tab = try #require(state.createTab(focusing: false))
    let terminals = Set(state.surfaces.keys)
    #expect(terminals.count == 1)
    state.trees[tab] = nil

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered,
      defer: false)
    let host = NSHostingView(
      rootView: Group {
        if isShelf {
          ShelfOpenBookView(state: state, manager: manager, forceAutoFocus: false)
        } else {
          WorktreeTerminalTabsView(state: state, manager: manager, forceAutoFocus: false, createTab: {})
        }
      }
      .environment(GhosttyShortcutManager(runtime: runtime))
      .environment(CommandKeyObserver()))
    window.contentView = host
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    host.layoutSubtreeIfNeeded()

    #expect(state.tabManager.selectedTabId == tab)
    #expect(Set(state.surfaces.keys) == terminals)
    #expect(state.trees[tab] == nil)
  }
}
