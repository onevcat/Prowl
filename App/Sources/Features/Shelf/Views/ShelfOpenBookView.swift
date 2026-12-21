import AppKit
import SwiftUI

private let shelfLogger = ProwlLogger("Shelf")

/// Renders the terminal content for the currently open book.
///
/// Mirrors the terminal-content slice of `WorktreeTerminalTabsView` without
/// the horizontal tab bar: in Shelf the tab bar lives on the book's spine,
/// so we only render the content stack (plus icon picker sheet + focus
/// observer) here. Focus management (`ensureInitialTab`, `focusSelectedTab`,
/// window-key syncing, and the `forceAutoFocus` on-change plumbing) is
/// copied verbatim from `WorktreeTerminalTabsView` so that typing into the
/// open book's surface works the same way it does in normal view.
struct ShelfOpenBookView: View {
  let manager: WorktreeTerminalManager
  let forceAutoFocus: Bool
  /// Resolved when the parent builds this view, never in `body`. If `body` read the terminal
  /// states, a prune would make SwiftUI evaluate `body` of the view of a removed worktree
  /// once more, and create an empty state again for that worktree.
  private let state: WorktreeTerminalState

  @State private var windowActivity = WindowActivityState.inactive
  @State private var configReloadCounter = 0

  init(
    worktree: Worktree,
    manager: WorktreeTerminalManager,
    shouldRunSetupScript: Bool,
    forceAutoFocus: Bool
  ) {
    self.manager = manager
    self.forceAutoFocus = forceAutoFocus
    state = manager.state(for: worktree) { shouldRunSetupScript }
  }

  var body: some View {
    let _ = configReloadCounter
    contentGroup(state: state)
      .sheet(
        item: Binding(
          get: { state.iconPickerTabId },
          set: { state.iconPickerTabId = $0 }
        )
      ) { tabId in
        iconPickerSheet(state: state, tabId: tabId)
      }
      .background(
        WindowFocusObserverView { activity in
          windowActivity = activity
          state.syncFocus(windowIsKey: activity.isKeyWindow, windowIsVisible: activity.isVisible)
        }
      )
      .onAppear {
        shelfLogger.interval("OpenBook.onAppear") {
          state.ensureInitialTab(focusing: false)
          if shouldAutoFocusTerminal {
            state.focusSelectedTab()
          }
          let activity = resolvedWindowActivity
          state.syncFocus(windowIsKey: activity.isKeyWindow, windowIsVisible: activity.isVisible)
        }
      }
      .onDisappear {
        // Long-term diagnostic — pairs with `OpenBook.onAppear` so that
        // any future regression in the per-book-switch teardown/remount
        // cadence shows up as a count delta on the Points of Interest
        // timeline.
        shelfLogger.event("OpenBook.onDisappear")
      }
      .onChange(of: state.tabManager.selectedTabId) { _, _ in
        shelfLogger.interval("OpenBook.onChange.selectedTabId") {
          if shouldAutoFocusTerminal {
            state.focusSelectedTab()
          }
          let activity = resolvedWindowActivity
          state.syncFocus(windowIsKey: activity.isKeyWindow, windowIsVisible: activity.isVisible)
        }
      }
      .onReceive(NotificationCenter.default.publisher(for: .ghosttyRuntimeConfigDidChange)) { _ in
        configReloadCounter &+= 1
      }
  }

  @ViewBuilder
  private func contentGroup(state: WorktreeTerminalState) -> some View {
    let unfocusedSplitOverlay = manager.unfocusedSplitOverlay()
    let splitDivider = manager.splitDividerAppearance()
    if let selectedId = state.tabManager.selectedTabId {
      TerminalTabContentStack(tabs: state.tabManager.tabs, selectedTabId: selectedId) { tabId in
        TerminalSplitTreeAXContainer(
          tree: state.splitTree(for: tabId),
          activeSurfaceID: state.activeSurfaceID(for: tabId),
          unfocusedSplitOverlay: unfocusedSplitOverlay,
          splitDivider: splitDivider,
          hasNotification: { surfaceID in
            state.hasUnseenNotification(forSurfaceID: surfaceID)
          },
          action: { operation in
            state.performSplitOperation(operation, in: tabId)
          }
        )
      }
    } else {
      EmptyTerminalPaneView(message: String(localized: "No terminals open"))
    }
  }

  private func iconPickerSheet(state: WorktreeTerminalState, tabId: TerminalTabID) -> some View {
    let currentIcon = state.tabManager.tabs.first(where: { $0.id == tabId })?.icon
    return TabIconPickerView(
      initialIcon: currentIcon,
      defaultIcon: TabIconSource(systemSymbol: state.defaultIcon(for: tabId)),
      onApply: { newIcon in
        state.applyIconChange(tabId, icon: newIcon)
        state.dismissIconPicker()
      },
      onCancel: {
        state.dismissIconPicker()
      }
    )
  }

  private var shouldAutoFocusTerminal: Bool {
    if forceAutoFocus {
      return true
    }
    guard let responder = NSApp.keyWindow?.firstResponder else { return true }
    return !(responder is NSTableView) && !(responder is NSOutlineView)
  }

  private var resolvedWindowActivity: WindowActivityState {
    if let keyWindow = NSApp.keyWindow {
      return WindowActivityState(
        isKeyWindow: keyWindow.isKeyWindow,
        isVisible: keyWindow.occlusionState.contains(.visible)
      )
    }
    return windowActivity
  }
}
