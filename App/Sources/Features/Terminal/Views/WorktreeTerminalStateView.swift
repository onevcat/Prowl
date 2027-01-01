import SwiftUI

/// Gives `content` the terminal state of a worktree, and creates the state when there is none.
///
/// A new state is a write to the observed states of `WorktreeTerminalManager`. SwiftUI can stop the app when a view
/// writes observed data while it is built, so the creation waits for `onAppear`. At a launch into Shelf, no state exists
/// yet for a worktree without a saved layout.
struct WorktreeTerminalStateView<Content: View>: View {
  let worktree: Worktree
  let manager: WorktreeTerminalManager
  let shouldRunSetupScript: Bool
  @ViewBuilder let content: (WorktreeTerminalState) -> Content
  /// Resolved when the parent builds this view, never in `body`. If `body` read the terminal
  /// states, a prune would make SwiftUI evaluate `body` of the view of a removed worktree
  /// once more, and create an empty state again for that worktree.
  private let existing: WorktreeTerminalState?
  @State private var created: WorktreeTerminalState?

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
    // For a state that exists, this changes only its settings.
    existing =
      manager.stateIfExists(for: worktree.id) == nil
      ? nil : manager.state(for: worktree) { shouldRunSetupScript }
  }

  var body: some View {
    if let state = existing ?? created {
      content(state)
    } else {
      Color.clear
        .accessibilityHidden(true)
        .onAppear { created = manager.state(for: worktree) { shouldRunSetupScript } }
    }
  }
}
