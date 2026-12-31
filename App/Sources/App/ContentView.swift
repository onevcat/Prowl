//
//  ContentView.swift
//  Prowl
//
//  Created by khoi on 20/1/26.
//

import ComposableArchitecture
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
  @Environment(RemoteMirrorStore.self) private var mirrors
  @Dependency(FeatureFlags.self) private var featureFlags
  @Bindable var store: StoreOf<AppFeature>
  @Bindable var repositoriesStore: StoreOf<RepositoriesFeature>
  let terminalManager: WorktreeTerminalManager
  // Keep this binding local. Binding it to the store lets SwiftUI's transition
  // write-backs feed back into the store and loop.
  @State private var columnVisibility: NavigationSplitViewVisibility

  init(store: StoreOf<AppFeature>, terminalManager: WorktreeTerminalManager) {
    self.store = store
    repositoriesStore = store.scope(state: \.repositories, action: \.repositories)
    self.terminalManager = terminalManager
    _columnVisibility = State(initialValue: store.leftSidebarVisibility)
  }

  var body: some View {
    let isRunScriptPromptPresented = Binding(
      get: { store.isRunScriptPromptPresented },
      set: { store.send(.runScriptPromptPresented($0)) }
    )
    let runScriptDraft = Binding(
      get: { store.runScriptDraft },
      set: { store.send(.runScriptDraftChanged($0)) }
    )
    let deleteWorktreeConfirmationPresented = Binding(
      get: { repositoriesStore.deleteWorktreeConfirmation != nil },
      set: { isPresented in
        if !isPresented {
          repositoriesStore.send(.worktreeLifecycle(.deleteWorktreePromptDismissed))
        }
      }
    )
    let mergedWorktreeCleanupPresented = Binding(
      get: { repositoriesStore.mergedWorktreeCleanup != nil },
      set: { isPresented in
        if !isPresented {
          repositoriesStore.send(.mergedWorktreeCleanup(.dismissed))
        }
      }
    )
    let removeWorkspaceConfirmationPresented = Binding(
      get: { repositoriesStore.removeWorkspaceConfirmation != nil },
      set: { isPresented in
        if !isPresented {
          repositoriesStore.send(.repositoryManagement(.removeWorkspacePromptDismissed))
        }
      }
    )
    // The split view shows from launch, so the sidebar and detail layout stays put while the
    // repositories load; the detail area shows the loading view meanwhile.
    mainSplitView
      .environment(\.surfaceBackgroundOpacity, terminalManager.surfaceBackgroundOpacity())
      .onChange(of: store.leftSidebarVisibility) { _, newValue in
        applyStoreVisibility(newValue)
      }
      .onChange(of: columnVisibility) { _, newValue in
        sendLocalVisibility(newValue)
      }
      .background {
        if mirrors.isEnabled { MirrorRosterDecorationsSync(store: repositoriesStore) }
      }
      .onChange(of: mirrors.selectedID) { _, selectedID in
        if selectedID != nil {
          repositoriesStore.send(.selectWorktree(nil))
        }
      }
      .fileImporter(
        isPresented: $repositoriesStore.isOpenPanelPresented.sending(\.setOpenPanelPresented),
        allowedContentTypes: [.folder],
        allowsMultipleSelection: true
      ) { result in
        switch result {
        case .success(let urls):
          store.send(.repositories(.repositoryManagement(.openRepositories(urls))))
        case .failure:
          store.send(
            .repositories(
              .presentAlert(
                title: String(localized: "Unable to open folders"),
                message: String(localized: "Prowl could not read the selected folders.")
              )
            )
          )
        }
      }
      .alert($repositoriesStore.scope(state: \.alert, action: \.alert))
      .alert($store.scope(state: \.alert, action: \.alert))
      .sheet(item: $repositoriesStore.scope(state: \.worktreeCreationPrompt, action: \.worktreeCreationPrompt)) {
        promptStore in
        WorktreeCreationPromptView(store: promptStore)
      }
      .sheet(item: $repositoriesStore.scope(state: \.addRemoteFolder, action: \.addRemoteFolder)) { sheetStore in
        AddRemoteFolderView(store: sheetStore)
      }
      .sheet(item: $repositoriesStore.scope(state: \.workspaceEditor, action: \.workspaceEditor)) {
        promptStore in
        WorkspaceEditorView(store: promptStore)
      }
      .sheet(item: $repositoriesStore.scope(state: \.missions.adoption, action: \.missions.adoption)) {
        adoptionStore in
        MissionAdoptionView(store: adoptionStore, entries: repositoriesStore.activeAgents.entries.elements)
      }
      .modifier(
        NewMissionSheet(
          store: $repositoriesStore.scope(state: \.missions.newMission, action: \.missions.newMission))
      )
      .sheet(item: $repositoriesStore.scope(state: \.missions.closedLog, action: \.missions.closedLog)) {
        ClosedMissionLogView(store: $0)
      }
      .alert($repositoriesStore.scope(state: \.missions.removal, action: \.missions.removal))
      .sheet(item: groupTitlePrompt) { prompt in
        GroupTitlePromptView(
          prompt: prompt,
          onCancel: {
            repositoriesStore.send(.sidebarGroups(.titlePromptCanceled))
          },
          onSubmit: { title in
            repositoriesStore.send(.sidebarGroups(.titlePromptSubmitted(title)))
          }
        )
        .id(prompt.id)
      }
      .sheet(item: groupSymbolPicker) { picker in
        TabIconPickerView(
          initialIcon: picker.currentSymbol,
          defaultIcon: TabIconSource(systemSymbol: "folder"),
          title: "Group Icon",
          subtitle: "Pick a preset or enter any SF Symbol name. The default folder opens with the group.",
          resetHelp: "Use the default folder icon",
          presets: RepositoryIconPresets.presets,
          onApply: { symbolName in
            repositoriesStore.send(.sidebarGroups(.symbolPickerApplied(symbolName)))
          },
          onCancel: {
            repositoriesStore.send(.sidebarGroups(.symbolPickerCanceled))
          }
        )
        .id(picker.id)
      }
      .sheet(item: renameBranchPromptRequest) { request in
        RenameBranchPromptView(
          currentName: request.currentName,
          onCancel: {
            repositoriesStore.send(.consumePendingRenameBranchRequest(request.id))
          },
          onSubmit: { newName in
            repositoriesStore.send(.requestRenameBranch(request.worktreeID, newName))
            repositoriesStore.send(.consumePendingRenameBranchRequest(request.id))
          }
        )
        .id(request.id)
      }
      .sheet(isPresented: deleteWorktreeConfirmationPresented) {
        if let confirmation = repositoriesStore.deleteWorktreeConfirmation {
          DeleteWorktreeConfirmationView(
            confirmation: confirmation,
            onDeleteBranchChanged: {
              repositoriesStore.send(.worktreeLifecycle(.deleteWorktreePromptDeleteBranchChanged($0)))
            },
            onCancel: {
              repositoriesStore.send(.worktreeLifecycle(.deleteWorktreePromptDismissed))
            },
            onDelete: {
              repositoriesStore.send(.worktreeLifecycle(.deleteWorktreePromptConfirmed))
            }
          )
        }
      }
      .modifier(MissionProtectionSheet(store: repositoriesStore, inCleanup: false))
      .sheet(isPresented: mergedWorktreeCleanupPresented) {
        if let cleanup = repositoriesStore.mergedWorktreeCleanup {
          MergedWorktreeCleanupView(
            cleanup: cleanup,
            onSelectionChanged: { worktreeID, isSelected in
              repositoriesStore.send(.mergedWorktreeCleanup(.itemSelectionChanged(worktreeID, isSelected)))
            },
            onDeleteBranchChanged: {
              repositoriesStore.send(.mergedWorktreeCleanup(.deleteBranchChanged($0)))
            },
            onArchive: {
              repositoriesStore.send(.mergedWorktreeCleanup(.archiveSelected))
            },
            onDelete: {
              repositoriesStore.send(.mergedWorktreeCleanup(.deleteSelected))
            },
            onDeleteConfirmed: {
              repositoriesStore.send(.mergedWorktreeCleanup(.deleteConfirmed))
            },
            onDeleteCancelled: {
              repositoriesStore.send(.mergedWorktreeCleanup(.deleteCancelled))
            },
            onClose: {
              repositoriesStore.send(.mergedWorktreeCleanup(.dismissed))
            }
          )
          .modifier(MissionProtectionSheet(store: repositoriesStore, inCleanup: true))
        }
      }
      .sheet(isPresented: removeWorkspaceConfirmationPresented) {
        if let confirmation = repositoriesStore.removeWorkspaceConfirmation {
          RemoveWorkspaceConfirmationView(
            confirmation: confirmation,
            onDeleteFilesChanged: {
              repositoriesStore.send(.repositoryManagement(.removeWorkspaceDeleteFilesChanged($0)))
            },
            onDeleteBranchChanged: {
              repositoriesStore.send(.repositoryManagement(.removeWorkspaceDeleteBranchChanged($0, $1)))
            },
            onCancel: {
              repositoriesStore.send(.repositoryManagement(.removeWorkspacePromptDismissed))
            },
            onRemove: {
              repositoriesStore.send(.repositoryManagement(.removeWorkspacePromptConfirmed))
            }
          )
        }
      }
      .sheet(isPresented: isRunScriptPromptPresented) {
        RunScriptPromptView(
          script: runScriptDraft,
          onCancel: {
            store.send(.runScriptPromptPresented(false))
          },
          onSaveAndRun: {
            store.send(.saveRunScriptAndRun)
          }
        )
      }
      .focusedSceneAction(\.toggleLeftSidebarAction, enabled: true) {
        toggleLeftSidebar()
      }
      .focusedSceneValue(\.renameBranchAction, renameBranchAction)
      .focusedSceneValue(\.revealInSidebarAction, revealInSidebarAction.asFocusedAction())
      .overlay {
        CommandPaletteOverlayHost(
          store: store,
          terminalManager: terminalManager,
          showsWorkflowItems: featureFlags.workflowUI
        )
      }
      .overlay {
        if featureFlags.workflowUI, !store.workflowStartFromSettings,
          let workflowStartStore = store.scope(state: \.workflowStart, action: \.workflowStart.presented)
        {
          WorkflowStartOverlayView(store: workflowStartStore)
        }
      }
      .background(windowTabbingDisabler)
  }

  /// Also carries the ⌘Z route for an emptied worktree (docs-ai 069.002).
  private var windowTabbingDisabler: WindowTabbingDisabler {
    let manager = terminalManager
    return WindowTabbingDisabler(dispatchUndoRedoKey: { manager.performAppUndoRedoKey($0) })
  }

  private var groupTitlePrompt: Binding<GroupTitlePrompt?> {
    Binding(
      get: { repositoriesStore.groupTitlePrompt },
      set: { newPrompt in
        guard newPrompt == nil, repositoriesStore.groupTitlePrompt != nil else { return }
        repositoriesStore.send(.sidebarGroups(.titlePromptCanceled))
      }
    )
  }

  private var groupSymbolPicker: Binding<GroupSymbolPicker?> {
    Binding(
      get: { repositoriesStore.groupSymbolPicker },
      set: { newPicker in
        guard newPicker == nil, repositoriesStore.groupSymbolPicker != nil else { return }
        repositoriesStore.send(.sidebarGroups(.symbolPickerCanceled))
      }
    )
  }

  private var renameBranchPromptRequest: Binding<PendingRenameBranchRequest?> {
    Binding(
      get: { repositoriesStore.pendingRenameBranchRequest },
      set: { newRequest in
        guard newRequest == nil, let request = repositoriesStore.pendingRenameBranchRequest else { return }
        repositoriesStore.send(.consumePendingRenameBranchRequest(request.id))
      }
    )
  }

  private var renameBranchAction: FocusedAction<Void>? {
    guard
      let worktreeID = renameBranchCommandTargetID(
        appState: store.state,
        canvasFocusedWorktreeID: terminalManager.canvasFocusedWorktreeID
      )
    else {
      return nil
    }
    return FocusedAction(isEnabled: true, token: worktreeID) {
      repositoriesStore.send(.requestRenameBranchPrompt(worktreeID))
    }
  }

  // A toolbar toast can disappear into overflow as soon as a saved project opens.
  @ViewBuilder private var coordinationWarning: some View {
    if store.showsCoordinationWarning {
      HStack(spacing: 8) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(.orange)
          .accessibilityHidden(true)
        Text(
          """
          Coordination storage is unavailable. Dispatch receipts will be lost when you quit this instance. \
          Reopen Prowl to try again.
          """)
        Spacer(minLength: 0)
        Button("Dismiss", systemImage: "xmark") { store.send(.dismissCoordinationWarning) }
          .labelStyle(.iconOnly)
          .buttonStyle(.borderless)
      }
      .padding(.horizontal)
      .padding(.vertical, 8)
      .background(.regularMaterial)
    }
  }

  private var mainSplitView: some View {
    NavigationSplitView(columnVisibility: $columnVisibility) {
      SidebarView(store: repositoriesStore, terminalManager: terminalManager)
        .environment(store.scope(state: \.needsYou, action: \.needsYou))
        .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
    } detail: {
      VStack(spacing: 0) {
        coordinationWarning
        if let client = mirrors.selected {
          RemoteMirrorPaneView(client: client)
        } else {
          WorktreeDetailView(store: store, terminalManager: terminalManager)
        }
      }
    }
    .navigationSplitViewStyle(.automatic)
  }

  private func applyStoreVisibility(_ newValue: NavigationSplitViewVisibility) {
    withAnimation(.easeOut(duration: 0.2)) {
      columnVisibility = newValue
    }
  }

  private func sendLocalVisibility(_ newValue: NavigationSplitViewVisibility) {
    guard newValue != store.leftSidebarVisibility else { return }
    store.send(.setLeftSidebarVisibility(newValue))
  }

  private func toggleLeftSidebar() {
    store.send(.toggleLeftSidebar)
  }

  private var revealInSidebarAction: (() -> Void)? {
    let folder = store.repositories.selectedRepository
    guard store.repositories.selectedWorktreeID != nil || folder?.isCoordinatorFolder == false else { return nil }
    return {
      store.send(.showLeftSidebar)
      store.send(.repositories(.revealSelectedWorktreeInSidebar))
    }
  }

}

private struct SurfaceBackgroundOpacityKey: EnvironmentKey {
  static let defaultValue: Double = 1
}

extension EnvironmentValues {
  var surfaceBackgroundOpacity: Double {
    get { self[SurfaceBackgroundOpacityKey.self] }
    set { self[SurfaceBackgroundOpacityKey.self] = newValue }
  }

  var surfaceTopChromeBackgroundOpacity: Double {
    get {
      if surfaceBackgroundOpacity < 1 {
        let proportionalOpacity = surfaceBackgroundOpacity * 0.56
        return min(max(proportionalOpacity, 0.36), 0.62)
      }
      return 1
    }
    set {
      surfaceBackgroundOpacity = newValue
    }
  }

  var surfaceBottomChromeBackgroundOpacity: Double {
    get {
      if surfaceBackgroundOpacity < 1 {
        let proportionalOpacity = surfaceBackgroundOpacity * 0.78
        return min(max(proportionalOpacity, 0.52), 0.82)
      }
      return 1
    }
    set {
      surfaceBackgroundOpacity = newValue
    }
  }
}

private struct RunScriptPromptView: View {
  @Binding var script: String
  let onCancel: () -> Void
  let onSaveAndRun: () -> Void

  private var canSave: Bool {
    !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text("Run")
          .font(.title3)
        Text("Enter a command to run in this worktree. It will be saved to repository settings.")
          .foregroundStyle(.secondary)
      }

      PlainTextEditor(
        text: $script,
        isMonospaced: true,
        placeholder: "npm run dev"
      )
      .frame(minHeight: 160)

      HStack {
        Spacer()
        Button("Cancel") {
          onCancel()
        }
        .keyboardShortcut(.cancelAction)
        .help("Cancel (Esc)")

        Button("Save and Run") {
          onSaveAndRun()
        }
        .keyboardShortcut(.defaultAction)
        .help("Save and Run (↩)")
        .disabled(!canSave)
      }
    }
    .padding(20)
    .frame(minWidth: 520)
  }
}

/// Builds the command palette items only while the palette is open. The items read most of
/// the repositories state, so building them in `ContentView.body` evaluated the whole window
/// again on every repositories change, such as each worktree switch.
private struct CommandPaletteOverlayHost: View {
  let store: StoreOf<AppFeature>
  let terminalManager: WorktreeTerminalManager
  let showsWorkflowItems: Bool
  @Environment(GhosttyShortcutManager.self) private var ghosttyShortcuts

  var body: some View {
    CommandPaletteOverlayView(
      store: store.scope(state: \.commandPalette, action: \.commandPalette),
      items: store.commandPalette.isPresented ? items : [],
      resolvedKeybindings: store.resolvedKeybindings
    )
  }

  private var items: [CommandPaletteItem] {
    CommandPaletteFeature.commandPaletteItems(
      from: store.repositories,
      customCommands: store.selectedCustomCommands,
      runScriptStatusByWorktreeID: store.runScriptStatusByWorktreeID,
      actionTargetWorktreeID: store.repositories.isShowingCanvas
        ? terminalManager.canvasFocusedWorktreeID
        : nil,
      ghosttyCommands: ghosttyShortcuts.commandPaletteEntries,
      workflowItems: showsWorkflowItems ? store.workflowPaletteItems : []
    )
  }
}
