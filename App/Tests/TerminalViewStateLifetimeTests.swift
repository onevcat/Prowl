import AppKit
import Observation
import SwiftUI
import Testing

@testable import Prowl

/// The terminal views of the selected worktree must not create a terminal state again for a
/// worktree whose state was pruned. The archive of the selected worktree moves the selection,
/// and then prunes the state of the archived worktree. In the next update, SwiftUI can still
/// evaluate `body` of the view of the archived worktree, because the prune changed the terminal
/// states that `body` read.
@MainActor
struct TerminalViewStateLifetimeTests {
  @Test func tabsViewOfARemovedWorktreeDoesNotRecreateItsPrunedState() async {
    await expectNoRecreatedState { worktree, manager in
      AnyView(
        WorktreeTerminalStateView(worktree: worktree, manager: manager, shouldRunSetupScript: false) { state in
          WorktreeTerminalTabsView(state: state, manager: manager, forceAutoFocus: false, createTab: {})
        })
    }
  }

  @Test func shelfOpenBookViewOfARemovedWorktreeDoesNotRecreateItsPrunedState() async {
    await expectNoRecreatedState { worktree, manager in
      AnyView(
        WorktreeTerminalStateView(worktree: worktree, manager: manager, shouldRunSetupScript: false) { state in
          ShelfOpenBookView(state: state, manager: manager, forceAutoFocus: false)
        })
    }
  }

  /// A new state is a write to observed data. SwiftUI stopped the app when `ShelfView` did this while it was built.
  @Test func theStateIsCreatedAfterTheViewIsBuilt() async {
    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime(), skipsSurfaceCreationForTesting: true)
    let worktree = makeWorktree(name: "new")
    var setupScripts: [Bool] = []
    let view = WorktreeTerminalStateView(worktree: worktree, manager: manager, shouldRunSetupScript: true) { state in
      let _ = setupScripts.append(state.pendingSetupScript)
      Color.clear
    }
    _ = view.body
    #expect(manager.stateIfExists(for: worktree.id) == nil && setupScripts.isEmpty)

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.borderless], backing: .buffered,
      defer: false)
    window.contentView = NSHostingView(rootView: view)
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    for _ in 0..<3 {
      window.contentView?.layoutSubtreeIfNeeded()
      await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }
    #expect(manager.stateIfExists(for: worktree.id) != nil)
    #expect(setupScripts.first == true)
  }

  private func expectNoRecreatedState(
    _ makeView: @escaping @MainActor (Worktree, WorktreeTerminalManager) -> AnyView
  ) async {
    let runtime = GhosttyRuntime()
    let manager = WorktreeTerminalManager(runtime: runtime, skipsSurfaceCreationForTesting: true)
    let archived = makeWorktree(name: "archived")
    let next = makeWorktree(name: "main")
    let selection = SelectedWorktree(archived)
    let host = TerminalViewHost(
      rootView: SelectedTerminalView(
        selection: selection,
        manager: manager,
        shortcuts: GhosttyShortcutManager(runtime: runtime),
        commandKeyObserver: CommandKeyObserver(),
        makeView: makeView
      ))
    defer { host.close() }
    await host.render()
    #expect(manager.stateIfExists(for: archived.id) != nil)

    // As `archiveWorktreeApply` does, and then the prune of `repositoriesChanged`.
    withAnimation {
      selection.worktree = next
    }
    manager.prune(keeping: [next.id])
    await host.render()

    #expect(manager.stateIfExists(for: next.id) != nil)
    #expect(manager.stateIfExists(for: archived.id) == nil)
  }

  private func makeWorktree(name: String) -> Worktree {
    let id = "/tmp/prowl-view-state/\(name)"
    return Worktree(
      id: id,
      name: name,
      detail: "",
      workingDirectory: URL(fileURLWithPath: id),
      repositoryRootURL: URL(fileURLWithPath: "/tmp/prowl-view-state")
    )
  }
}

@MainActor
@Observable
private final class SelectedWorktree {
  var worktree: Worktree

  init(_ worktree: Worktree) {
    self.worktree = worktree
  }
}

/// Shows the terminal view of the selected worktree, as `WorktreeDetailView` and `ShelfView` do.
private struct SelectedTerminalView: View {
  let selection: SelectedWorktree
  let manager: WorktreeTerminalManager
  let shortcuts: GhosttyShortcutManager
  let commandKeyObserver: CommandKeyObserver
  let makeView: @MainActor (Worktree, WorktreeTerminalManager) -> AnyView

  var body: some View {
    makeView(selection.worktree, manager)
      .id(selection.worktree.id)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .environment(shortcuts)
      .environment(commandKeyObserver)
  }
}

@MainActor
private final class TerminalViewHost {
  private let window: NSWindow
  private let hostingView: NSHostingView<SelectedTerminalView>

  init(rootView: SelectedTerminalView) {
    let frame = NSRect(x: 0, y: 0, width: 480, height: 320)
    window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
    hostingView = NSHostingView(rootView: rootView)
    hostingView.frame = frame
    window.contentView = hostingView
    window.orderFront(nil)
  }

  func render() async {
    for _ in 0..<3 {
      hostingView.layoutSubtreeIfNeeded()
      await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
      }
    }
    hostingView.layoutSubtreeIfNeeded()
  }

  func close() {
    window.orderOut(nil)
  }
}
