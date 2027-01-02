import ComposableArchitecture
import SwiftUI

struct EmptyStateView: View {
  let store: StoreOf<RepositoriesFeature>
  @Environment(\.resolvedKeybindings) private var resolvedKeybindings
  @State private var isAddChoicePresented = false
  @State private var isDragTargeted = false

  var body: some View {
    let shortcutDisplay = AppShortcuts.display(
      for: AppShortcuts.CommandID.openRepository, in: resolvedKeybindings)
    let prompt = EmptyStatePrompt(projects: store.state.sidebarProjects, shortcutDisplay: shortcutDisplay)
    ContentUnavailableView {
      Label(prompt.title, systemImage: prompt.systemImage)
    } description: {
      Text(prompt.message)
    } actions: {
      Button("Add...") {
        isAddChoicePresented = true
      }
      .persistentPopover(isPresented: $isAddChoicePresented) {
        AddToProwlView(
          dismiss: { isAddChoicePresented = false },
          onBrowse: {
            store.send(.setOpenPanelPresented(true))
          },
          onCloneCompleted: { url in
            store.send(.repositoryManagement(.openRepositories([url])))
          },
          onWorkspace: {
            store.send(.workspaceCreation(.promptRequested))
          },
          onDrop: { urls in
            store.send(.repositoryManagement(.openRepositories(urls)))
          },
          onRemoteFolder: {
            store.send(.addRemoteFolderRequested)
          },
          onNewGroup: {
            store.send(.sidebarGroups(.newEmptyGroupRequested))
          }
        )
      }
      .modifier(
        KeyboardShortcutModifier(
          shortcut: resolvedKeybindings.keyboardShortcut(for: AppShortcuts.CommandID.openRepository)
        )
      )
      .help(
        AppShortcuts.helpText(
          title: "Add Repository",
          commandID: AppShortcuts.CommandID.openRepository,
          in: resolvedKeybindings
        ))
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(nsColor: .windowBackgroundColor))
    .overlay {
      RoundedRectangle(cornerRadius: 12)
        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
        .padding(12)
        .opacity(isDragTargeted ? 1 : 0)
    }
    .dropDestination(for: URL.self) { urls, _ in
      let fileURLs = urls.filter(\.isFileURL)
      guard !fileURLs.isEmpty else { return false }
      store.send(.repositoryManagement(.openRepositories(fileURLs)))
      return true
    } isTargeted: { targeted in
      withAnimation(.easeOut(duration: 0.18)) {
        isDragTargeted = targeted
      }
    }
  }
}

enum SidebarProjects {
  case none
  /// Rows of failed projects cannot be selected, only retried.
  case allFailed
  case selectable
}

/// What the empty detail pane says. With projects in the sidebar, asking to open one would
/// read as if they were gone.
struct EmptyStatePrompt: Equatable {
  let title: String
  let message: String
  let systemImage: String

  init(projects: SidebarProjects, shortcutDisplay: String?) {
    switch projects {
    case .selectable:
      title = String(localized: "No worktree or folder selected")
      systemImage = "folder"
      if let shortcutDisplay {
        message = String(localized: "Select one in the sidebar, or press \(shortcutDisplay) to add another.")
      } else {
        message = String(localized: "Select one in the sidebar, or click Add to add another.")
      }
    case .allFailed:
      title = String(localized: "No projects could be loaded")
      systemImage = "folder"
      if let shortcutDisplay {
        message = String(localized: "Retry in the sidebar, or press \(shortcutDisplay) to add another.")
      } else {
        message = String(localized: "Retry in the sidebar, or click Add to add another.")
      }
    case .none:
      title = String(localized: "Open a repository or folder")
      systemImage = "folder.badge.plus"
      if let shortcutDisplay {
        message = String(localized: "Press \(shortcutDisplay) or click Add to add one. You can also drop folders here.")
      } else {
        message = String(localized: "Click Add to add one. You can also drop folders here.")
      }
    }
  }
}
