import AppKit
import ComposableArchitecture
import SwiftUI

/// `SidebarListView` evaluates its body again on each selection change and wraps each section
/// in `.equatable()`, so only the sections whose rows change evaluate their body again. For
/// that, the parent resolves the selection, the expansion, and the shared settings, and this
/// body must not read `selection` or `sidebarSelectedWorktreeIDs` from the store. `==`
/// compares every input that the body reads, except the store and the actions: those read the
/// current state when they run. The section takes no `Binding`: SwiftUI evaluates a view
/// again whenever its parent passes a binding, whatever `==` returns.
struct RepositorySectionView: View, @MainActor Equatable {
  private static let debugHeaderLayers = false
  let repository: Repository
  let hasTopSpacing: Bool
  let isDragActive: Bool
  let isExpanded: Bool
  /// The header row is the selection: a folder, or a workspace without a selected child.
  let isSelected: Bool
  /// The selected child of this workspace, nil when the selection is elsewhere.
  let selectedWorkspaceChildID: String?
  let appearance: RepositoryAppearance
  let remoteHost: RemoteProjectHostSummary?
  let hotkeyRowIDs: [Worktree.ID]
  /// The selected worktrees of this repository.
  let selectedWorktreeIDs: Set<Worktree.ID>
  /// All selected worktrees when more than one is selected, else empty.
  let multiSelectedWorktreeIDs: Set<Worktree.ID>
  let onToggleExpanded: () -> Void
  @Bindable var store: StoreOf<RepositoriesFeature>
  let terminalManager: WorktreeTerminalManager
  let onRepositorySelected: () -> Void
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.resolvedKeybindings) private var resolvedKeybindings
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var isHovering = false

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.repository == rhs.repository
      && lhs.hasTopSpacing == rhs.hasTopSpacing
      && lhs.isDragActive == rhs.isDragActive
      && lhs.isExpanded == rhs.isExpanded
      && lhs.isSelected == rhs.isSelected
      && lhs.selectedWorkspaceChildID == rhs.selectedWorkspaceChildID
      && lhs.appearance == rhs.appearance
      && lhs.remoteHost == rhs.remoteHost
      && lhs.hotkeyRowIDs == rhs.hotkeyRowIDs
      && lhs.selectedWorktreeIDs == rhs.selectedWorktreeIDs
      && lhs.multiSelectedWorktreeIDs == rhs.multiSelectedWorktreeIDs
      && lhs.terminalManager === rhs.terminalManager
  }

  var body: some View {
    let state = store.state
    // Workspaces are `.plain` (no git worktrees) but still expand to reveal
    // their child repository rows, so they get the chevron even though
    // `supportsWorktrees` is false. Worktree-creation affordances stay gated on
    // `supportsWorktrees` so a workspace never offers "New Worktree".
    let isExpandable = repository.capabilities.supportsWorktrees || repository.isWorkspace
    let isRemovingRepository = state.isRemovingRepository(repository)
    let openRepoSettings = {
      _ = store.send(.repositoryManagement(.openRepositorySettings(repository.id)))
    }
    let toggleExpanded = {
      guard !isRemovingRepository else { return }
      onToggleExpanded()
    }
    let header = HStack {
      // Inner HStack groups the name row and the tab-count badge so they
      // share the leading-aligned region of the outer header. Crucially
      // the badge is its own leaf view (`RepoHeaderTabCountBadge`) — it
      // owns the `terminalManager` read so this view never subscribes
      // to the manager-wide states dictionary.
      HStack {
        RepoHeaderRow(
          name: repository.name,
          customTitle: store.repositoryCustomTitles[repository.id],
          isRemoving: isRemovingRepository,
          icon: appearance.icon ?? (repository.isWorkspace ? .sfSymbol("folder") : nil),
          iconTint: appearance.color?.color ?? .accentColor,
          repositoryRootURL: repository.localURL,
          nameTooltip: repository.capabilities.supportsWorktrees
            ? (isExpanded ? String(localized: "Collapse") : String(localized: "Expand"))
            : (repository.isWorkspace
              ? String(localized: "Open terminal in workspace")
              : String(localized: "Open terminal in folder")),
          remoteHost: remoteHost
        )
        if let worktree = repository.terminalWorktree {
          RepoHeaderMissionMark(worktreeID: worktree.id, store: store)
        }
        // Expanded git repos move the count into the worktree rows, so the
        // header stays quiet. Workspaces keep the header badge even when
        // expanded (child rows carry no per-row count — tab attribution is
        // by directory, not by child); plain folders never expand.
        if !(isExpanded && repository.capabilities.supportsWorktrees) {
          RepoHeaderTabCountBadge(
            repository: repository,
            terminalManager: terminalManager
          )
        }
        if let hostStatus = state.remoteHostStatus(for: repository.id) {
          RemoteHostStatusBadge(status: hostStatus) {
            if case .needsRebind(let hostProfileID) = hostStatus {
              store.send(.remoteHostRebindRequested(hostProfileID))
            }
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .background {
        if Self.debugHeaderLayers {
          Rectangle()
            .fill(.green.opacity(0.18))
            .overlay {
              Rectangle()
                .stroke(.green, lineWidth: 1)
            }
        }
      }
      if isRemovingRepository {
        ProgressView()
          .controlSize(.small)
          .background {
            if Self.debugHeaderLayers {
              Rectangle()
                .fill(.yellow.opacity(0.18))
                .overlay {
                  Rectangle()
                    .stroke(.yellow, lineWidth: 1)
                }
            }
          }
      }
      if isHovering {
        Menu {
          headerMenuItems(
            isRemovingRepository: isRemovingRepository,
            openRepoSettings: openRepoSettings
          )
        } label: {
          Label("Repository options", systemImage: "ellipsis")
            .labelStyle(.iconOnly)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .background {
              if Self.debugHeaderLayers {
                Rectangle()
                  .fill(.purple.opacity(0.18))
                  .overlay {
                    Rectangle()
                      .stroke(.purple, lineWidth: 1)
                  }
              }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("Repository options ")
        .disabled(isRemovingRepository)
        if state.offersMergedWorktreeCleanup(for: repository) {
          Button {
            store.send(.mergedWorktreeCleanup(.requested(repository.id)))
          } label: {
            Label("Clean Up Merged Worktrees…", systemImage: "bubbles.and.sparkles")
              .labelStyle(.iconOnly)
              .frame(maxHeight: .infinity)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .help("Clean Up Merged Worktrees…")
          .disabled(isRemovingRepository)
        }
        if repository.capabilities.supportsWorktrees {
          Button {
            store.send(.worktreeCreation(.createRandomWorktreeInRepository(repository.id)))
          } label: {
            Label("New Worktree", systemImage: "plus")
              .labelStyle(.iconOnly)
              .frame(maxHeight: .infinity)
              .contentShape(Rectangle())
              .background {
                if Self.debugHeaderLayers {
                  Rectangle()
                    .fill(.mint.opacity(0.18))
                    .overlay {
                      Rectangle()
                        .stroke(.mint, lineWidth: 1)
                    }
                }
              }
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .help(
            AppShortcuts.helpText(
              title: "New Worktree",
              commandID: AppShortcuts.CommandID.newWorktree,
              in: resolvedKeybindings
            )
          )
          .disabled(isRemovingRepository)
        }
        if isExpandable {
          Button {
            toggleExpanded()
          } label: {
            Image(systemName: "chevron.right")
              .rotationEffect(.degrees(isExpanded ? 90 : 0))
              .frame(maxHeight: .infinity)
              .contentShape(Rectangle())
              .accessibilityLabel(isExpanded ? "Collapse" : "Expand")
              .background {
                if Self.debugHeaderLayers {
                  Rectangle()
                    .fill(.orange.opacity(0.18))
                    .overlay {
                      Rectangle()
                        .stroke(.orange, lineWidth: 1)
                    }
                }
              }
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .help(isExpanded ? "Collapse" : "Expand")
        }
      }
      if let color = appearance.color {
        // Solid fill (not .glassEffect): glass/vibrant materials desaturate to
        // gray when the window is not key, but the repo color dot must keep its
        // color regardless of focus.
        Circle()
          .fill(color.color)
          .frame(width: 8, height: 8)
          .help(color.displayName)
          .accessibilityLabel(Text("Repo color: \(color.displayName)"))
      }
    }
    .frame(
      maxWidth: .infinity, minHeight: headerCellHeight, maxHeight: .infinity, alignment: .center
    )
    .padding(.horizontal, 12)
    .padding(.top, hasTopSpacing ? 4 : 0)
    .padding(.bottom, hasTopSpacing && !isExpandable ? 4 : 0)
    .contentShape(.interaction, .rect)
    .background {
      if isSelected {
        RoundedRectangle(cornerRadius: 5)
          .fill(Color.accentColor.opacity(0.18))
          .padding(.horizontal, 6)
      } else if Self.debugHeaderLayers {
        Rectangle()
          .fill(.red.opacity(0.12))
          .overlay {
            Rectangle()
              .stroke(.red, lineWidth: 1)
          }
      }
    }
    .onHover { hovering in
      if reduceMotion {
        isHovering = hovering
      } else {
        withAnimation(.easeOut(duration: 0.15)) {
          isHovering = hovering
        }
      }
    }
    .onTapGesture {
      onRepositorySelected()
    }
    .accessibilityAddTraits(.isButton)
    .contentShape(.rect)
    .contextMenu {
      headerMenuItems(
        isRemovingRepository: isRemovingRepository,
        openRepoSettings: openRepoSettings
      )
    }
    .contentShape(.dragPreview, .rect)
    .listRowBackground(Color.clear)
    .environment(\.colorScheme, colorScheme)
    .preferredColorScheme(colorScheme)

    VStack(spacing: 0) {
      header
        .tag(SidebarSelection.repository(repository.id))
      if let worktree = repository.terminalWorktree, isExpanded || !isExpandable {
        SidebarMissionRowsView(worktreeID: worktree.id, store: store)
      }
      if isExpanded {
        if repository.isWorkspace {
          WorkspaceChildRowsView(
            rows: state.workspaceChildRows(in: repository),
            showsChangeCounts: state.showSidebarChangeCounts,
            selectedID: selectedWorkspaceChildID,
            onSelect: { childID in
              store.send(.openWorkspaceChild(childID))
            },
            onShowDiff: { childID in
              store.send(.delegate(.showDiff(.workspaceChild(workspaceID: repository.id, path: childID))))
            },
            onShowOutgoingChanges: { childID in
              store.send(
                .delegate(.showOutgoingChanges(.workspaceChild(workspaceID: repository.id, path: childID))))
            },
            onEditWorkspace: {
              store.send(.workspaceEditing(.promptRequested(repository.id, removingChildID: nil)))
            },
            onRemoveFromWorkspace: { childID in
              store.send(.workspaceEditing(.promptRequested(repository.id, removingChildID: childID)))
            }
          )
        } else {
          WorktreeRowsView(
            repository: repository,
            isExpanded: isExpanded,
            hotkeyRowIDs: hotkeyRowIDs,
            selectedWorktreeIDs: selectedWorktreeIDs,
            multiSelectedWorktreeIDs: multiSelectedWorktreeIDs,
            store: store,
            terminalManager: terminalManager
          )
        }
      }
    }
    .id(SidebarScrollID.repository(repository.id))
  }

  /// Shared between the hover `…` menu and the header context menu so both
  /// surfaces always offer the same actions. Git repo headers are logical
  /// groups (their `rootURL` can be a bare dir), so only worktree-less nodes
  /// — plain folders and workspaces — get path actions here.
  @ViewBuilder
  private func headerMenuItems(
    isRemovingRepository: Bool,
    openRepoSettings: @escaping () -> Void
  ) -> some View {
    if repository.capabilities.supportsWorktrees {
      Button("New Worktree") {
        store.send(.worktreeCreation(.createRandomWorktreeInRepository(repository.id)))
      }
      .help(
        AppShortcuts.helpText(
          title: "New Worktree",
          commandID: AppShortcuts.CommandID.newWorktree,
          in: resolvedKeybindings
        )
      )
      .disabled(isRemovingRepository)
      if store.state.offersMergedWorktreeCleanup(for: repository) {
        Button("Clean Up Merged Worktrees…") {
          store.send(.mergedWorktreeCleanup(.requested(repository.id)))
        }
        .help("Archive or delete merged worktrees of this repository in a batch")
        .disabled(isRemovingRepository)
      }
    } else {
      Button("Copy Path") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(repository.location.displayPath, forType: .string)
      }
      // Finder shows folders on this Mac only (docs-ai 084 A4b).
      let finderReason = repository.availability(of: .finder).unavailableReason?.message
      Button("Reveal in Finder") {
        guard let rootURL = repository.localURL else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: rootURL.path)
      }
      .disabled(finderReason != nil)
      .help(finderReason ?? String(localized: "Reveal this folder in Finder"))
    }
    Divider()
    if repository.isWorkspace {
      Button("Edit Workspace…") {
        store.send(.workspaceEditing(.promptRequested(repository.id, removingChildID: nil)))
      }
      .help("Edit the workspace title, description, links, and repositories")
      .disabled(isRemovingRepository)
    }
    Button("Repo Settings…") {
      openRepoSettings()
    }
    .help("Repo Settings")
    Divider()
    groupMenuItems
      .disabled(isRemovingRepository)
    Divider()
    Button("Remove Repository") {
      store.send(.repositoryManagement(.requestRemoveRepository(repository.id)))
    }
    .help("Remove repository")
    .disabled(isRemovingRepository)
  }

  /// Sidebar group membership (docs-ai 086).
  @ViewBuilder
  private var groupMenuItems: some View {
    let layout = store.sidebarLayout
    let currentGroupID = layout.groupID(containing: repository.id)
    let otherGroups = layout.groups.filter { $0.id != currentGroupID }
    Button("New Group…") {
      store.send(.sidebarGroups(.newGroupRequested(containing: repository.id)))
    }
    .help("Put this repository into a new group")
    if !otherGroups.isEmpty {
      Menu("Move to Group") {
        ForEach(otherGroups) { group in
          Button(group.title) {
            store.send(.sidebarGroups(.moveRepositoryToGroup(repository.id, group.id)))
          }
          .help("Move this repository to the end of \(group.title)")
        }
      }
      .help("Move this repository to another group")
    }
    if currentGroupID != nil {
      Button("Remove from Group") {
        store.send(.sidebarGroups(.removeRepositoryFromGroup(repository.id)))
      }
      .help("Move this repository out of its group")
    }
  }

  private var headerCellHeight: CGFloat {
    26
  }

  static func openTabCount(
    for repository: Repository,
    terminalManager: WorktreeTerminalManager
  ) -> Int {
    if repository.capabilities.supportsWorktrees {
      return repository.worktrees.reduce(0) { count, worktree in
        count + (terminalManager.stateIfExists(for: worktree.id)?.tabManager.tabs.count ?? 0)
      }
    }
    return terminalManager.stateIfExists(for: repository.id)?.tabManager.tabs.count ?? 0
  }
}
