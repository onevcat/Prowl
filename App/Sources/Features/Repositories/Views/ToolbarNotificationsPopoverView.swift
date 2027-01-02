import ComposableArchitecture
import SwiftUI

struct ToolbarNotificationsPopoverView: View {
  let groups: [ToolbarNotificationRepositoryGroup]
  /// Nil in the previews.
  let needsYou: StoreOf<NeedsYouFeature>?
  let isPinned: Bool
  let onEdit: () -> Void
  let onSelectNotification: (Worktree.ID, WorktreeTerminalNotification) -> Void
  let onDismissAll: () -> Void

  var body: some View {
    let hasItems = needsYou?.items.isEmpty == false
    ScrollViewReader { scrollProxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          if let needsYou, !needsYou.current.isEmpty {
            Text("Needs You")
              .font(.headline)
            NeedsYouSection(store: needsYou, items: needsYou.current, isPinned: isPinned, onEdit: onEdit)
            if !groups.isEmpty { Divider() }
          }
          if !groups.isEmpty || !hasItems { notifications }
          if let needsYou, !needsYou.old.isEmpty {
            if !groups.isEmpty || !needsYou.current.isEmpty { Divider() }
            OldResultsSection(store: needsYou, isPinned: isPinned, onEdit: onEdit)
          }
        }
        // The popover takes its height from the ideal size, where a long text without a width is one line.
        .frame(width: hasItems ? NeedsYouSection.width : nil, alignment: .leading)
        .padding()
      }
      .task(id: needsYou?.shown) {
        guard let item = needsYou?.shown else { return }
        // A popover that opens now must have its rows first.
        await Task.yield()
        scrollProxy.scrollTo(item, anchor: .top)
        needsYou?.send(.showEnded)
      }
    }
    .frame(minWidth: 320, maxWidth: 520, maxHeight: 440)
    // An open popover keeps its first size without this, and cuts an item that comes later.
    .fixedSize()
    .onDisappear { needsYou?.send(.popoverClosed) }
  }

  @ViewBuilder
  private var notifications: some View {
    let notificationCount = groups.reduce(0) { count, repository in
      count + repository.notificationCount
    }
    let notificationLabel = notificationCount == 1 ? "notification" : "notifications"

    HStack {
      VStack(alignment: .leading, spacing: 2) {
        Text("Notifications")
          .font(.headline)
        Text("\(notificationCount) \(notificationLabel)")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
      Spacer()
      Button("Dismiss All") {
        onDismissAll()
      }
      .disabled(notificationCount == 0)
      .help("Dismiss all notifications")
    }

    ForEach(groups) { repository in
      VStack(alignment: .leading, spacing: 8) {
        Divider()
        HStack(spacing: 6) {
          Text(repository.name)
            .font(.subheadline)
          if repository.hasOneName, repository.unseenWorktreeCount > 0 { unseenDot }
        }
        ForEach(repository.worktrees) { worktree in
          VStack(alignment: .leading, spacing: 6) {
            if !repository.hasOneName {
              HStack(spacing: 6) {
                Text(worktree.name)
                  .font(.caption)
                  .foregroundStyle(.secondary)
                if worktree.hasUnseenNotifications { unseenDot }
              }
            }
            ForEach(worktree.notifications) { notification in
              Button {
                onSelectNotification(worktree.id, notification)
              } label: {
                HStack(alignment: .top, spacing: 8) {
                  Image(systemName: "bell")
                    .foregroundStyle(notification.isRead ? Color.secondary : Color.orange)
                    .accessibilityHidden(true)
                  Text(notification.content)
                    .font(.caption)
                    .foregroundStyle(notification.isRead ? Color.secondary : Color.primary)
                    .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
              }
              .buttonStyle(.plain)
              .help(
                notification.content.isEmpty
                  ? String(localized: "Select worktree and focus terminal")
                  : notification.content
              )
            }
          }
        }
      }
    }
  }

  private var unseenDot: some View {
    Circle()
      .fill(.orange)
      .frame(width: 6, height: 6)
      .accessibilityHidden(true)
  }
}
