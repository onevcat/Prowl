import AppKit
import ConcurrencyExtras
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

  /// A view that writes observed data while SwiftUI builds it can stop the app. This occurred at a launch into Shelf.
  @Test(arguments: [false, true]) func theStateChangesOnlyAfterTheViewIsBuilt(hasState: Bool) {
    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime(), skipsSurfaceCreationForTesting: true)
    let worktree = makeWorktree(name: "new")
    let existing = hasState ? manager.state(for: worktree) : nil
    let writes = LockIsolated(0)
    withObservationTracking {
      _ = manager.stateIfExists(for: worktree.id)
      _ = (existing?.pendingSetupScript, existing?.defaultFontSize)
    } onChange: {
      writes.withValue { $0 += 1 }
    }
    var setupScripts: [Bool] = []
    let view = WorktreeTerminalStateView(worktree: worktree, manager: manager, shouldRunSetupScript: true) { state in
      Color.clear.onAppear { setupScripts.append(state.pendingSetupScript) }
    }
    _ = view.body
    #expect(writes.value == 0)

    let host = TerminalViewHost(rootView: view)
    defer { host.close() }
    // One layout is enough, so no frame is empty.
    host.layout()
    #expect(manager.stateIfExists(for: worktree.id) != nil)
    #expect(setupScripts == [true])
  }

  /// A prune can come before the selection moves, and the parent then builds the same view again.
  @Test func aParentThatBuildsTheViewAgainDoesNotRecreateAPrunedState() async {
    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime(), skipsSurfaceCreationForTesting: true)
    let worktree = makeWorktree(name: "pruned")
    _ = manager.state(for: worktree)
    let revision = Revision()
    var builds: [Int] = []
    let host = TerminalViewHost(
      rootView: RebuiltView(revision: revision) { value in
        builds.append(value)
        return WorktreeTerminalStateView(worktree: worktree, manager: manager, shouldRunSetupScript: false) { _ in
          Color.clear
        }
      })
    defer { host.close() }
    await host.render()

    manager.prune(keeping: [])
    revision.value = 1
    await host.render()
    #expect(builds.last == 1)
    #expect(manager.stateIfExists(for: worktree.id) == nil)
  }

  /// The first tab comes a moment after the view. Until then, "No terminals open" is not true.
  @Test(arguments: [false, true]) func theEmptyNoteShowsOnlyWhenNoTabIsOnItsWay(isShelf: Bool) async {
    let runtime = GhosttyRuntime()
    let manager = WorktreeTerminalManager(runtime: runtime, skipsSurfaceCreationForTesting: true)
    let state = manager.state(for: makeWorktree(name: "first-tab"))
    let host = TerminalViewHost(
      rootView: Group {
        if isShelf {
          ShelfOpenBookView(state: state, manager: manager, forceAutoFocus: false)
        } else {
          WorktreeTerminalTabsView(state: state, manager: manager, forceAutoFocus: false, createTab: {})
        }
      }
      .environment(GhosttyShortcutManager(runtime: runtime))
      .environment(CommandKeyObserver())
    )
    defer { host.close() }
    host.layout()
    #expect(state.isEnsuringInitialTab)
    let opening = host.fittingHeight

    // A task makes the tab, and on a busy machine it can need more turns than `render` gives.
    await waitUntil { !state.isEnsuringInitialTab }
    #expect(!state.tabManager.tabs.isEmpty)
    await host.render()
    state.closeAllTabs()
    await host.render()
    #expect(state.tabManager.tabs.isEmpty)
    #expect(host.fittingHeight > opening + 20)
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
@Observable
private final class Revision {
  var value = 0
}

private struct RebuiltView<Content: View>: View {
  let revision: Revision
  let content: (Int) -> Content

  var body: some View {
    content(revision.value)
  }
}

@MainActor
private final class TerminalViewHost<Root: View> {
  private let window: NSWindow
  private let hostingView: NSHostingView<Root>

  init(rootView: Root) {
    let frame = NSRect(x: 0, y: 0, width: 480, height: 320)
    window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
    hostingView = NSHostingView(rootView: rootView)
    hostingView.frame = frame
    window.contentView = hostingView
    window.orderFront(nil)
  }

  var fittingHeight: CGFloat { hostingView.fittingSize.height }

  func layout() {
    hostingView.layoutSubtreeIfNeeded()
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
