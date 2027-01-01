import ComposableArchitecture
import SwiftUI

struct ToolbarNotificationsPopoverButton: View {
  @Environment(ToolbarPopoverCoordinator.self) private var popovers
  // Optional: the toolbar previews have no store.
  @Environment(StoreOf<NeedsYouFeature>.self) private var needsYou: StoreOf<NeedsYouFeature>?
  let groups: [ToolbarNotificationRepositoryGroup]
  let unseenWorktreeCount: Int
  let onSelectNotification: (Worktree.ID, WorktreeTerminalNotification) -> Void
  let onDismissAll: () -> Void

  private var notificationCount: Int {
    groups.reduce(0) { count, repository in
      count
        + repository.worktrees.reduce(0) { worktreeCount, worktree in
          worktreeCount + worktree.notifications.count(where: { !$0.isRead })
        }
    }
  }

  private var hasItems: Bool { needsYou?.items.isEmpty == false }

  var body: some View {
    let wantsAttention = unseenWorktreeCount > 0 || needsYou?.callsPerson == true
    Button {
      popovers.toggle(.notifications)
    } label: {
      HStack(spacing: 6) {
        ToolbarSymbolImage.image(wantsAttention ? "bell.badge.fill" : "bell.fill")
          .foregroundStyle(wantsAttention ? .orange : .secondary)
          .accessibilityHidden(true)
        if notificationCount > 0 {
          Text(notificationCount, format: .number)
            .font(.caption.monospacedDigit())
        }
      }
    }
    .help("Notifications. Hover or click to show all notifications.")
    .accessibilityLabel("Notifications")
    .onHover { popovers.hoverButton(.notifications, hovering: $0) }
    .popover(
      isPresented: Binding(
        get: { popovers.presented == .notifications },
        set: { if !$0 { popovers.dismiss(.notifications) } }
      )
    ) {
      ToolbarNotificationsPopoverView(
        groups: groups,
        needsYou: needsYou,
        isPinned: popovers.isPinned(.notifications),
        onEdit: { popovers.pin(.notifications) },
        onSelectNotification: { worktreeID, notification in
          onSelectNotification(worktreeID, notification)
          popovers.dismiss(.notifications)
        },
        onDismissAll: {
          onDismissAll()
          popovers.dismiss(.notifications)
        }
      )
      .onHover { popovers.hoverPopover(.notifications, hovering: $0) }
    }
    .onChange(of: groups) { _, newValue in
      if newValue.isEmpty, !hasItems { popovers.dismiss(.notifications) }
    }
    .onChange(of: hasItems) { _, hasItems in
      if !hasItems, groups.isEmpty { popovers.dismiss(.notifications) }
    }
    // The request can be older than this button, which comes with the first terminal.
    .onChange(of: needsYou?.shown, initial: true) { _, item in
      if item != nil { popovers.showPinned(.notifications) }
    }
    .onChange(of: needsYou?.openedPaneCount) { popovers.dismiss(.notifications) }
    .onDisappear { popovers.dismiss(.notifications) }
  }
}
