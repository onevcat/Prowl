import SwiftUI

/// Gives `content` the terminal state of a worktree, and creates the state when there is none.
///
/// SwiftUI can stop the app when a view writes observed data while it is built. A new state is such a write, and so are
/// the settings of an existing one. `init` and `body` thus only read. `onAppear` does the writes, and `content` comes
/// after them, so its first tab gets the setup script.
struct WorktreeTerminalStateView<Content: View>: View {
  private let worktree: Worktree
  private let manager: WorktreeTerminalManager
  private let shouldRunSetupScript: Bool
  private let content: (WorktreeTerminalState) -> Content
  /// Read when the parent builds this view, never in `body`. If `body` read the terminal states, a prune would make
  /// SwiftUI evaluate `body` of the view of a removed worktree once more.
  private let current: WorktreeTerminalState?
  /// Kept after a prune, so that a parent that builds this view again does not create an empty state for a removed
  /// worktree.
  @State private var resolved: WorktreeTerminalState?

  init(
    worktree: Worktree,
    manager: WorktreeTerminalManager,
    shouldRunSetupScript: Bool,
    @ViewBuilder content: @escaping (WorktreeTerminalState) -> Content
  ) {
    self.worktree = worktree
    self.manager = manager
    self.shouldRunSetupScript = shouldRunSetupScript
    self.content = content
    current = manager.stateIfExists(for: worktree.id)
  }

  var body: some View {
    if let resolved {
      content(current ?? resolved)
    } else {
      Color.clear
        .accessibilityHidden(true)
        .onAppear { resolved = manager.state(for: worktree) { shouldRunSetupScript } }
    }
  }
}
