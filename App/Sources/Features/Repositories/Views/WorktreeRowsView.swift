import AppKit
import ComposableArchitecture
import SwiftUI

struct WorktreeRowsView: View {
  let repository: Repository
  let isExpanded: Bool
  /// The worktree rows of all visible repositories, in sidebar order: the index is the
  /// selection shortcut.
  let hotkeyRowIDs: [Worktree.ID]
  /// The selected worktrees of this repository.
  let selectedWorktreeIDs: Set<Worktree.ID>
  /// All selected worktrees when more than one is selected, else empty. The row menus act
  /// on all of them.
  let multiSelectedWorktreeIDs: Set<Worktree.ID>
  @Bindable var store: StoreOf<RepositoriesFeature>
  let terminalManager: WorktreeTerminalManager
  @Environment(CommandKeyObserver.self) private var commandKeyObserver
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.resolvedKeybindings) private var resolvedKeybindings
  @State private var draggingWorktreeIDs: Set<Worktree.ID> = []
  @State private var hoveredWorktreeID: Worktree.ID?
  @State private var contextMenuHighlightedWorktreeID: Worktree.ID?
  @State private var targetedPinnedDropDestination: Int?
  @State private var targetedUnpinnedDropDestination: Int?

  var body: some View {
    if isExpanded {
      expandedRowsView
    }
  }

  private var expandedRowsView: some View {
    let state = store.state
    let sections = state.worktreeRowSections(in: repository, keepingVisible: selectedWorktreeIDs)
    let isRepositoryRemoving = state.isRemovingRepository(repository)
    let isSidebarDragActive = state.isSidebarDragActive
    let shortcutHintTextByID = Dictionary(
      hotkeyRowIDs.enumerated().compactMap { index, rowID -> (Worktree.ID, String)? in
        guard let text = worktreeShortcutHint(for: index) else { return nil }
        return (rowID, text)
      },
      uniquingKeysWith: { first, _ in first }
    )
    let shortcutHints = WorktreeShortcutHints(
      textByID: shortcutHintTextByID,
      isVisible: commandKeyObserver.isPressed
    )
    let isShowingAll = state.isShowingAllWorktrees(in: repository.id)
    let rowIDs = sections.visibleRows(isShowingAll: isShowingAll).map(\.id)
    return rowsGroup(
      sections: sections,
      isShowingAll: isShowingAll,
      isRepositoryRemoving: isRepositoryRemoving,
      shortcutHints: shortcutHints
    )
    .animation(isSidebarDragActive ? nil : .easeOut(duration: 0.2), value: rowIDs)
    .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
      contextMenuHighlightedWorktreeID = nil
    }
  }

  @ViewBuilder
  private func rowsGroup(
    sections: WorktreeRowSections,
    isShowingAll: Bool,
    isRepositoryRemoving: Bool,
    shortcutHints: WorktreeShortcutHints
  ) -> some View {
    if let row = sections.main {
      rowView(
        row,
        isRepositoryRemoving: isRepositoryRemoving,
        moveDisabled: true,
        shortcutHint: shortcutHints.display(for: row.id)
      )
      SidebarMissionRowsView(worktreeID: row.id, store: store)
    }
    movableRowsGroup(
      rows: sections.pinned,
      section: .pinned,
      targetedDestination: $targetedPinnedDropDestination,
      isRepositoryRemoving: isRepositoryRemoving,
      shortcutHints: shortcutHints
    )
    ForEach(sections.pending) { row in
      rowView(
        row,
        isRepositoryRemoving: isRepositoryRemoving,
        moveDisabled: true,
        shortcutHint: shortcutHints.display(for: row.id)
      )
    }
    movableRowsGroup(
      rows: sections.visibleUnpinned(isShowingAll: isShowingAll),
      section: .unpinned,
      targetedDestination: $targetedUnpinnedDropDestination,
      isRepositoryRemoving: isRepositoryRemoving,
      shortcutHints: shortcutHints
    )
    if let footer = sections.footer(isShowingAll: isShowingAll) {
      worktreeListFooter(footer)
    }
  }

  /// "Show N More" or "Show Less" below the rows, set in from the leading edge so that it
  /// lines up with the worktree names rather than reading as another worktree.
  private func worktreeListFooter(_ footer: WorktreeListFooter) -> some View {
    let title: Text
    let help: String
    let isEnabled: Bool
    switch footer {
    case .showMore(let count):
      title = Text("Show \(count) More")
      help = String(localized: "Show the worktrees with no open tab")
      isEnabled = true
    case .showLess(let enabled):
      title = Text("Show Less")
      help =
        enabled
        ? String(localized: "Hide the worktrees with no open tab")
        : String(localized: "Every worktree has an open tab")
      isEnabled = enabled
    }
    return Button {
      _ = withAnimation(.easeOut(duration: 0.2)) {
        store.send(.toggleShowAllWorktrees(repository.id))
      }
    } label: {
      title
        .font(.subheadline)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .foregroundStyle(.secondary)
    .disabled(!isEnabled)
    .help(help)
    .padding(.leading, 38)
    .padding(.trailing, 8)
    .padding(.vertical, 4)
  }

  @ViewBuilder
  private func movableRowsGroup(
    rows: [WorktreeRowModel],
    section: SidebarWorktreeSection,
    targetedDestination: Binding<Int?>,
    isRepositoryRemoving: Bool,
    shortcutHints: WorktreeShortcutHints
  ) -> some View {
    let rowIDs = rows.map(\.id)
    let isWorktreeDragActive = !draggingWorktreeIDs.isEmpty
    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
      rowView(
        row,
        isRepositoryRemoving: isRepositoryRemoving,
        moveDisabled: isRepositoryRemoving || row.isDeleting || row.isArchiving,
        shortcutHint: shortcutHints.display(for: row.id)
      )
      .worktreeDropTarget(
        index: index,
        rowIDs: rowIDs,
        isEnabled: isWorktreeDragActive,
        targetedDestination: targetedDestination,
        actions: SidebarDropTargetActions(
          draggedItemID: draggingWorktreeIDs.first,
          onDrop: { offsets, destination in
            moveWorktrees(section: section, offsets: offsets, destination: destination)
          },
          onDragEnded: endWorktreeDrag
        )
      )
      SidebarMissionRowsView(worktreeID: row.id, store: store)
    }
  }

  private func rowView(
    _ row: WorktreeRowModel,
    isRepositoryRemoving: Bool,
    moveDisabled: Bool,
    shortcutHint: WorktreeShortcutHintDisplay
  ) -> some View {
    let isWorktreeDragActive = !draggingWorktreeIDs.isEmpty
    let isSelected = selectedWorktreeIDs.contains(row.id)
    let inputs = RowInputs(
      row: row,
      isRepositoryRemoving: isRepositoryRemoving,
      moveDisabled: moveDisabled,
      shortcutHint: shortcutHint,
      isSelected: isSelected,
      isHovered: !isWorktreeDragActive && hoveredWorktreeID == row.id,
      isContextMenuHighlighted: contextMenuHighlightedWorktreeID == row.id && !isSelected,
      isWorktreeDragActive: isWorktreeDragActive,
      supportsCodeHost: repository.capabilities.supportsCodeHost,
      renameBranchHelpText: AppShortcuts.helpText(
        title: "Rename branch",
        commandID: AppShortcuts.CommandID.renameBranch,
        in: resolvedKeybindings
      ),
      colorScheme: colorScheme,
      hotkeyRowIDs: hotkeyRowIDs,
      multiSelectedWorktreeIDs: multiSelectedWorktreeIDs
    )
    // Without this, each selection or hover change would build every row of the repository
    // and its menu again.
    return EquatableContent(inputs) { inputs in
      rowContent(inputs)
    }
    .equatable()
  }

  /// The row for `inputs`. It runs in the body of `EquatableContent`, so the terminal and
  /// store state that it reads invalidates only this row. The actions read the current state
  /// when they run.
  @ViewBuilder
  private func rowContent(_ inputs: RowInputs) -> some View {
    let row = inputs.row
    let config = rowConfig(for: inputs)
    let baseRow = worktreeRowView(inputs, config: config)
      .disabled(inputs.isRepositoryRemoving)
      .contentShape(.dragPreview, .rect)
      .contentShape(.interaction, .rect)
      .contentShape(Rectangle())
    Group {
      if row.isRemovable, let worktree = store.state.worktree(for: row.id), !inputs.isRepositoryRemoving {
        baseRow
          .overlay {
            ContextMenuActivationOverlay {
              scheduleContextMenuHighlight(for: row.id)
            }
          }
          .contextMenu {
            rowContextMenu(worktree: worktree, inputs: inputs)
          }
      } else {
        baseRow
      }
    }
    .onTapGesture {
      selectWorktreeRow(row.id)
    }
    .accessibilityAddTraits(.isButton)
    .draggableWorktree(
      id: row.id,
      isEnabled: !inputs.moveDisabled,
      beginDrag: {
        draggingWorktreeIDs = [row.id]
        store.send(.worktreeOrdering(.setSidebarDragActive(true)))
      }
    )
    .environment(\.colorScheme, inputs.colorScheme)
    .preferredColorScheme(inputs.colorScheme)
    .onHover { hovering in
      if hovering {
        hoveredWorktreeID = row.id
      } else if hoveredWorktreeID == row.id {
        hoveredWorktreeID = nil
      }
    }
    .onDragSessionUpdated { session in
      // Data transfer can finish before the drag becomes active on macOS.
      let didEnd =
        if case .ended = session.phase {
          true
        } else {
          false
        }
      handleWorktreeDragSession(
        draggedIDs: Set(session.draggedItemIDs(for: Worktree.ID.self)),
        didEnd: didEnd
      )
    }
  }

  private func rowConfig(for inputs: RowInputs) -> WorktreeRowViewConfig {
    let row = inputs.row
    let isWorktreeDragActive = inputs.isWorktreeDragActive
    let shortcutHint = inputs.shortcutHint
    let displayName =
      if row.isDeleting {
        "\(row.name) (deleting...)"
      } else if row.isArchiving {
        "\(row.name) (archiving...)"
      } else {
        row.name
      }
    let showsNotificationIndicator = terminalManager.hasUnseenNotifications(for: row.id)
    let notifications = terminalManager.stateIfExists(for: row.id)?.notifications ?? []
    let canShowRowActions = row.isRemovable && !inputs.isRepositoryRemoving && !isWorktreeDragActive
    let diffUnavailableReason = diffUnavailableReason(for: row.id)
    return WorktreeRowViewConfig(
      displayName: displayName,
      worktreeName: worktreeName(for: row),
      isHovered: inputs.isHovered,
      showsNotificationIndicator: !isWorktreeDragActive && showsNotificationIndicator,
      notifications: isWorktreeDragActive ? [] : notifications,
      onFocusNotification: focusNotificationHandler(for: row.id),
      shortcutHint: shortcutHint.text,
      showsShortcutHint: shortcutHint.isVisible,
      pinAction: canShowRowActions && !row.isMainWorktree ? { togglePin(for: row.id, isPinned: row.isPinned) } : nil,
      archiveAction: canShowRowActions && !row.isMainWorktree ? { archiveWorktree(row.id) } : nil,
      onDiffTap: diffUnavailableReason == nil ? diffTapHandler(for: row.id) : nil,
      diffUnavailableReason: diffUnavailableReason,
      onStopRunScript: stopRunScriptHandler(for: row.id),
      moveDisabled: inputs.moveDisabled,
    )
  }

  private func focusNotificationHandler(for worktreeID: Worktree.ID) -> (WorktreeTerminalNotification) -> Void {
    { notification in
      guard let terminalState = terminalManager.stateIfExists(for: worktreeID) else {
        return
      }
      _ = terminalState.focusSurface(id: notification.surfaceId)
    }
  }

  private func diffTapHandler(for worktreeID: Worktree.ID) -> (() -> Void)? {
    {
      store.send(.delegate(.showDiff(.worktree(worktreeID))))
    }
  }

  /// Why a worktree has no diff: a remote folder (docs-ai 084 A4b). A worktree ID is its
  /// encoded location.
  private func diffUnavailableReason(for worktreeID: Worktree.ID) -> String? {
    RepositoryLocation(id: worktreeID)?.availability(of: .diff).unavailableReason?.message
  }

  private func stopRunScriptHandler(for worktreeID: Worktree.ID) -> (() -> Void)? {
    terminalManager.isRunScriptRunning(for: worktreeID)
      ? { _ = terminalManager.stateIfExists(for: worktreeID)?.stopRunScript() }
      : nil
  }

  private func handleWorktreeDragSession(
    draggedIDs: Set<Worktree.ID>,
    didEnd: Bool
  ) {
    if didEnd {
      endWorktreeDrag()
      return
    }
    if !draggedIDs.isEmpty, draggedIDs != draggingWorktreeIDs {
      draggingWorktreeIDs = draggedIDs
    }
  }

  private func selectWorktreeRow(_ worktreeID: Worktree.ID) {
    if commandKeyObserver.isPressed {
      // This view has only its own repository's selection; the toggle keeps the others.
      var nextSelection = SidebarListView.selectedWorktreeIDs(in: store.state)
      if nextSelection.contains(worktreeID) {
        nextSelection.remove(worktreeID)
      } else {
        nextSelection.insert(worktreeID)
      }
      guard !nextSelection.isEmpty else {
        store.send(.selectWorktree(nil))
        return
      }
      let primarySelection =
        hotkeyRowIDs.first(where: nextSelection.contains)
        ?? nextSelection.first
      store.send(.selectWorktree(primarySelection, focusTerminal: false))
      store.send(.setSidebarSelectedWorktreeIDs(nextSelection))
      return
    }

    if store.state.isShowingCanvas {
      store.send(.focusCanvasWorktree(worktreeID))
    } else {
      store.send(.selectWorktree(worktreeID, focusTerminal: true))
      focusTerminalAfterSelection(worktreeID: worktreeID)
    }
  }

  private func newTerminalTab(for row: WorktreeRowModel) {
    let tabCount = terminalManager.stateIfExists(for: row.id)?.tabManager.tabs.count ?? 0
    guard tabCount > 0 else {
      // Opening a worktree that has no tabs already creates its first tab at
      // the worktree root (running the repo setup script); reuse that flow so
      // the context menu doesn't race `ensureInitialTab` into a second tab.
      openWorktree(row.id)
      return
    }
    store.send(.newTerminalTab(row.id))
  }

  private func openWorktree(_ worktreeID: Worktree.ID) {
    if store.state.isShowingCanvas {
      store.send(.focusCanvasWorktree(worktreeID))
    } else {
      store.send(.selectWorktree(worktreeID, focusTerminal: true))
      focusTerminalAfterSelection(worktreeID: worktreeID)
    }
  }

  private func focusTerminalAfterSelection(worktreeID: Worktree.ID) {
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

  private func endWorktreeDrag() {
    draggingWorktreeIDs = []
    targetedPinnedDropDestination = nil
    targetedUnpinnedDropDestination = nil
    store.send(.worktreeOrdering(.setSidebarDragActive(false)))
  }

  private func moveWorktrees(
    section: SidebarWorktreeSection,
    offsets: IndexSet,
    destination: Int
  ) {
    switch section {
    case .pinned:
      store.send(.worktreeOrdering(.pinnedWorktreesMoved(repositoryID: repository.id, offsets, destination)))
    case .unpinned:
      // A collapsed list hides rows between the visible ones, so the move maps back to
      // the full order.
      guard
        let move = store.state.fullUnpinnedOrderMove(
          in: repository,
          offsets: offsets,
          destination: destination
        )
      else { return }
      store.send(
        .worktreeOrdering(
          .unpinnedWorktreesMoved(repositoryID: repository.id, move.offsets, move.destination)
        )
      )
    }
  }

  private struct WorktreeRowViewConfig {
    let displayName: String
    let worktreeName: String
    let isHovered: Bool
    let showsNotificationIndicator: Bool
    let notifications: [WorktreeTerminalNotification]
    let onFocusNotification: (WorktreeTerminalNotification) -> Void
    let shortcutHint: String?
    let showsShortcutHint: Bool
    let pinAction: (() -> Void)?
    let archiveAction: (() -> Void)?
    let onDiffTap: (() -> Void)?
    let diffUnavailableReason: String?
    let onStopRunScript: (() -> Void)?
    let moveDisabled: Bool
  }

  /// Every value that a row reads from this view. A row evaluates its body again only when
  /// these change, or when the terminal or store state that the row reads itself changes.
  private struct RowInputs: Equatable {
    let row: WorktreeRowModel
    let isRepositoryRemoving: Bool
    let moveDisabled: Bool
    let shortcutHint: WorktreeShortcutHintDisplay
    let isSelected: Bool
    let isHovered: Bool
    let isContextMenuHighlighted: Bool
    let isWorktreeDragActive: Bool
    let supportsCodeHost: Bool
    let renameBranchHelpText: String
    let colorScheme: ColorScheme
    /// The click actions use these, so a row with older values must not stay.
    let hotkeyRowIDs: [Worktree.ID]
    let multiSelectedWorktreeIDs: Set<Worktree.ID>
  }

  private struct WorktreeShortcutHints {
    let textByID: [Worktree.ID: String]
    let isVisible: Bool

    func display(for worktreeID: Worktree.ID) -> WorktreeShortcutHintDisplay {
      WorktreeShortcutHintDisplay(text: textByID[worktreeID], isVisible: isVisible)
    }
  }

  private struct WorktreeShortcutHintDisplay: Equatable {
    let text: String?
    let isVisible: Bool
  }

  private func worktreeRowView(_ inputs: RowInputs, config: WorktreeRowViewConfig) -> some View {
    let row = inputs.row
    let isSelected = inputs.isSelected
    let showsContextMenuHighlight = inputs.isContextMenuHighlighted
    let taskStatus = terminalManager.taskStatus(for: row.id)
    let hasBlockedAgent = terminalManager.hasBlockedAgent(for: row.id)
    let hasBusyAgent = terminalManager.hasBusyAgent(for: row.id)
    let isRunScriptRunning = terminalManager.isRunScriptRunning(for: row.id)
    let isWorktreeDragActive = inputs.isWorktreeDragActive
    return WorktreeRow(
      name: config.displayName,
      worktreeName: config.worktreeName,
      info: row.info,
      tabCountBadge: WorktreeTabCountBadge(worktreeID: row.id, terminalManager: terminalManager),
      showsPullRequestInfo: !isWorktreeDragActive,
      showsChangeCounts: store.showSidebarChangeCounts,
      isHovered: config.isHovered,
      isPinned: row.isPinned,
      isMainWorktree: row.isMainWorktree,
      isLoading: row.isPending || row.isArchiving || row.isDeleting,
      taskStatus: taskStatus,
      hasBlockedAgent: hasBlockedAgent,
      hasBusyAgent: hasBusyAgent,
      missionAlert: store.missions.alert(in: row.id),
      isRunScriptRunning: isRunScriptRunning,
      showsNotificationIndicator: config.showsNotificationIndicator,
      notifications: config.notifications,
      onFocusNotification: config.onFocusNotification,
      shortcutHint: config.shortcutHint,
      showsShortcutHint: config.showsShortcutHint,
      pinAction: config.pinAction,
      isSelected: isSelected,
      archiveAction: config.archiveAction,
      onDiffTap: config.onDiffTap,
      diffUnavailableReason: config.diffUnavailableReason,
      onStopRunScript: config.onStopRunScript,
    )
    .tag(SidebarSelection.worktree(row.id))
    .id(SidebarScrollID.worktree(row.id))
    .typeSelectEquivalent("")
    .padding(.leading, 14)
    .padding(.trailing, 8)
    .background {
      if isSelected {
        RoundedRectangle(cornerRadius: 8)
          .fill(Color.accentColor.opacity(0.18))
          .padding(.horizontal, 6)
      }
    }
    .overlay {
      if showsContextMenuHighlight {
        RoundedRectangle(cornerRadius: 8)
          .stroke(Color.accentColor, lineWidth: 1)
          .padding(.horizontal, 6)
      }
    }
    .padding(.vertical, 2)
    .transition(.opacity)
    .moveDisabled(config.moveDisabled)
  }

  private func scheduleContextMenuHighlight(for worktreeID: Worktree.ID) {
    guard !selectedWorktreeIDs.contains(worktreeID) else { return }
    Task { @MainActor in
      contextMenuHighlightedWorktreeID = worktreeID
    }
  }

  @ViewBuilder
  private func pathContextMenuItems(for worktree: Worktree) -> some View {
    Button("Copy Path") {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(worktree.location.displayPath, forType: .string)
    }
    // Finder shows folders on this Mac only (docs-ai 084 A4b).
    let finderReason = worktree.availability(of: .finder).unavailableReason?.message
    Button("Reveal in Finder") {
      guard let worktreeDirectory = worktree.localURL else { return }
      NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: worktreeDirectory.path)
    }
    .disabled(finderReason != nil)
    .help(finderReason ?? String(localized: "Reveal this worktree in Finder"))
  }

  /// `.openOnCodeHost` opens the PR when one is known and falls back to the
  /// repository page, the same as the toolbar button and its shortcut.
  @ViewBuilder
  private func codeHostContextMenuItem(for row: WorktreeRowModel, supportsCodeHost: Bool) -> some View {
    if row.info?.pullRequest != nil {
      Button("Open Pull Request") {
        store.send(.githubIntegration(.pullRequestAction(row.id, .openOnCodeHost)))
      }
      .help("Open this worktree's pull request on the code host")
    } else if supportsCodeHost {
      let codeHost = store.state.codeHost(for: repository.id)
      Button("Open Repository on \(codeHost.displayName)") {
        store.send(.githubIntegration(.pullRequestAction(row.id, .openOnCodeHost)))
      }
      .help("Open this repository's page on the code host")
    }
  }

  @ViewBuilder
  private func rowContextMenu(worktree: Worktree, inputs: RowInputs) -> some View {
    let row = inputs.row
    let deleteShortcut = KeyboardShortcut(.delete, modifiers: [.command, .shift]).display
    let contextRows = contextActionRows(for: row, multiSelectedWorktreeIDs: inputs.multiSelectedWorktreeIDs)
    let isBulkSelection = contextRows.count > 1
    let archiveTargets =
      contextRows
      .filter { !$0.isMainWorktree }
      .map {
        RepositoriesFeature.ArchiveWorktreeTarget(
          worktreeID: $0.id,
          repositoryID: $0.repositoryID
        )
      }
    let deleteTargets =
      contextRows
      .filter { !$0.isMainWorktree }
      .map {
        RepositoriesFeature.DeleteWorktreeTarget(
          worktreeID: $0.id,
          repositoryID: $0.repositoryID
        )
      }
    let archiveTitle =
      isBulkSelection
      ? String(localized: "Archive Selected Worktrees")
      : String(localized: "Archive Worktree")
    let deleteTitle =
      isBulkSelection
      ? String(localized: "Delete Selected Worktrees (\(deleteShortcut))")
      : String(localized: "Delete Worktree (\(deleteShortcut))")
    let tabCount = terminalManager.stateIfExists(for: row.id)?.tabManager.tabs.count ?? 0
    let terminalReason = worktree.availability(of: .terminalTab).unavailableReason?.message
    Button("New Terminal Tab") {
      newTerminalTab(for: row)
    }
    .disabled(terminalReason != nil)
    .help(terminalReason ?? String(localized: "Open a new terminal tab at this worktree's root"))
    if let stopRunScript = stopRunScriptHandler(for: row.id) {
      Button("Stop Running Script") {
        stopRunScript()
      }
      .help("Stop the run script Prowl is tracking for this worktree")
    }
    if !row.isMainWorktree {
      Divider()
      if row.isPinned {
        Button("Unpin") {
          togglePin(for: worktree.id, isPinned: true)
        }
        .help("Unpin")
      } else {
        Button("Pin to top") {
          togglePin(for: worktree.id, isPinned: false)
        }
        .help("Pin to top")
      }
    }
    Divider()
    pathContextMenuItems(for: worktree)
    Button("Copy Branch Name") {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(row.name, forType: .string)
    }
    renameBranchContextMenuItem(for: row, isBulkSelection: isBulkSelection, helpText: inputs.renameBranchHelpText)
    codeHostContextMenuItem(for: row, supportsCodeHost: inputs.supportsCodeHost)
    Divider()
    let diffReason = worktree.availability(of: .diff).unavailableReason?.message
    Button("Show Diff") {
      store.send(.delegate(.showDiff(.worktree(worktree.id))))
    }
    .disabled(diffReason != nil)
    .help(diffReason ?? String(localized: "Show uncommitted changes for this worktree"))
    Button("Show Outgoing Changes") {
      store.send(.delegate(.showOutgoingChanges(.worktree(worktree.id))))
    }
    .disabled(diffReason != nil)
    .help(diffReason ?? String(localized: "Show committed changes relative to this worktree's base"))
    Divider()
    Button("Close All Tabs") {
      terminalManager.stateIfExists(for: row.id)?.closeAllTabs()
    }
    .help("Close all terminal tabs in this worktree; the worktree itself stays")
    .disabled(tabCount == 0)
    closeMissionsContextMenuItem(for: contextRows)
    if !row.isMainWorktree || isBulkSelection {
      Button(archiveTitle) {
        archiveWorktrees(archiveTargets)
      }
      .help(archiveTitle)
      .disabled(archiveTargets.isEmpty)
      Button(deleteTitle, role: .destructive) {
        deleteWorktrees(deleteTargets)
      }
      .help(deleteTitle)
      .disabled(deleteTargets.isEmpty)
    }
  }

  @ViewBuilder
  private func closeMissionsContextMenuItem(for rows: [WorktreeRowModel]) -> some View {
    // The store of the Missions is not observable. A start and a close change the tabs or this state.
    let isListOpen = store.missionProtection != nil
    let ids = rows.map(\.id).filter { (try? terminalManager.missions?.missions(using: $0))?.isEmpty == false }
    if !ids.isEmpty {
      Button("Close Missions…") {
        store.send(.worktreeLifecycle(.requestCloseWorktreeMissions(ids)))
      }
      .help("Close the Missions that use this worktree, with their panes; the worktree itself stays")
      .disabled(isListOpen)
    }
  }

  @ViewBuilder
  private func renameBranchContextMenuItem(
    for row: WorktreeRowModel,
    isBulkSelection: Bool,
    helpText: String
  ) -> some View {
    if !isBulkSelection {
      Button("Rename Branch…") {
        store.send(.requestRenameBranchPrompt(row.id))
      }
      .help(helpText)
    }
  }

  private func worktreeShortcutHint(for index: Int?) -> String? {
    guard let index else { return nil }
    return AppShortcuts.worktreeSelectionDisplay(at: index, in: resolvedKeybindings)
  }

  private func togglePin(for worktreeID: Worktree.ID, isPinned: Bool) {
    _ = withAnimation(.easeOut(duration: 0.2)) {
      if isPinned {
        store.send(.worktreeOrdering(.unpinWorktree(worktreeID)))
      } else {
        store.send(.worktreeOrdering(.pinWorktree(worktreeID)))
      }
    }
  }

  private func archiveWorktree(_ worktreeID: Worktree.ID) {
    store.send(.worktreeLifecycle(.requestArchiveWorktree(worktreeID, repository.id)))
  }

  private func contextActionRows(
    for row: WorktreeRowModel,
    multiSelectedWorktreeIDs: Set<Worktree.ID>
  ) -> [WorktreeRowModel] {
    guard multiSelectedWorktreeIDs.contains(row.id) else {
      return [row]
    }
    let rows = multiSelectedWorktreeIDs.compactMap { store.state.selectedRow(for: $0) }
    return rows.isEmpty ? [row] : rows
  }

  private func archiveWorktrees(_ targets: [RepositoriesFeature.ArchiveWorktreeTarget]) {
    guard !targets.isEmpty else { return }
    if targets.count == 1, let target = targets.first {
      store.send(.worktreeLifecycle(.requestArchiveWorktree(target.worktreeID, target.repositoryID)))
    } else {
      store.send(.worktreeLifecycle(.requestArchiveWorktrees(targets)))
    }
  }

  private func deleteWorktrees(_ targets: [RepositoriesFeature.DeleteWorktreeTarget]) {
    guard !targets.isEmpty else { return }
    if targets.count == 1, let target = targets.first {
      store.send(.worktreeLifecycle(.requestDeleteWorktree(target.worktreeID, target.repositoryID)))
    } else {
      store.send(.worktreeLifecycle(.requestDeleteWorktrees(targets)))
    }
  }

  private func worktreeName(for row: WorktreeRowModel) -> String {
    if row.isMainWorktree {
      return String(localized: "Default")
    }
    if row.isPending {
      return row.detail
    }
    if let pathName = row.folderName, !pathName.isEmpty {
      return pathName
    }
    if !row.detail.isEmpty, row.detail != "." {
      let detailName = URL(fileURLWithPath: row.detail).lastPathComponent
      if !detailName.isEmpty, detailName != "." {
        return detailName
      }
    }
    return row.name
  }
}

private struct ContextMenuActivationOverlay: NSViewRepresentable {
  let activate: () -> Void

  func makeNSView(context: Context) -> RightClickForwardingView {
    let view = RightClickForwardingView()
    view.activate = activate
    return view
  }

  func updateNSView(_ nsView: RightClickForwardingView, context: Context) {
    nsView.activate = activate
  }

  final class RightClickForwardingView: NSView {
    var activate: (() -> Void)?
    private var isForwardingRightClick = false

    override func hitTest(_ point: NSPoint) -> NSView? {
      guard !isForwardingRightClick,
        NSApp.currentEvent?.type == .rightMouseDown
      else {
        return nil
      }
      return bounds.contains(point) ? self : nil
    }

    override func rightMouseDown(with event: NSEvent) {
      activate?()
      guard let window else { return }
      isForwardingRightClick = true
      window.sendEvent(event)
      isForwardingRightClick = false
    }
  }
}
