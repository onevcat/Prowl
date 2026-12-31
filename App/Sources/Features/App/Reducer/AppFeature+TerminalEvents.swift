import ComposableArchitecture
import Foundation
import Sharing

extension AppFeature {
  func reduceTerminalEvent(
    _ event: TerminalClient.Event,
    state: inout State
  ) -> Effect<Action> {
    if let effect = reduceTerminalNotificationEvent(event, state: &state) {
      return effect
    }
    if let effect = reduceTerminalStatusEvent(event, state: &state) {
      return effect
    }
    if let effect = reduceTerminalCommandPaletteEvent(event, state: state) {
      return effect
    }
    if let effect = reduceTerminalLayoutEvent(event, state: &state) {
      return effect
    }
    if let effect = reduceTerminalTabEvent(event, state: state) {
      return effect
    }
    if let effect = reduceTerminalAgentEvent(event, state: &state) {
      return effect
    }
    return .none
  }

  func reduceTerminalNotificationEvent(
    _ event: TerminalClient.Event,
    state: inout State
  ) -> Effect<Action>? {
    switch event {
    case .notificationReceived(let worktreeID, let surfaceID, let title, let body, let isViewed):
      return terminalNotificationReceivedEffect(
        TerminalNotificationPayload(
          worktreeID: worktreeID,
          surfaceID: surfaceID,
          title: title,
          body: body,
          isViewed: isViewed
        ),
        state: state
      )

    case .notificationIndicatorChanged(let count, let dockCount):
      state.notificationIndicatorCount = count
      state.dockCount = dockCount
      let badgeCount = state.settings.showNotificationDotOnDock ? dockCount : 0
      return .run { _ in
        await dockClient.setNotificationBadge(badgeCount)
      }

    default:
      return nil
    }
  }

  func reduceTerminalStatusEvent(
    _ event: TerminalClient.Event,
    state: inout State
  ) -> Effect<Action>? {
    switch event {
    case .customCommandSucceeded(_, let name, let durationMs):
      let message = String(localized: "\(name) succeeded in \(formatCustomCommandDuration(durationMs))")
      return .send(.repositories(.showToast(.success(message))))

    case .remoteTerminalFailed(_, let message):
      return .send(.repositories(.showToast(.warning(message))))

    case .runScriptStatusChanged(let worktreeID, let isRunning):
      if isRunning {
        state.runScriptStatusByWorktreeID[worktreeID] = true
      } else {
        state.runScriptStatusByWorktreeID.removeValue(forKey: worktreeID)
      }
      return .none

    default:
      return nil
    }
  }

  func reduceTerminalCommandPaletteEvent(
    _ event: TerminalClient.Event,
    state: State
  ) -> Effect<Action>? {
    switch event {
    case .commandPaletteToggleRequested(let worktreeID):
      return commandPaletteToggleRequestedEffect(worktreeID: worktreeID, state: state)

    case .setupScriptConsumed(let worktreeID):
      return .send(.repositories(.worktreeCreation(.consumeSetupScript(worktreeID))))

    case .fontSizeChanged(let fontSize):
      return .send(.settings(.setTerminalFontSize(fontSize)))

    default:
      return nil
    }
  }

  func reduceTerminalLayoutEvent(
    _ event: TerminalClient.Event,
    state: inout State
  ) -> Effect<Action>? {
    switch event {
    case .layoutRestored(let selectedWorktreeID):
      finishLaunchLayoutRestore(state: &state)
      return layoutRestoredEffect(selectedWorktreeID: selectedWorktreeID, state: &state)

    case .layoutRestoreFailed(let message):
      appLogger.warning("[LayoutRestore] layoutRestoreFailed: \(message)")
      finishLaunchLayoutRestore(state: &state)
      let fallbackSelection = layoutRestoreFallbackSelectionEffect(state: state)
      return .merge(
        .send(.repositories(.showToast(.warning(message)))),
        .concatenate(fallbackSelection, applyDefaultViewMode(into: &state))
      )

    default:
      return nil
    }
  }

  func reduceTerminalTabEvent(
    _ event: TerminalClient.Event,
    state: State
  ) -> Effect<Action>? {
    switch event {
    case .tabCreated(let worktreeID):
      return tabCreatedEffect(worktreeID: worktreeID, state: state)

    case .tabClosed(let worktreeID, let remainingTabs):
      return tabClosedEffect(worktreeID: worktreeID, remainingTabs: remainingTabs, state: state)

    case .tabRestored(let worktreeID, let tabID):
      return tabRestoredEffect(worktreeID: worktreeID, tabID: tabID, state: state)

    case .focusChanged(_, let surfaceID):
      // Keep the Active Agents panel's keyboard-navigation anchor in sync with
      // the surface that actually has focus, so control-option-up/down steps from the right place.
      return .send(.repositories(.activeAgents(.focusedSurfaceChanged(surfaceID))))

    default:
      return nil
    }
  }

  func reduceTerminalAgentEvent(
    _ event: TerminalClient.Event,
    state: inout State
  ) -> Effect<Action>? {
    switch event {
    case .agentEntryChanged(let entry):
      return .send(
        .repositories(
          .activeAgents(
            .agentEntryChanged(entry, autoShowPanel: state.settings.autoShowActiveAgentsPanel)
          )
        )
      )

    case .agentEntryRemoved(let id):
      return .send(.repositories(.activeAgents(.agentEntryRemoved(id))))

    case .missionPauseCommandsChanged(let commands):
      return .send(.repositories(.activeAgents(.missionPauseCommandsChanged(commands))))

    case .stoppedAgentsChanged(let agents):
      let count = agents.count
      let activeAgents = state.repositories.activeAgents
      let update = Effect<Action>.send(.repositories(.activeAgents(.stoppedAgentsChanged(agents))))
      // The count only goes down after the first report, so the toast shows one time for each launch.
      guard activeAgents.isPanelHidden, activeAgents.stoppedAgents.isEmpty, count > 0 else { return update }
      let message =
        count == 1
        ? String(localized: "1 agent stopped at quit. Open Active Agents to resume it.")
        : String(localized: "\(count) agents stopped at quit. Open Active Agents to resume them.")
      return .merge(update, .send(.repositories(.showToast(.warning(message)))))

    case .needsYouChanged(let items, let new):
      return .merge(
        [.send(.needsYou(.itemsChanged(items)))]
          + new.map { item in
            attentionEffect(item.notification, state: state) { terminalClient.pane(of: item) }
          })

    case .missionsChanged(let rows, let coordinators):
      return .send(.repositories(.missions(.rowsChanged(rows, coordinators: coordinators))))

    case .reconsiderMerge(let merge):
      return .send(.repositories(.reconsiderMerge(merge)))

    case .missionNotice(let notice):
      return attentionEffect(notice.notification, state: state) { notice.agentID.flatMap(terminalClient.agentPane) }

    case .remoteAgentConsentNeeded(let worktreeID, let surfaceID, let destination):
      return reduceRemoteAgentConsentNeeded(
        worktreeID: worktreeID, surfaceID: surfaceID, destination: destination, state: &state)

    case .agentProfileLaunched(let worktreeID, let profileID):
      // Launch memory is recorded only once a surface actually exists, so a
      // failed provision or surface creation never shifts Recommended.
      guard let worktree = state.repositories.terminalWorktree(for: worktreeID) else { return .none }
      @Shared(.userRepositorySettings(worktree.repositoryLocation)) var userRepositorySettings
      $userRepositorySettings.withLock { $0.lastLaunchedAgentProfileID = profileID }
      return .none

    case .agentProfileLaunchWarning(_, let profileName, let message):
      return .send(
        .repositories(
          .showToast(
            .warning(String(localized: "“\(profileName)” launched without managed signals. \(message)"))
          )
        )
      )

    case .agentProfileLaunchFailed(_, let profileName):
      return .send(
        .repositories(.showToast(.warning(String(localized: "Couldn't launch “\(profileName)”"))))
      )

    default:
      return nil
    }
  }

  struct TerminalNotificationPayload {
    let worktreeID: Worktree.ID
    let surfaceID: UUID
    let title: String
    let body: String
    /// The surface is the one the user is actively looking at, so the mute
    /// setting can suppress the redundant banner/sound/bounce for it.
    let isViewed: Bool
  }

  func terminalNotificationReceivedEffect(
    _ notification: TerminalNotificationPayload,
    state: State
  ) -> Effect<Action> {
    // Reordering the sidebar is organizational, not attention-grabbing, so it
    // always runs. The banner / sound / dock bounce are suppressed when the user
    // is already looking at the originating surface and the mute setting is on.
    var effects: [Effect<Action>] = [
      .send(.repositories(.worktreeOrdering(.worktreeNotificationReceived(notification.worktreeID))))
    ]
    if state.settings.muteNotificationsForActiveSurface && notification.isViewed {
      return .merge(effects)
    }
    effects.append(
      attentionEffect(state: state) {
        await systemNotificationClient.send(
          notification.title,
          notification.body,
          notification.worktreeID,
          notification.surfaceID
        )
      }
    )
    return .merge(effects)
  }

  /// A Mission needs the person. A click on the banner opens the pane.
  func attentionEffect(
    _ notification: (title: String, body: String), state: State,
    pane: @escaping @MainActor @Sendable () -> AgentPane?
  ) -> Effect<Action> {
    let (title, body) = notification
    return attentionEffect(state: state) {
      let pane = pane()
      await systemNotificationClient.send(title, body, pane?.worktreeID, pane?.surfaceID)
    }
  }

  /// The banner, or the sound when banners are off, and the bounce of the Dock icon.
  private func attentionEffect(
    state: State, banner: @escaping @MainActor @Sendable () async -> Void
  ) -> Effect<Action> {
    var effects: [Effect<Action>] = []
    if state.settings.systemNotificationsEnabled {
      effects.append(.run { _ in await banner() })
    }
    if state.settings.notificationSound != .never && !state.settings.systemNotificationsEnabled {
      let sound = state.settings.notificationSound
      effects.append(
        .run { _ in
          await notificationSoundClient.play(sound)
        }
      )
    }
    let bounceMode = state.settings.dockBounceMode
    if bounceMode != .off {
      effects.append(
        .run { _ in
          await dockClient.bounce(bounceMode)
        }
      )
    }
    return .merge(effects)
  }

  func commandPaletteToggleRequestedEffect(
    worktreeID: Worktree.ID,
    state: State
  ) -> Effect<Action> {
    if state.commandPalette.isPresented {
      return .send(.commandPalette(.setPresented(false)))
    }
    if state.repositories.worktree(for: worktreeID) != nil {
      return .merge(
        .send(.repositories(.selectWorktree(worktreeID))),
        .send(.commandPalette(.setPresented(true)))
      )
    }
    if state.repositories.repositories[id: worktreeID]?.kind == .plain {
      return .merge(
        .send(.repositories(.selectRepository(worktreeID))),
        .send(.commandPalette(.setPresented(true)))
      )
    }
    return .send(.commandPalette(.setPresented(true)))
  }

  /// The restore settles once, after a provisional or a final request, so a live load that
  /// arrives later must not request it again.
  func finishLaunchLayoutRestore(state: inout State) {
    state.isRestoringLaunchLayout = false
    state.repositories.isLaunchLayoutRestorePending = false
    if state.launchRestoreMode == .restoreLayout {
      state.launchRestoreMode = .lastFocusedWorktree
    }
  }

  func layoutRestoredEffect(
    selectedWorktreeID: Worktree.ID?,
    state: inout State
  ) -> Effect<Action> {
    appLogger.info("[LayoutRestore] layoutRestored: selectedWorktreeID=\(selectedWorktreeID ?? "nil")")
    // Layout restore has settled: tabs are re-created, selection is set.
    // Now apply the default view preference, which was deferred in
    // `repositoriesChanged` (via `shouldDeferDefaultView`) to avoid
    // stray spines and a selection flash.
    var effects: [Effect<Action>] = []
    if let selectedWorktreeID {
      // Plain folders use .repository selection, not .worktree
      if let repo = state.repositories.repositories[id: selectedWorktreeID],
        repo.kind == .plain
      {
        effects.append(.send(.repositories(.selectRepository(selectedWorktreeID))))
      } else {
        effects.append(.send(.repositories(.selectWorktree(selectedWorktreeID))))
      }
    } else {
      effects.append(layoutRestoreFallbackSelectionEffect(state: state))
    }
    return .concatenate([.merge(effects), applyDefaultViewMode(into: &state)])
  }

  /// Restore clears the selection at launch, so a layout that names no worktree must select one
  /// the same way a launch without restore does. The Shelf and Canvas default views select their
  /// own anchor.
  func layoutRestoreFallbackSelectionEffect(state: State) -> Effect<Action> {
    @Shared(.settingsFile) var settingsFile
    guard state.repositories.selection == nil,
      settingsFile.global.defaultViewMode == .normal,
      let targetID = defaultViewFallbackSelectionID(in: state.repositories)
    else { return .none }
    return defaultViewSelectionEffect(for: targetID, repositories: state.repositories)
  }

  func tabCreatedEffect(
    worktreeID: Worktree.ID,
    state: State
  ) -> Effect<Action> {
    // Every tab creation (user +, CLI open, layout restore, ...)
    // marks its worktree as Shelf-visible. Layout restore in
    // particular only calls `selectWorktree` for the one active
    // worktree; other restored worktrees only surface here.
    var openedWorktreeIDs = openedWorktreeIDsForInfoWatcher(from: state.repositories)
    if state.repositories.worktree(for: worktreeID) != nil {
      openedWorktreeIDs.insert(worktreeID)
    }
    let syncedOpenedWorktreeIDs = openedWorktreeIDs
    return .merge(
      .send(.repositories(.markWorktreeOpened(worktreeID))),
      .run { _ in
        await worktreeInfoWatcher.send(.setOpenedWorktreeIDs(syncedOpenedWorktreeIDs))
      }
    )
  }

  func tabClosedEffect(
    worktreeID: Worktree.ID,
    remainingTabs: Int,
    state: State
  ) -> Effect<Action> {
    // Closing the last tab retires the book from the Shelf. Other
    // closes are routine and need no Reducer-side bookkeeping.
    guard remainingTabs == 0 else { return .none }
    var openedWorktreeIDs = openedWorktreeIDsForInfoWatcher(from: state.repositories)
    openedWorktreeIDs.remove(worktreeID)
    let syncedOpenedWorktreeIDs = openedWorktreeIDs
    return .merge(
      .send(.repositories(.markWorktreeClosed(worktreeID))),
      .run { _ in
        await worktreeInfoWatcher.send(.setOpenedWorktreeIDs(syncedOpenedWorktreeIDs))
      }
    )
  }

  /// An undo restored a tab: make sure the user sees it. In Canvas the card
  /// takes the primary selection through the same request a new tab uses;
  /// in normal mode the restored worktree is selected when another one is
  /// showing. Plain folders select as a repository, like layout restore does.
  func tabRestoredEffect(
    worktreeID: Worktree.ID,
    tabID: TerminalTabID,
    state: State
  ) -> Effect<Action> {
    if state.repositories.isShowingCanvas {
      return .send(.repositories(.newTerminalTabCreatedInCanvas(worktreeID, tabID)))
    }
    if let repo = state.repositories.repositories[id: worktreeID], repo.kind == .plain {
      guard state.repositories.selection != .repository(worktreeID) else { return .none }
      return .send(.repositories(.selectRepository(worktreeID)))
    }
    guard state.repositories.worktree(for: worktreeID) != nil,
      state.repositories.selection != .worktree(worktreeID)
    else { return .none }
    return .send(.repositories(.selectWorktree(worktreeID)))
  }
}
