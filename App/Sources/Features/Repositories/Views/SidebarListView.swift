import ComposableArchitecture
import Sharing
import SwiftUI

// Uses LazyVStack rather than List for repository drag precision; keyboard
// worktree navigation goes through Cmd+Ctrl+↑/↓ (`selectNextWorktree`).
struct SidebarListView: View {
  enum RepositoryListHeaderAction: Equatable {
    case expandAll
    case expandActive
    case collapseAll

    var title: String {
      switch self {
      case .expandAll:
        return String(localized: "Expand All")
      case .expandActive:
        return String(localized: "Expand Active")
      case .collapseAll:
        return String(localized: "Collapse All")
      }
    }

    var helpText: String {
      switch self {
      case .expandActive:
        return String(localized: "Expand repositories with open tabs")
      case .expandAll, .collapseAll:
        return title
      }
    }

    var systemImageName: String {
      switch self {
      case .expandActive:
        return "chevron.right.2"
      case .expandAll, .collapseAll:
        return "chevron.right"
      }
    }

    var rotation: Angle {
      switch self {
      case .expandAll, .expandActive:
        return .zero
      case .collapseAll:
        return .degrees(90)
      }
    }
  }

  /// How much further a group member sits than a top-level row. The whole member
  /// moves, so its worktree rows stay nested under it.
  static let groupMemberIndent: CGFloat = 10

  @Bindable var store: StoreOf<RepositoriesFeature>
  @Binding var expandedRepoIDs: Set<Repository.ID>
  @Binding var collapsedGroupIDs: Set<RepositoryGroup.ID>
  @Binding var sidebarSelections: Set<SidebarSelection>
  let terminalManager: WorktreeTerminalManager
  /// Read here once and passed to the sections, so that a section does not hold `@Shared`.
  @Shared(.repositoryAppearances) private var repositoryAppearances
  @Shared(.hostProfiles) private var hostProfiles
  @State private var draggedSidebarItem: SidebarDragItem?
  @State private var targetedSidebarDropDestination: SidebarDropDestination?
  @State private var sidebarHeight = 0.0
  @State private var sidebarFooterHeight = 0.0
  @State private var resizingPanelHeight: Double?
  @State private var isAddChoicePresented = false
  @State private var isClonePresented = false
  @Namespace private var topSegmentNamespace
  @Environment(\.resolvedKeybindings) private var resolvedKeybindings

  var body: some View {
    let state = store.state
    let hotkeyRowIDs = state.navigableWorktreeRows(
      includingRepositoryIDs: state.visibleRepositoryIDs(ownExpanded: expandedRepoIDs)
    ).map(\.id)
    let presentation = state.sidebarPresentation(expandedRepositoryIDs: expandedRepoIDs)
    let expandableRepositoryIDs = Self.expandableRepositoryIDs(in: state.repositories)
    let repositoryItems = presentation.items.filter { $0.topLevelKey != nil }
    let selectedWorktreeIDs = Self.selectedWorktreeIDs(in: state)
    let pendingSidebarReveal = state.pendingSidebarReveal
    let dragContext = sidebarLayoutDragContext

    let maximumPanelHeight =
      sidebarHeight > 0
      ? ActiveAgentsFeature.maximumPanelHeight(forContainerHeight: sidebarHeight)
      : ActiveAgentsFeature.maximumPanelHeight
    // The Active Agents panel and its `entries` read live in
    // `SidebarActiveAgentsOverlay` so that agent-state churn re-evaluates only
    // that overlay, not this body and the repository list. This body must not
    // read `state.activeAgents.entries`.
    let panelHeight = min(resizingPanelHeight ?? state.activeAgents.panelHeight, maximumPanelHeight)
    let panelOffset = state.activeAgents.isPanelHidden ? panelHeight : 0
    let activeAgentsPanelTopGap = 4.0
    let listBottomPadding =
      state.activeAgents.isPanelHidden ? 0 : panelHeight + activeAgentsPanelTopGap

    // The switch and the setting only: this body must not read the rows of the Missions.
    let showsPages = state.missions.isVisible

    let repositoryList = ScrollViewReader { scrollProxy in
      ScrollView {
        // Avoid LazyVStack here: after collapsing and expanding large sections,
        // SwiftUI's lazy placement cache can spin on the main thread while scrolling.
        VStack(spacing: 0) {
          RemoteMirrorSidebar()
          // When there are no repositories the sidebar stays empty — the
          // detail pane's `EmptyStateView` ("Open a repository or folder")
          // carries the prompt and the Add button instead.
          if !showsPages, !repositoryItems.isEmpty {
            repositoryListHeader(
              expandableRepositoryIDs: expandableRepositoryIDs,
              groups: state.sidebarLayout.groups
            )
          }
          ForEach(Array(repositoryItems.enumerated()), id: \.element.id) { index, item in
            repositoryItemView(
              item,
              index: index,
              topLevelKeys: presentation.topLevelKeys,
              hotkeyRowIDs: hotkeyRowIDs,
              selectedWorktreeIDs: selectedWorktreeIDs
            )
          }
          if dragContext.isActive {
            // Takes a drop after the last entry, also when that entry is an open group.
            Color.clear
              .frame(maxWidth: .infinity, minHeight: 28)
              .contentShape(.rect)
              .sidebarLayoutDropTarget(.listEnd, context: dragContext)
              .accessibilityHidden(true)
          }
        }
        .padding(.vertical, 2)
        .padding(.bottom, listBottomPadding)
      }
      .scrollIndicators(.never)
      // Rows with their own menu keep it; this one takes the rest of the list.
      .contentShape(.rect)
      .contextMenu {
        SidebarBackgroundMenu(
          store: store,
          expandedRepoIDs: $expandedRepoIDs,
          collapsedGroupIDs: $collapsedGroupIDs,
          onClone: { isClonePresented = true }
        )
      }
      .onDragSessionUpdated { session in
        // Data transfer can finish before the drag becomes active on macOS.
        if case .ended = session.phase {
          endSidebarDrag()
        }
      }
      .onAppear {
        endSidebarDrag()
      }
      .task(id: pendingSidebarReveal?.id) {
        await revealPendingSidebarWorktree(pendingSidebarReveal, with: scrollProxy)
      }
    }

    Group {
      if showsPages {
        let missions = store.scope(state: \.missions, action: \.missions)
        VStack(spacing: 0) {
          SidebarPageTabs(store: missions) {
            repositoryListHeaderToggle(
              expandableRepositoryIDs: expandableRepositoryIDs,
              groups: state.sidebarLayout.groups
            )
          }
          SidebarPager(store: missions) {
            repositoryList
              .frame(maxWidth: .infinity, maxHeight: .infinity)
              .overlay { emptyRepositoriesText(isEmpty: repositoryItems.isEmpty) }
          } missions: {
            MissionsPageView(store: store, terminalManager: terminalManager, bottomPadding: listBottomPadding)
          }
        }
      } else {
        repositoryList
      }
    }
    .frame(minWidth: 220)
    .clipped()
    .sheet(isPresented: $isClonePresented) {
      CloneRepositoryView(
        dismiss: { isClonePresented = false },
        onCloned: { url in
          store.send(.repositoryManagement(.openRepositories([url])))
        }
      )
    }
    .onGeometryChange(for: Double.self) { proxy in
      Double(proxy.size.height)
    } action: { newHeight in
      sidebarHeight = newHeight
    }
    .safeAreaInset(edge: .top, spacing: 0) {
      topSegmentBar
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      SidebarFooterView(store: store)
        .onGeometryChange(for: Double.self) { proxy in
          Double(proxy.size.height)
        } action: { newHeight in
          sidebarFooterHeight = newHeight
        }
        .padding(.vertical, 4)
    }
    .overlay {
      // On its own page, the text moves with the list.
      if !showsPages { emptyRepositoriesText(isEmpty: repositoryItems.isEmpty) }
    }
    .overlay(alignment: .bottom) {
      SidebarActiveAgentsOverlay(
        store: store,
        terminalManager: terminalManager,
        panelHeight: panelHeight,
        maximumPanelHeight: maximumPanelHeight,
        panelOffset: panelOffset,
        isPanelHidden: state.activeAgents.isPanelHidden,
        sidebarFooterHeight: sidebarFooterHeight,
        onHeightChanged: { height in
          resizingPanelHeight = height
        },
        onHeightChangeEnded: { height in
          resizingPanelHeight = nil
          store.send(.activeAgents(.panelHeightChanged(height)))
        }
      )
    }
    .dropDestination(for: URL.self) { urls, _ in
      let fileURLs = urls.filter(\.isFileURL)
      guard !fileURLs.isEmpty else { return false }
      store.send(.repositoryManagement(.openRepositories(fileURLs)))
      return true
    }
    .toolbar {
      ToolbarItem(placement: .automatic) {
        Button {
          isAddChoicePresented = true
        } label: {
          Label {
            Text("Add...")
          } icon: {
            ToolbarSymbolImage.image("folder.badge.plus")
          }
        }
        .help("Add Repository or Workspace")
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
      }
    }
  }

  @ViewBuilder
  private func emptyRepositoriesText(isEmpty: Bool) -> some View {
    // Before the first load, an empty list does not mean that there are no repositories.
    if isEmpty, store.isInitialLoadComplete {
      Text("Repositories you add will appear here")
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
        // Sit above dead-center for better visual balance in the tall panel.
        .offset(y: -40)
        .accessibilityAddTraits(.isStaticText)
    }
  }

  // Fixed, opaque top bar (Xcode-navigator style): stays put while the list
  // scrolls underneath, so it neither bounces with the scroll nor lets repo
  // rows show through. Custom segmented control because the system .segmented
  // Picker only renders bare icon/text and ignores option layout, so it can't
  // be widened to fill; equal-width buttons inside a glass capsule track give
  // the macOS 26 look while truly filling the width.
  private var topSegmentBar: some View {
    HStack(spacing: 4) {
      topSegmentButton(
        .tabbed,
        systemImage: "checklist.unchecked",
        title: "Default",
        accessibilityIdentifier: "sidebar-view-mode-default"
      )
      topSegmentButton(
        .canvas,
        systemImage: "square.grid.2x2",
        title: "Canvas",
        accessibilityIdentifier: "sidebar-view-mode-canvas",
        shortcutCommandID: AppShortcuts.CommandID.toggleCanvas,
        requiresRepository: true
      )
      topSegmentButton(
        .shelf,
        systemImage: "distribute.horizontal.fill",
        title: "Shelf",
        accessibilityIdentifier: "sidebar-view-mode-shelf",
        shortcutCommandID: AppShortcuts.CommandID.toggleShelf,
        requiresRepository: true
      )
    }
    .background {
      // Glass track, brightened by the same fill the terminal tab bar's capsule
      // uses so the inactive (unselected) segments read at the same level as the
      // tab bar instead of sitting darker on the bare material.
      Capsule()
        .fill(.thinMaterial)
        .overlay(Capsule().fill(TerminalTabBarColors.barBackground))
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 2)
  }

  private func topSegmentButton(
    _ segment: TopSegment,
    systemImage: String,
    title: String.LocalizationValue,
    accessibilityIdentifier: String,
    shortcutCommandID: String? = nil,
    requiresRepository: Bool = false
  ) -> some View {
    let isSelected = store.topSegment == segment
    // Canvas and Shelf need at least one repository; with none, only Normal
    // (Default) is available, so disable them.
    let isDisabled =
      segment == .shelf
      ? !store.canEnterShelf
      : requiresRepository && store.state.listedRepositories.isEmpty
    let localizedTitle = String(localized: title)
    let helpText =
      isDisabled
      ? (segment == .shelf
        ? String(localized: "Shelf — open a worktree or folder first")
        : String(localized: "\(localizedTitle) — add a repository first"))
      : shortcutCommandID.map {
        AppShortcuts.helpText(title: title, commandID: $0, in: resolvedKeybindings)
      } ?? localizedTitle
    return Button {
      store.send(.setTopSegment(segment))
    } label: {
      Image(systemName: systemImage)
        .accessibilityHidden(true)
        .frame(maxWidth: .infinity)
        .frame(height: 28)
        .foregroundStyle(isSelected ? AnyShapeStyle(Color.white) : AnyShapeStyle(.secondary))
        .background {
          if isSelected {
            Capsule()
              .fill(Color.accentColor)
              .matchedGeometryEffect(id: "topSegmentPill", in: topSegmentNamespace)
          }
        }
        .contentShape(.capsule)
        .opacity(isDisabled ? 0.35 : 1)
    }
    .buttonStyle(.plain)
    .disabled(isDisabled)
    .help(helpText)
    .accessibilityLabel(Text(localizedTitle))
    .accessibilityIdentifier(accessibilityIdentifier)
    .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
  }

  private func focusTerminalAfterSidebarSelection(worktreeID: Worktree.ID?) {
    guard let worktreeID else { return }
    Task { @MainActor [terminalManager] in
      for _ in 0..<4 {
        await Task.yield()
        if let terminalState = terminalManager.stateIfExists(for: worktreeID) {
          terminalState.focusSelectedTab()
          return
        }
      }
    }
  }

  private func repositoryListHeader(
    expandableRepositoryIDs: Set<Repository.ID>,
    groups: [RepositoryGroup]
  ) -> some View {
    HStack(spacing: 4) {
      Text("Repositories")
        .font(.caption)
        .foregroundStyle(.tertiary)
        .frame(maxWidth: .infinity, alignment: .leading)
      repositoryListHeaderToggle(expandableRepositoryIDs: expandableRepositoryIDs, groups: groups)
    }
    .frame(maxWidth: .infinity, minHeight: 26, alignment: .center)
    .padding(.leading, 12)
    .padding(.trailing, 7)
    .padding(.top, 2)
    .padding(.bottom, 4)
  }

  @ViewBuilder
  private func repositoryListHeaderToggle(
    expandableRepositoryIDs: Set<Repository.ID>,
    groups: [RepositoryGroup]
  ) -> some View {
    if !expandableRepositoryIDs.isEmpty || !groups.isEmpty {
      RepositoryListHeaderToggle(
        repositories: store.state.repositories,
        groups: groups,
        expandableRepositoryIDs: expandableRepositoryIDs,
        expandedRepoIDs: $expandedRepoIDs,
        collapsedGroupIDs: $collapsedGroupIDs,
        terminalManager: terminalManager
      )
    }
  }

  private var sidebarLayoutDragContext: SidebarLayoutDragContext {
    SidebarLayoutDragContext(
      draggedItem: draggedSidebarItem,
      targetedDestination: $targetedSidebarDropDestination,
      beginDrag: beginSidebarDrag,
      onDrop: { item, destination in
        withAnimation(.easeOut(duration: 0.2)) {
          _ = store.send(.worktreeOrdering(.sidebarItemMoved(item, destination)))
        }
      },
      onDragEnded: endSidebarDrag
    )
  }

  @ViewBuilder
  private func repositoryItemView(
    _ item: SidebarItem,
    index: Int,
    topLevelKeys: [String],
    hotkeyRowIDs: [Worktree.ID],
    selectedWorktreeIDs: Set<Worktree.ID>
  ) -> some View {
    let dragContext = sidebarLayoutDragContext
    let nextKey = topLevelKeys.indices.contains(index + 1) ? topLevelKeys[index + 1] : nil
    let isLast = index == topLevelKeys.count - 1
    switch item {
    case .group(let model):
      let groupKey = SidebarLayoutItem.groupKey(model.id)
      SidebarGroupSectionView(
        model: model,
        hasTopSpacing: index > 0,
        nextKey: nextKey,
        dragContext: dragContext,
        onToggleExpanded: {
          withAnimation(.easeOut(duration: 0.2)) {
            if model.isExpanded {
              collapsedGroupIDs.insert(model.id)
            } else {
              collapsedGroupIDs.remove(model.id)
            }
          }
        },
        store: store,
        members: {
          let memberIDs = model.members.compactMap(\.repositoryID)
          ForEach(Array(model.members.enumerated()), id: \.element.id) { memberIndex, member in
            if let memberID = member.repositoryID {
              let nextMemberID = memberIDs.indices.contains(memberIndex + 1) ? memberIDs[memberIndex + 1] : nil
              repositoryRowView(
                member,
                hasTopSpacing: memberIndex > 0,
                hotkeyRowIDs: hotkeyRowIDs,
                selectedWorktreeIDs: selectedWorktreeIDs,
                dragContext: dragContext
              )
              .sidebarLayoutDropIndicators(
                top: .group(model.id, before: memberID),
                bottom: nextMemberID == nil ? .group(model.id, before: nil) : nil,
                context: dragContext
              )
              .padding(.leading, Self.groupMemberIndent)
              .sidebarLayoutDropTarget(
                .groupMember(model.id, repositoryID: memberID, nextMemberID: nextMemberID, nextKey: nextKey),
                context: dragContext
              )
            }
          }
        }
      )
      // The container draws the top-level lines; its header and member rows are
      // the drop targets, so the targets do not nest.
      .sidebarLayoutDropIndicators(
        top: .topLevel(before: groupKey),
        bottom: isLast ? .topLevel(before: nil) : nil,
        context: dragContext
      )

    case .repository, .failedRepository:
      if let key = item.topLevelKey {
        repositoryRowView(
          item,
          hasTopSpacing: index > 0,
          hotkeyRowIDs: hotkeyRowIDs,
          selectedWorktreeIDs: selectedWorktreeIDs,
          dragContext: dragContext
        )
        .sidebarLayoutDropIndicators(
          top: .topLevel(before: key),
          bottom: isLast ? .topLevel(before: nil) : nil,
          context: dragContext
        )
        .sidebarLayoutDropTarget(.repository(key: key, nextKey: nextKey), context: dragContext)
      }

    case .listHeader, .archivedWorktrees:
      EmptyView()
    }
  }

  /// One repository or failed-repository row, at the top level or in a group.
  @ViewBuilder
  private func repositoryRowView(
    _ item: SidebarItem,
    hasTopSpacing: Bool,
    hotkeyRowIDs: [Worktree.ID],
    selectedWorktreeIDs: Set<Worktree.ID>,
    dragContext: SidebarLayoutDragContext
  ) -> some View {
    switch item {
    case .repository(let model):
      if let repository = store.state.repositories[id: model.repositoryID] {
        let state = store.state
        let isRepositorySelection = state.selection == .repository(repository.id)
        RepositorySectionView(
          repository: repository,
          hasTopSpacing: hasTopSpacing,
          isDragActive: dragContext.isActive,
          isExpanded: expandedRepoIDs.contains(repository.id),
          isSelected: isRepositorySelection && state.selectedWorkspaceChildID == nil,
          selectedWorkspaceChildID: isRepositorySelection ? state.selectedWorkspaceChildID : nil,
          appearance: repositoryAppearances[repository.id] ?? .empty,
          remoteHost: RemoteProjectHostSummary(location: repository.location, hostProfiles: hostProfiles),
          hotkeyRowIDs: hotkeyRowIDs,
          selectedWorktreeIDs: selectedWorktreeIDs.filter { id in
            repository.worktrees[id: id] != nil || state.pendingWorktree(for: id)?.repositoryID == repository.id
          },
          multiSelectedWorktreeIDs: selectedWorktreeIDs.count > 1 ? selectedWorktreeIDs : [],
          onToggleExpanded: {
            withAnimation(.easeOut(duration: 0.2)) {
              if expandedRepoIDs.contains(repository.id) {
                expandedRepoIDs.remove(repository.id)
              } else {
                expandedRepoIDs.insert(repository.id)
              }
            }
          },
          store: store,
          terminalManager: terminalManager,
          onRepositorySelected: {
            selectRepository(repository)
          }
        )
        .equatable()
        .draggableSidebarItem(
          .repository(model.repositoryID),
          isEnabled: !model.isRemoving,
          context: dragContext
        )
      }

    case .failedRepository(let model):
      FailedRepositoryRow(
        name: model.name,
        path: model.path,
        isGitUnavailable: model.isGitUnavailable,
        hostStatus: model.hostStatus,
        rebind: {
          if case .needsRebind(let hostProfileID) = model.hostStatus {
            store.send(.remoteHostRebindRequested(hostProfileID))
          }
        },
        retry: { store.send(.refreshWorktrees) },
        showFailure: { store.send(.showRepositoryLoadFailure(model.id)) },
        removeRepository: {
          store.send(.repositoryManagement(.requestRemoveFailedRepository(model.id)))
        }
      )
      .padding(.horizontal, 12)
      .overlay(alignment: .top) {
        if hasTopSpacing {
          Rectangle()
            .fill(.secondary)
            .frame(height: 1)
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
        }
      }
      .draggableSidebarItem(
        .repository(model.id),
        isEnabled: model.isReorderable,
        context: dragContext
      )

    case .group, .listHeader, .archivedWorktrees:
      EmptyView()
    }
  }

  private func beginSidebarDrag(_ item: SidebarDragItem) {
    guard draggedSidebarItem == nil else { return }
    draggedSidebarItem = item
    store.send(.worktreeOrdering(.setSidebarDragActive(true)))
  }

  private func endSidebarDrag() {
    targetedSidebarDropDestination = nil
    draggedSidebarItem = nil
    store.send(.worktreeOrdering(.setSidebarDragActive(false)))
  }

  private func selectRepository(_ repository: Repository) {
    if repository.capabilities.supportsWorktrees {
      withAnimation(.easeOut(duration: 0.2)) {
        if expandedRepoIDs.contains(repository.id) {
          expandedRepoIDs.remove(repository.id)
        } else {
          expandedRepoIDs.insert(repository.id)
        }
      }
      sidebarSelections = []
    } else {
      sidebarSelections = [.repository(repository.id)]
      if store.state.isShowingCanvas, Self.repositoryHeaderOpensCanvasTarget(repository) {
        store.send(.focusCanvasRepository(repository.id))
      } else {
        store.send(.selectRepository(repository.id))
        focusTerminalAfterSidebarSelection(worktreeID: store.state.selectedTerminalWorktree?.id)
      }
    }
  }

  @MainActor
  private func revealPendingSidebarWorktree(
    _ pendingSidebarReveal: PendingSidebarReveal?,
    with scrollProxy: ScrollViewProxy
  ) async {
    guard let pendingSidebarReveal else { return }
    // Give SwiftUI time to materialize newly expanded section rows before scrolling.
    await Task.yield()
    await Task.yield()
    withAnimation(.easeOut(duration: 0.2)) {
      scrollProxy.scrollTo(
        pendingSidebarReveal.target, anchor: .center)
    }
    store.send(.consumePendingSidebarReveal(pendingSidebarReveal.id))
  }

  static func expandableRepositoryIDs<Repositories: Sequence>(
    in repositories: Repositories
  ) -> Set<Repository.ID> where Repositories.Element == Repository {
    Set(
      repositories
        .filter { $0.capabilities.supportsWorktrees || $0.isWorkspace }
        .map(\.id)
    )
  }

  /// Repositories of every kind, plain folders included, with at least one open
  /// terminal tab. Group activity needs plain folders (docs-ai 086).
  static func repositoryIDsWithOpenTabs<Repositories: Sequence>(
    in repositories: Repositories,
    terminalManager: WorktreeTerminalManager
  ) -> Set<Repository.ID> where Repositories.Element == Repository {
    Set(
      repositories
        .filter { RepositorySectionView.openTabCount(for: $0, terminalManager: terminalManager) > 0 }
        .map(\.id)
    )
  }

  /// Next action offered by the header toggle, derived purely from the
  /// current expansion state (no stored mode). Cycle from fully collapsed:
  /// Expand Active → Expand All → Collapse All. Expand Active is skipped
  /// when the active set is empty or covers every expandable node, and any
  /// manually mixed state falls back to Collapse All.
  static func repositoryListHeaderAction<Node: Hashable>(
    expandedRepoIDs: Set<Node>,
    expandableRepositoryIDs: Set<Node>,
    activeRepositoryIDs: Set<Node>
  ) -> RepositoryListHeaderAction {
    let expanded = expandedRepoIDs.intersection(expandableRepositoryIDs)
    let active = activeRepositoryIDs.intersection(expandableRepositoryIDs)
    let activeIsProperSubset = !active.isEmpty && active != expandableRepositoryIDs
    if expanded.isEmpty {
      return activeIsProperSubset ? .expandActive : .expandAll
    }
    if activeIsProperSubset, expanded == active {
      return .expandAll
    }
    return .collapseAll
  }

  enum SidebarExpansionNode: Hashable {
    case group(RepositoryGroup.ID)
    case repository(Repository.ID)
  }

  /// The header toggle's view of groups and repositories as one set of
  /// expandable nodes (docs-ai 086). Expansion here is effective: a repository
  /// in a collapsed group does not count as expanded. Actions write own
  /// expansion of both kinds.
  struct SidebarExpansionState {
    let groups: [RepositoryGroup]
    let expandableRepositoryIDs: Set<Repository.ID>
    /// Repositories of every kind with an open tab.
    let activeRepositoryIDs: Set<Repository.ID>
    let expandedRepositoryIDs: Set<Repository.ID>
    let collapsedGroupIDs: Set<RepositoryGroup.ID>

    var groupIDs: Set<RepositoryGroup.ID> { Set(groups.map(\.id)) }

    var activeGroupIDs: Set<RepositoryGroup.ID> {
      Set(groups.filter { $0.repositoryIDs.contains(where: activeRepositoryIDs.contains) }.map(\.id))
    }

    var activeExpandableRepositoryIDs: Set<Repository.ID> {
      activeRepositoryIDs.intersection(expandableRepositoryIDs)
    }

    var headerAction: RepositoryListHeaderAction {
      let hiddenRepositoryIDs = Set(
        groups.filter { collapsedGroupIDs.contains($0.id) }.flatMap(\.repositoryIDs))
      let expandable = nodes(groupIDs: groupIDs, repositoryIDs: expandableRepositoryIDs)
      let expanded = nodes(
        groupIDs: groupIDs.subtracting(collapsedGroupIDs),
        repositoryIDs: expandedRepositoryIDs.subtracting(hiddenRepositoryIDs)
      )
      let active = nodes(groupIDs: activeGroupIDs, repositoryIDs: activeExpandableRepositoryIDs)
      return SidebarListView.repositoryListHeaderAction(
        expandedRepoIDs: expanded,
        expandableRepositoryIDs: expandable,
        activeRepositoryIDs: active
      )
    }

    func applying(
      _ action: RepositoryListHeaderAction
    ) -> (expandedRepositoryIDs: Set<Repository.ID>, collapsedGroupIDs: Set<RepositoryGroup.ID>) {
      switch action {
      case .expandAll:
        return (expandedRepositoryIDs.union(expandableRepositoryIDs), [])
      case .collapseAll:
        return (expandedRepositoryIDs.subtracting(expandableRepositoryIDs), groupIDs)
      case .expandActive:
        return (
          expandedRepositoryIDs.subtracting(expandableRepositoryIDs).union(activeExpandableRepositoryIDs),
          groupIDs.subtracting(activeGroupIDs)
        )
      }
    }

    private func nodes(
      groupIDs: Set<RepositoryGroup.ID>,
      repositoryIDs: Set<Repository.ID>
    ) -> Set<SidebarExpansionNode> {
      Set(groupIDs.map(SidebarExpansionNode.group))
        .union(repositoryIDs.map(SidebarExpansionNode.repository))
    }
  }

  static func selectedWorktreeIDs(in state: RepositoriesFeature.State) -> Set<Worktree.ID> {
    var selectedWorktreeIDs = state.sidebarSelectedWorktreeIDs
    if let selectedWorktreeID = state.selectedWorktreeID {
      selectedWorktreeIDs.insert(selectedWorktreeID)
    }
    return selectedWorktreeIDs
  }

  static func repositoryHeaderOpensCanvasTarget(_ repository: Repository) -> Bool {
    repository.capabilities.supportsRunnableFolderActions
      && !repository.capabilities.supportsWorktrees
  }

  static func activeAgentWorktreeMetadata(
    repositories: IdentifiedArrayOf<Repository>,
    customTitles: [Repository.ID: String],
    repositoryAppearances: [Repository.ID: RepositoryAppearance] = [:]
  ) -> ActiveAgentWorktreeMetadata {
    var repositoryNamesByWorktreeID: [Worktree.ID: String] = [:]
    var branchNamesByWorktreeID: [Worktree.ID: String] = [:]
    var repositoryColorsByWorktreeID: [Worktree.ID: RepositoryColorChoice] = [:]

    for repository in repositories {
      let repositoryName = customTitles[repository.id] ?? repository.name
      let repositoryColor = repositoryAppearances[repository.id]?.color
      if repository.capabilities.supportsRunnableFolderActions
        && !repository.capabilities.supportsWorktrees
      {
        repositoryNamesByWorktreeID[repository.id] = repositoryName
        branchNamesByWorktreeID[repository.id] = repository.name
        if let repositoryColor {
          repositoryColorsByWorktreeID[repository.id] = repositoryColor
        }
      }
      for worktree in repository.worktrees {
        repositoryNamesByWorktreeID[worktree.id] = repositoryName
        branchNamesByWorktreeID[worktree.id] = worktree.name
        if let repositoryColor {
          repositoryColorsByWorktreeID[worktree.id] = repositoryColor
        }
      }
    }

    return ActiveAgentWorktreeMetadata(
      repositoryNamesByWorktreeID: repositoryNamesByWorktreeID,
      branchNamesByWorktreeID: branchNamesByWorktreeID,
      repositoryColorsByWorktreeID: repositoryColorsByWorktreeID
    )
  }

  /// Resolves the repository/branch label shown for each active agent from the directory the
  /// agent actually runs in, rather than the tab's owning worktree.
  static func activeAgentRowDisplays(
    entries: IdentifiedArrayOf<ActiveAgentEntry>,
    repositories: IdentifiedArrayOf<Repository>,
    metadata: ActiveAgentWorktreeMetadata
  ) -> [ActiveAgentEntry.ID: ActiveAgentRowDisplay] {
    // Resolutions are memoized across renders, not just shared within this batch. The index made
    // the *build* side cheap; the lookup still normalizes the queried directory, and that
    // normalization is a filesystem round-trip. This view re-runs whenever an agent's state
    // changes, so re-resolving unchanged directories put N `stat`s plus N symlink walks on the
    // main thread per frame.
    let resolvedWorktreeIDs = WorktreeDirectoryIndexCache.worktreeIDs(
      forWorkingDirectories: entries.compactMap(\.localWorkingDirectory),
      in: repositories
    )
    var displays: [ActiveAgentEntry.ID: ActiveAgentRowDisplay] = [:]
    for entry in entries {
      let resolvedWorktreeID = entry.remoteWorktreeID ?? entry.localWorkingDirectory.flatMap { resolvedWorktreeIDs[$0] }
      displays[entry.id] = activeAgentRowDisplay(
        for: entry,
        repositories: repositories,
        metadata: metadata,
        resolvedWorktreeID: resolvedWorktreeID
      )
    }
    return displays
  }

  /// Three-tier resolution for the displayed name/branch of a single agent:
  /// 1. `workingDirectory` falls inside a known repo/worktree → use it, so the label tracks live
  ///    branch renames through `metadata`.
  /// 2. `workingDirectory` is known but outside every repo → derive a name from its last path
  ///    component (same logic as adding a repository).
  /// 3. `workingDirectory` is unknown → fall back to the surface's owning worktree (legacy behavior).
  /// `directoryIndex` resolves the entry's working directory; passing `nil` builds a throwaway
  /// index for the single lookup. `activeAgentRowDisplays` does not come through here — it resolves
  /// through the memo in `WorktreeDirectoryIndexCache` and calls the `resolvedWorktreeID` overload.
  static func activeAgentRowDisplay(
    for entry: ActiveAgentEntry,
    repositories: IdentifiedArrayOf<Repository>,
    metadata: ActiveAgentWorktreeMetadata,
    directoryIndex: WorktreeDirectoryIndex? = nil
  ) -> ActiveAgentRowDisplay {
    // A remote agent's directory is on its host: only its own remote folder can hold it.
    let resolvedWorktreeID =
      entry.remoteWorktreeID
      ?? entry.localWorkingDirectory.flatMap { workingDirectory in
        (directoryIndex ?? WorktreeDirectoryIndex(repositories: repositories))
          .worktreeID(forWorkingDirectory: workingDirectory)
      }
    return activeAgentRowDisplay(
      for: entry,
      repositories: repositories,
      metadata: metadata,
      resolvedWorktreeID: resolvedWorktreeID
    )
  }

  /// Builds the display from an already-resolved owning worktree, so a caller that resolves in
  /// bulk pays the directory normalization once per directory instead of once per row.
  static func activeAgentRowDisplay(
    for entry: ActiveAgentEntry,
    repositories: IdentifiedArrayOf<Repository>,
    metadata: ActiveAgentWorktreeMetadata,
    resolvedWorktreeID: Worktree.ID?
  ) -> ActiveAgentRowDisplay {
    if let workingDirectory = entry.workingDirectory {
      if let key = resolvedWorktreeID {
        let fallbackName = workingDirectory.lastPathComponent
        return ActiveAgentRowDisplay(
          repositoryName: metadata.repositoryNamesByWorktreeID[key] ?? fallbackName,
          branchName: metadata.branchNamesByWorktreeID[key] ?? fallbackName,
          color: metadata.repositoryColorsByWorktreeID[key],
          directory: workingDirectory
        )
      }
      let name = Repository.name(for: workingDirectory)
      return ActiveAgentRowDisplay(
        repositoryName: name,
        branchName: name,
        color: nil,
        directory: workingDirectory
      )
    }
    return ActiveAgentRowDisplay(
      repositoryName: metadata.repositoryNamesByWorktreeID[entry.worktreeID] ?? entry.worktreeName,
      branchName: metadata.branchNamesByWorktreeID[entry.worktreeID] ?? entry.worktreeName,
      color: metadata.repositoryColorsByWorktreeID[entry.worktreeID],
      directory: directory(forWorktreeID: entry.worktreeID, in: repositories)
    )
  }

  /// Finds the most specific repo/worktree whose directory contains `workingDirectory`. Plain
  /// folders are keyed by their repository id (matching `activeAgentWorktreeMetadata`); git repos
  /// are matched through their worktrees (the main worktree covers the repo root). When nested
  /// directories both match (e.g. a worktree inside a repo), the deepest one wins.
  static func resolveWorktreeID(
    forWorkingDirectory workingDirectory: URL,
    in repositories: IdentifiedArrayOf<Repository>
  ) -> Worktree.ID? {
    WorktreeDirectoryIndex(repositories: repositories)
      .worktreeID(forWorkingDirectory: workingDirectory)
  }

  /// Directory of the surface's owning worktree, used when the agent hasn't
  /// reported a working directory. Plain folders are keyed by repository id.
  static func directory(
    forWorktreeID worktreeID: Worktree.ID,
    in repositories: IdentifiedArrayOf<Repository>
  ) -> URL? {
    for repository in repositories {
      if let worktree = repository.worktrees[id: worktreeID] {
        return worktree.localURL
      }
    }
    guard let repository = repositories[id: worktreeID],
      repository.capabilities.supportsRunnableFolderActions
    else { return nil }
    return repository.localURL
  }
}

/// Header expand/collapse toggle as its own leaf view: deriving the offered
/// action needs per-repository open-tab counts, and this split keeps the
/// `WorktreeTerminalManager` read out of `SidebarListView.body` (same
/// isolation rationale as `RepoHeaderTabCountBadge`).
private struct RepositoryListHeaderToggle: View {
  let repositories: IdentifiedArrayOf<Repository>
  let groups: [RepositoryGroup]
  let expandableRepositoryIDs: Set<Repository.ID>
  @Binding var expandedRepoIDs: Set<Repository.ID>
  @Binding var collapsedGroupIDs: Set<RepositoryGroup.ID>
  let terminalManager: WorktreeTerminalManager

  var body: some View {
    let state = SidebarListView.SidebarExpansionState(
      groups: groups,
      expandableRepositoryIDs: expandableRepositoryIDs,
      activeRepositoryIDs: SidebarListView.repositoryIDsWithOpenTabs(
        in: repositories,
        terminalManager: terminalManager
      ),
      expandedRepositoryIDs: expandedRepoIDs,
      collapsedGroupIDs: collapsedGroupIDs
    )
    let action = state.headerAction
    Button {
      withAnimation(.easeOut(duration: 0.2)) {
        let result = state.applying(action)
        expandedRepoIDs = result.expandedRepositoryIDs
        collapsedGroupIDs = result.collapsedGroupIDs
      }
    } label: {
      Label(action.title, systemImage: action.systemImageName)
        .labelStyle(.iconOnly)
        .frame(width: 20, height: 20)
        .rotationEffect(action.rotation)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .foregroundStyle(.secondary)
    .help(action.helpText)
  }
}

struct ActiveAgentWorktreeMetadata: Equatable {
  let repositoryNamesByWorktreeID: [Worktree.ID: String]
  let branchNamesByWorktreeID: [Worktree.ID: String]
  let repositoryColorsByWorktreeID: [Worktree.ID: RepositoryColorChoice]
}

struct ActiveAgentRowDisplay: Equatable {
  let repositoryName: String
  let branchName: String
  let color: RepositoryColorChoice?
  /// The directory the agent runs in (or its owning worktree's directory as a
  /// fallback); drives the context menu's Copy Path / Reveal in Finder.
  let directory: URL?
}

// MARK: - Previews

#if DEBUG
  @MainActor
  private struct SidebarLayoutPreview: View {
    @State private var expandedRepoIDs: Set<Repository.ID>
    @State private var collapsedGroupIDs: Set<RepositoryGroup.ID> = []
    @State private var sidebarSelections: Set<SidebarSelection> = []
    private let store: StoreOf<RepositoriesFeature>
    private let terminalManager: WorktreeTerminalManager = .preview

    init() {
      let state = Self.mockState
      _expandedRepoIDs = State(initialValue: Set(state.repositories.map(\.id)))
      store = Store(initialState: state) { EmptyReducer() }
    }

    var body: some View {
      SidebarListView(
        store: store,
        expandedRepoIDs: $expandedRepoIDs,
        collapsedGroupIDs: $collapsedGroupIDs,
        sidebarSelections: $sidebarSelections,
        terminalManager: terminalManager
      )
      .environment(CommandKeyObserver())
      .frame(width: 320, height: 500)
    }

    private static var mockState: RepositoriesFeature.State {
      let repo1Root = URL(fileURLWithPath: "/tmp/prowl")
      let repo1Worktrees: IdentifiedArrayOf<Worktree> = [
        Worktree(
          id: repo1Root.path, name: "main", detail: ".",
          workingDirectory: repo1Root, repositoryRootURL: repo1Root
        ),
        Worktree(
          id: "/tmp/wt/sidebar", name: "feature/sidebar-redesign", detail: "/tmp/wt/sidebar",
          workingDirectory: URL(fileURLWithPath: "/tmp/wt/sidebar"), repositoryRootURL: repo1Root
        ),
        Worktree(
          id: "/tmp/wt/auth", name: "feature/auth", detail: "/tmp/wt/auth",
          workingDirectory: URL(fileURLWithPath: "/tmp/wt/auth"), repositoryRootURL: repo1Root
        ),
        Worktree(
          id: "/tmp/wt/crash", name: "fix/crash", detail: "/tmp/wt/crash",
          workingDirectory: URL(fileURLWithPath: "/tmp/wt/crash"), repositoryRootURL: repo1Root
        ),
      ]
      let repo1 = Repository(
        id: repo1Root.path, rootURL: repo1Root, name: "prowl", worktrees: repo1Worktrees
      )

      let repo2Root = URL(fileURLWithPath: "/tmp/ghostty")
      let repo2Worktrees: IdentifiedArrayOf<Worktree> = [
        Worktree(
          id: repo2Root.path, name: "main", detail: ".",
          workingDirectory: repo2Root, repositoryRootURL: repo2Root
        ),
        Worktree(
          id: "/tmp/wt/renderer", name: "feature/renderer", detail: "/tmp/wt/renderer",
          workingDirectory: URL(fileURLWithPath: "/tmp/wt/renderer"), repositoryRootURL: repo2Root
        ),
      ]
      let repo2 = Repository(
        id: repo2Root.path, rootURL: repo2Root, name: "ghostty", worktrees: repo2Worktrees
      )

      var state = RepositoriesFeature.State()
      state.repositories = [repo1, repo2]
      state.pinnedWorktreeIDs = ["/tmp/wt/auth"]
      state.worktreeInfoByID = [
        "/tmp/wt/sidebar": WorktreeInfoEntry(addedLines: 120, removedLines: 45, pullRequest: nil)
      ]
      return state
    }
  }

  #Preview("Sidebar Layout") {
    SidebarLayoutPreview()
  }
#endif
