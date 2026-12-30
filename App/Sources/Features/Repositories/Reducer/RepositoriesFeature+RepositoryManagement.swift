import ComposableArchitecture
import Foundation

extension RepositoriesFeature {
  // swiftlint:disable:next cyclomatic_complexity function_body_length
  func reduceRepositoryManagement(
    state: inout State,
    action: RepositoryManagementAction
  ) -> Effect<Action> {
    switch action {
    case .openRemoteRepository(let location, let kind):
      state.isOpeningRepositories = true
      analyticsClient.capture("remote_folder_added", [String: Any]?.none)
      state.alert = nil
      let resolution = RepositoryAddResolution(
        requestedPath: location.id, entry: PersistedRepositoryEntry(path: location.id, kind: kind))
      return .run { send in
        let outcomes = await saveRepositoryAdds([resolution])
        await send(.repositoryManagement(.repositoriesAdded(.interactive, outcomes)))
      }

    case .openRepositories(let urls):
      state.isOpeningRepositories = true
      analyticsClient.capture("repository_added", ["count": urls.count])
      state.alert = nil
      return addRepositories(urls, origin: .interactive)

    case .addRepositoriesInBackground(let requestID, let urls):
      state.isOpeningRepositories = true
      state.awaitedBackgroundRepositoryAddIDs.insert(requestID)
      return addRepositories(urls, origin: .background(requestID))

    case .addRepositoryEntriesInBackground(let requestID, let entries):
      state.isOpeningRepositories = true
      state.awaitedBackgroundRepositoryAddIDs.insert(requestID)
      let resolutions = entries.map { RepositoryAddResolution(requestedPath: $0.path, entry: $0) }
      return .run { send in
        let outcomes = await saveRepositoryAdds(resolutions)
        BackgroundRepositoryAddEvents.saved(requestID, outcomes: outcomes)
        await send(.repositoryManagement(.repositoriesAdded(.background(requestID), outcomes)))
      }

    case .repositoriesAdded(let origin, let outcomes):
      // A removal can settle the add while it checks its folders; its load still follows.
      state.isOpeningRepositories = true
      switch origin {
      case .interactive:
        let failureMessages = outcomes.compactMap(\.failureMessage)
        if !failureMessages.isEmpty {
          state.alert = messageAlert(
            title: String(localized: "Some folders couldn't be opened"),
            message: failureMessages.joined(separator: "\n")
          )
        }
        // Only a folder that this add saved: another load can show it before this add's load
        // does, so it is selected by ID and not because it is new to that load.
        state.repositoryIDsToSelectAfterAdd.append(
          contentsOf: outcomes.compactMap { outcome in
            guard case .added(let entry) = outcome.status else { return nil }
            return entry.location.id
          })
      case .background(let requestID):
        // A caller that gave up does not take the outcome, so it is not kept.
        if state.awaitedBackgroundRepositoryAddIDs.contains(requestID) {
          state.backgroundRepositoryAddOutcomes[requestID] = outcomes
        }
      }
      return loadRepositoriesAfterAdd(
        knownRemoteRepositories: state.retainedRemoteRepositories, creationGeneration: state.worktreeCreationGeneration)

    case .backgroundRepositoryAddOutcomesConsumed(let requestID):
      state.awaitedBackgroundRepositoryAddIDs.remove(requestID)
      state.backgroundRepositoryAddOutcomes.removeValue(forKey: requestID)
      return .none

    case .openSystemFolders(let urls):
      state.pendingSystemFolderURLs.append(contentsOf: urls)
      return effectAfterLoad(state: &state)

    case .openRepositoriesFinished(
      let loadedRepositories,
      let failures,
      let roots,
      let reusedIDs,
      let creationGeneration
    ):
      // Applying the old list even once would prune the first tab and stop its setup script.
      // The add has saved its entries. Repeat only the read, in place of the deferred reload.
      if state.readsBeforeWorktreeCreation(loadedRepositories, reusedIDs: reusedIDs, since: creationGeneration) {
        state.needsReloadAfterOpen = false
        return loadRepositoriesAfterAdd(
          knownRemoteRepositories: state.retainedRemoteRepositories,
          creationGeneration: state.worktreeCreationGeneration)
      }
      state.isOpeningRepositories = false
      let repositories = state.reconciledRepositories(loadedRepositories, reusedIDs: reusedIDs)
      state.isRefreshingWorktrees = false
      let wasRestoringSnapshot = state.snapshotPersistencePhase == .restoring
      state.snapshotPersistencePhase = state.snapshotPersistencePhase.afterLiveLoad(
        hasFailures: !failures.isEmpty)
      let wasAlreadyLoaded = state.isInitialLoadComplete
      let previousRepoIDs = Set(state.repositories.ids)
      let previousSelection = state.selectedWorktreeID
      let previousSelectedWorktree = state.worktree(for: previousSelection)
      let applyResult = applyRepositories(
        repositories,
        roots: roots,
        origin: .live(failedRootIDs: Set(failures.map(\.rootID))),
        state: &state,
        animated: false
      )
      state.repositoryRoots = roots
      state.isInitialLoadComplete = true
      settleBackgroundWorktreeCreations(loadedRepositoryIDs: Set(loadedRepositories.map(\.id)), state: &state)
      let rebindChange = recordLoadFailures(failures, state: &state)
      let selectedWorktree = state.worktree(for: state.selectedWorktreeID)
      let selectionChanged = selectionDidChange(
        previousSelectionID: previousSelection,
        previousSelectedWorktree: previousSelectedWorktree,
        selectedWorktreeID: state.selectedWorktreeID,
        selectedWorktree: selectedWorktree
      )
      var allEffects: [Effect<Action>] = [
        .send(.delegate(.repositoriesChanged(state.repositories))),
        connectionHoldEffects(for: rebindChange, state: state),
      ]
      if selectionChanged {
        allEffects.append(.send(.delegate(.selectedWorktreeChanged(selectedWorktree))))
      }
      if applyResult.didPrunePinned {
        let pinnedWorktreeIDs = state.pinnedWorktreeIDs
        allEffects.append(
          .run { _ in
            await repositoryPersistence.savePinnedWorktreeIDs(pinnedWorktreeIDs)
          })
      }
      if applyResult.didPruneRepositoryOrder {
        let sidebarLayout = state.sidebarLayout
        allEffects.append(
          .run { _ in
            await repositoryPersistence.saveSidebarLayout(sidebarLayout)
          })
      }
      if applyResult.didPruneWorktreeOrder {
        let worktreeOrderByRepository = state.worktreeOrderByRepository
        allEffects.append(
          .run { _ in
            await repositoryPersistence.saveWorktreeOrderByRepository(worktreeOrderByRepository)
          })
      }
      if applyResult.didPruneArchivedWorktrees {
        let archivedWorktrees = state.archivedWorktrees
        allEffects.append(
          saveArchivedWorktreesEffect(archivedWorktrees)
        )
      }
      if failures.isEmpty, !wasRestoringSnapshot {
        let repositories = state.listedRepositories
        allEffects.append(
          .run { _ in
            await repositoryPersistence.saveRepositorySnapshot(repositories)
          }
        )
      }
      if let effect = detectCodeHostsEffect(for: state.repositories) {
        allEffects.append(effect)
      }
      allEffects.append(refreshWorkspaceChildrenEffect(state: state))
      if let effect = selectRepositoryAddedOnTheMac(
        state: &state, canSelect: wasAlreadyLoaded && !wasRestoringSnapshot)
      {
        allEffects.append(effect)
      }
      if wasAlreadyLoaded, !wasRestoringSnapshot {
        let newRepos = state.listedRepositories.filter { !previousRepoIDs.contains($0.id) }
        allEffects.append(contentsOf: iconDetectionEffects(for: newRepos))
      }
      allEffects.append(syncRemoteRefreshSchedules(state: &state))
      allEffects.append(effectAfterLoad(state: &state))
      return .merge(allEffects)

    case .requestRemoveRepository(let repositoryID):
      if let repository = state.repositories[id: repositoryID], repository.isWorkspace {
        let branchOptions = (repository.workspace?.repositories ?? []).compactMap {
          entry -> RemoveWorkspaceConfirmation.BranchOption? in
          guard entry.sourceKind != .remote,
            let branchName = entry.branchName,
            entry.sourceLocation != nil
          else {
            return nil
          }
          return RemoveWorkspaceConfirmation.BranchOption(
            id: entry.id,
            repositoryName: entry.name,
            branchName: branchName
          )
        }
        state.removeWorkspaceConfirmation = RemoveWorkspaceConfirmation(
          repositoryID: repositoryID,
          workspaceTitle: repository.name,
          rootPath: repository.location.path,
          branchOptions: branchOptions
        )
        return .none
      }
      state.alert = confirmationAlertForRepositoryRemoval(repositoryID: repositoryID, state: state)
      return .none

    case .removeWorkspaceDeleteFilesChanged(let deleteFiles):
      state.removeWorkspaceConfirmation?.deleteFiles = deleteFiles
      return .none

    case .removeWorkspaceDeleteBranchChanged(let entryID, let isSelected):
      guard var confirmation = state.removeWorkspaceConfirmation,
        let index = confirmation.branchOptions.firstIndex(where: { $0.id == entryID })
      else {
        return .none
      }
      confirmation.branchOptions[index].isSelected = isSelected
      state.removeWorkspaceConfirmation = confirmation
      return .none

    case .removeWorkspacePromptDismissed:
      state.removeWorkspaceConfirmation = nil
      return .none

    case .removeWorkspacePromptConfirmed:
      guard let confirmation = state.removeWorkspaceConfirmation else {
        return .none
      }
      state.removeWorkspaceConfirmation = nil
      guard let repository = state.repositories[id: confirmation.repositoryID],
        !state.removingRepositoryIDs.contains(repository.id)
      else {
        return .none
      }
      state.removingRepositoryIDs.insert(repository.id)
      let selectionWasRemoved =
        state.selection == .repository(repository.id)
        || (state.selectedWorktreeID.map { id in
          repository.worktrees.contains(where: { $0.id == id })
        } ?? false)
      guard confirmation.deleteFiles, let workspace = repository.workspace else {
        return .send(
          .repositoryManagement(
            .repositoryRemoved(repository.id, selectionWasRemoved: selectionWasRemoved)
          )
        )
      }
      let repositoryID = repository.id
      // Workspaces are local folders (docs-ai 084 A4a).
      guard let rootURL = repository.localURL else {
        return .send(
          .repositoryManagement(
            .repositoryRemoved(repository.id, selectionWasRemoved: selectionWasRemoved)
          )
        )
      }
      // Resolve the (source repo, branch) pairs the user opted to delete. The
      // deletion itself is routed through GitClient's guarded entry point so a
      // protected branch (main/master/default) can never be force-deleted.
      let branchDeletions: [WorkspaceBranchDeletion] =
        confirmation.branchOptions
        .filter(\.isSelected)
        .compactMap { option in
          guard let entry = workspace.repositories.first(where: { $0.id == option.id }),
            let sourceLocation = entry.sourceLocation,
            let branchName = entry.branchName
          else {
            return nil
          }
          return WorkspaceBranchDeletion(sourceLocation: sourceLocation, branchName: branchName)
        }
      let gitRunner = Self.workspaceGitRunner(shellClient: shellClient)
      let gitClient = self.gitClient
      return .run { send in
        let failedRepositoryNames = await ProjectWorkspace.removeWorktrees(
          workspace,
          rootURL: rootURL,
          gitRunner: gitRunner
        )
        for deletion in branchDeletions {
          let outcome = try? await gitClient.deleteLocalBranch(
            deletion.branchName,
            URL(fileURLWithPath: deletion.sourceLocation),
            true
          )
          if case .protected? = outcome {
            workspaceRemovalLog.warning(
              "Skipped deleting protected branch \(deletion.branchName) in \(deletion.sourceLocation)"
            )
          }
        }
        // Only delete the workspace folder when every worktree was unregistered;
        // otherwise ask the user, since deleting it would orphan a live worktree
        // registration in the source repository.
        if failedRepositoryNames.isEmpty {
          ProjectWorkspace.removeWorkspaceFolder(at: rootURL)
          await send(
            .repositoryManagement(
              .repositoryRemoved(repositoryID, selectionWasRemoved: selectionWasRemoved)
            )
          )
        } else {
          await send(
            .repositoryManagement(
              .workspaceCleanupReportedFailures(
                repositoryID: repositoryID,
                rootPath: rootURL.path(percentEncoded: false),
                failedRepositoryNames: failedRepositoryNames,
                selectionWasRemoved: selectionWasRemoved
              )
            )
          )
        }
      }

    case .workspaceCleanupReportedFailures(
      let repositoryID,
      let rootPath,
      let failedRepositoryNames,
      let selectionWasRemoved
    ):
      state.alert = workspaceCleanupFailureAlert(
        repositoryID: repositoryID,
        rootPath: rootPath,
        failedRepositoryNames: failedRepositoryNames,
        selectionWasRemoved: selectionWasRemoved
      )
      return .none

    case .requestRemoveFailedRepository(let repositoryID):
      // A remote folder says first what happens to its data (docs-ai 084 C1).
      guard let location = RepositoryLocation(id: repositoryID), location.hostProfileID != nil else {
        return .send(.repositoryManagement(.removeFailedRepository(repositoryID)))
      }
      state.alert = AlertState {
        TextState(String(localized: "Remove project?"))
      } actions: {
        ButtonState(role: .destructive, action: .confirmRemoveFailedRepository(repositoryID)) {
          TextState(String(localized: "Remove project"))
        }
        ButtonState(role: .cancel) {
          TextState(String(localized: "Cancel"))
        }
      } message: {
        TextState(Self.removalMessage(for: location))
      }
      return .none

    case .removeFailedRepository(let repositoryID):
      state.alert = nil
      state.loadFailuresByID.removeValue(forKey: repositoryID)
      state.gitUnavailableRepositoryIDs.remove(repositoryID)
      state.repositoryRoots.removeAll {
        isSameRepositoryPath($0.standardized.id, repositoryID)
      }
      let failedIconCleanup = iconDetectionRemovalEffect(
        repositoryID: repositoryID,
        rootURL: state.repositories[id: repositoryID]?.localURL
      )
      let remainingRoots = state.repositoryRoots
      return .merge(
        failedIconCleanup,
        // A failed repository has no terminal state to prune: its saved layout goes here.
        .run { _ in await terminalClient.send(.discardSavedLayout(repositoryID: repositoryID)) },
        // Failed roots are absent from the loaded models, so a reload may not emit this delegate.
        .send(.delegate(.repositoriesChanged(state.repositories))),
        removeRepositoryEntry(repositoryID, fallbackRoots: remainingRoots)
      )

    case .repositoryRemoved(let repositoryID, let selectionWasRemoved):
      analyticsClient.capture("repository_removed", [String: Any]?.none)
      state.removingRepositoryIDs.remove(repositoryID)
      if selectionWasRemoved {
        state.selection = nil
        state.selectedWorkspaceChildID = nil
        state.shouldSelectFirstAfterReload = true
      }
      let iconCleanup = iconDetectionRemovalEffect(
        repositoryID: repositoryID,
        rootURL: state.repositories[id: repositoryID]?.localURL
      )
      let selectedWorktree = state.worktree(for: state.selectedWorktreeID)
      let remainingRoots = state.repositoryRoots
      return .merge(
        iconCleanup,
        .send(.delegate(.selectedWorktreeChanged(selectedWorktree))),
        removeRepositoryEntry(repositoryID, fallbackRoots: remainingRoots)
      )

    case .repositoryEntryRemoved:
      return loadRepositoriesAfterRemoval(
        knownRemoteRepositories: state.retainedRemoteRepositories, creationGeneration: state.worktreeCreationGeneration)

    case .openRepositorySettings(let repositoryID):
      return .send(.delegate(.openRepositorySettings(repositoryID)))

    case .repositoryIconDetected(let repositoryID, let filename):
      return reduceIconDetected(state: &state, repositoryID: repositoryID, filename: filename)

    case .cancelPendingIconDetections:
      return .cancel(id: Self.iconDetectionUmbrellaID)
    }
  }

  var repositoryManagementReducer: some ReducerOf<Self> {
    Reduce { state, action in
      guard case .repositoryManagement(let action) = action else {
        return .none
      }
      return reduceRepositoryManagement(state: &state, action: action)
    }
  }

  func workspaceCleanupFailureAlert(
    repositoryID: Repository.ID,
    rootPath: String,
    failedRepositoryNames: [String],
    selectionWasRemoved: Bool
  ) -> AlertState<Alert> {
    AlertState {
      TextState(String(localized: "Some worktrees couldn't be removed"))
    } actions: {
      ButtonState(
        role: .destructive,
        action: .confirmWorkspaceRootDeletion(
          repositoryID: repositoryID,
          rootPath: rootPath,
          selectionWasRemoved: selectionWasRemoved
        )
      ) {
        TextState(String(localized: "Delete Folder Anyway"))
      }
      ButtonState(
        role: .cancel,
        action: .keepWorkspaceFolderAfterCleanupFailure(
          repositoryID: repositoryID,
          selectionWasRemoved: selectionWasRemoved
        )
      ) {
        TextState(String(localized: "Keep Folder"))
      }
    } message: {
      TextState(
        String(
          localized: """
            Couldn't unregister worktrees for \(failedRepositoryNames.joined(separator: ", ")). \
            Deleting the workspace folder now would leave those worktrees registered in their source \
            repositories. Delete it anyway?
            """
        )
      )
    }
  }
}

nonisolated private let workspaceRemovalLog = ProwlLogger("workspace")

nonisolated struct WorkspaceBranchDeletion: Sendable, Equatable {
  let sourceLocation: String
  let branchName: String
}

// Path-based URL APIs append a trailing slash only while the directory exists
// on disk, so an ID captured before a deletion may not equal the re-normalized
// entry path afterwards.
nonisolated private func isSameRepositoryPath(_ lhs: String, _ rhs: String) -> Bool {
  comparableRepositoryPath(lhs) == comparableRepositoryPath(rhs)
}

nonisolated private func comparableRepositoryPath(_ path: String) -> String {
  PathPolicy.trimmingTrailingSlashes(path)
}

extension RepositoriesFeature {
  /// Adds folders to the saved project list. The add is not part of `CancelID.load`, so no
  /// reload or removal cancels it, and it cancels no other add (docs-ai 099 A2).
  func addRepositories(_ urls: [URL], origin: RepositoryAddOrigin) -> Effect<Action> {
    .run { send in
      let outcomes = await addRepositoryEntries(urls)
      if case .background(let requestID) = origin {
        BackgroundRepositoryAddEvents.saved(requestID, outcomes: outcomes)
      }
      await send(.repositoryManagement(.repositoriesAdded(origin, outcomes)))
    }
  }

  /// Adds folders to the saved project list and tells what happened to each one. It shows
  /// nothing and selects nothing: the caller decides (docs-ai 099 A2).
  func addRepositoryEntries(_ urls: [URL]) async -> [RepositoryAddOutcome] {
    var resolutions: [RepositoryAddResolution] = []
    for url in urls {
      resolutions.append(await resolveRepositoryAdd(url))
    }
    return await saveRepositoryAdds(resolutions)
  }

  /// The entry that an add of `url` saves: a workspace or a folder that is not a Git
  /// repository is plain, and a folder in a Git repository adds the repository root.
  func resolveRepositoryAdd(_ url: URL) async -> RepositoryAddResolution {
    let requestedPath = url.path(percentEncoded: false)
    let normalizedURL = url.standardizedFileURL
    let normalizedPath = normalizedURL.path(percentEncoded: false)
    if ProjectWorkspace.load(from: normalizedURL) != nil {
      return RepositoryAddResolution(
        requestedPath: requestedPath, entry: PersistedRepositoryEntry(path: normalizedPath, kind: .plain))
    }
    do {
      let root = try await gitClient.repoRoot(url)
      return RepositoryAddResolution(
        requestedPath: requestedPath,
        entry: PersistedRepositoryEntry(path: root.path(percentEncoded: false), kind: .git))
    } catch {
      if normalizedPath.isEmpty {
        return RepositoryAddResolution(requestedPath: requestedPath, failure: .invalid)
      }
      if Self.isNotGitRepositoryError(error) {
        return RepositoryAddResolution(
          requestedPath: requestedPath, entry: PersistedRepositoryEntry(path: normalizedPath, kind: .plain))
      }
      return RepositoryAddResolution(
        requestedPath: requestedPath,
        failure: .failed(Self.openRepositoryFailureMessage(path: normalizedPath, error: error)))
    }
  }

  /// Saves the resolved entries in one change of the saved list. The folder of the coordinators is a project
  /// already, so it is not saved.
  func saveRepositoryAdds(_ resolutions: [RepositoryAddResolution]) async -> [RepositoryAddOutcome] {
    let entries = resolutions.compactMap(\.entry).filter { !Repository.isCoordinatorFolder($0.path) }
    let update = await repositoryPersistence.updateRepositoryEntries { savedEntries in
      entries.isEmpty ? nil : RepositoryEntryNormalizer.normalize(savedEntries + entries)
    }
    return resolutions.map { resolution in
      guard let entry = resolution.entry else {
        return RepositoryAddOutcome(requestedPath: resolution.requestedPath, status: resolution.failure ?? .invalid)
      }
      guard !Repository.isCoordinatorFolder(entry.path) else {
        let folder = PersistedRepositoryEntry(path: Repository.coordinatorFolder.id, kind: .plain)
        return RepositoryAddOutcome(requestedPath: resolution.requestedPath, status: .alreadyAdded(folder))
      }
      if let saveError = update.saveError {
        return RepositoryAddOutcome(
          requestedPath: resolution.requestedPath,
          status: .failed("\(resolution.requestedPath): \(saveError)"))
      }
      guard let path = RepositoryEntryNormalizer.normalize([entry]).first?.path,
        let saved = update.entries.first(where: { $0.path == path })
      else {
        return RepositoryAddOutcome(
          requestedPath: resolution.requestedPath,
          status: .failed(String(localized: "\(resolution.requestedPath): The folder could not be saved.")))
      }
      let wasSaved = update.previous.contains { RepositoryIDNormalizer.normalizeRoot($0.path) == path }
      return RepositoryAddOutcome(
        requestedPath: resolution.requestedPath,
        status: wasSaved ? .alreadyAdded(saved) : .added(saved))
    }
  }

  /// Loads every repository after an add. It reads the saved list when it starts, so it also
  /// shows each change that was saved before, and a later load that replaces it shows this
  /// add too. Like every load, it upgrades the saved entries first.
  func loadRepositoriesAfterAdd(knownRemoteRepositories: [Repository], creationGeneration: Int) -> Effect<Action> {
    .run { send in
      let shownEntries = await shownEntries(await loadPersistedRepositoryEntries())
      let roots = shownEntries.map(\.location)
      let (repositories, failures) = await loadRepositoriesData(
        shownEntries, knownRemoteRepositories: knownRemoteRepositories)
      await send(
        .repositoryManagement(
          .openRepositoriesFinished(
            repositories,
            failures: failures,
            roots: roots,
            reusedRemoteRepositoryIDs: Self.reusedIDs(knownRemoteRepositories, in: repositories),
            creationGeneration: creationGeneration
          )
        ))
    }
    .cancellable(id: CancelID.load, cancelInFlight: true)
  }

  /// Removes a project from the saved list. Like an add, the removal saves outside
  /// `CancelID.load`, so no load cancels it, and the load that shows it starts after it saved.
  func removeRepositoryEntry(_ repositoryID: Repository.ID, fallbackRoots: [RepositoryLocation]) -> Effect<Action> {
    .run { send in
      let storedEntries = await repositoryPersistence.loadRepositoryEntries()
      let loadedEntries = await loadPersistedRepositoryEntries(fallbackRoots: fallbackRoots)
      _ = await repositoryPersistence.updateRepositoryEntries { savedEntries in
        // The fallback list counts only while nothing was saved: an empty list after other
        // changes is a list that they emptied.
        let entries = savedEntries.isEmpty && storedEntries.isEmpty ? loadedEntries : savedEntries
        return entries.filter { !isSameRepositoryPath($0.path, repositoryID) }
      }
      await send(.repositoryManagement(.repositoryEntryRemoved))
    }
  }

  /// Loads every repository after a removal. Like the load after an add, it reads the saved
  /// list when it starts: another change can report before this removal does, and a list
  /// that this removal saved would not have that change.
  func loadRepositoriesAfterRemoval(knownRemoteRepositories: [Repository], creationGeneration: Int) -> Effect<Action> {
    .run { send in
      let shownEntries = await shownEntries(await repositoryPersistence.loadRepositoryEntries())
      let roots = shownEntries.map(\.location)
      let (repositories, failures) = await loadRepositoriesData(
        shownEntries, knownRemoteRepositories: knownRemoteRepositories)
      await send(
        .repositoriesLoaded(
          repositories,
          failures: failures,
          roots: roots,
          animated: true,
          reusedRemoteRepositoryIDs: Self.reusedIDs(knownRemoteRepositories, in: repositories),
          creationGeneration: creationGeneration
        )
      )
    }
    .cancellable(id: CancelID.load, cancelInFlight: true)
  }
}

extension RepositoriesFeature {
  /// Selects the first project that an add on the Mac saved, once a load shows it. Any load
  /// can be the one that shows it: the add's own load, or a removal's load that replaced it.
  /// Only a project that the person on the Mac added takes the selection. A background add
  /// keeps the selection, the focus and the front window (docs-ai 099 A2).
  func selectRepositoryAddedOnTheMac(state: inout State, canSelect: Bool) -> Effect<Action>? {
    let selectableRepositoryIDs = Set(state.repositoryIDsToSelectAfterAdd)
    state.repositoryIDsToSelectAfterAdd = []
    guard canSelect,
      let addedRepository = state.repositories.first(where: { selectableRepositoryIDs.contains($0.id) })
    else { return nil }
    if let worktreeID = addedRepository.worktrees.first?.id {
      return .send(.selectWorktree(worktreeID, focusTerminal: true))
    }
    guard addedRepository.capabilities.supportsRunnableFolderActions else { return nil }
    state.pendingTerminalFocusWorktreeIDs.insert(addedRepository.id)
    return .send(.selectRepository(addedRepository.id))
  }
}

/// One requested folder of an add, before the saved list changes.
nonisolated struct RepositoryAddResolution: Equatable, Sendable {
  let requestedPath: String
  let entry: PersistedRepositoryEntry?
  let failure: RepositoryAddOutcome.Status?

  init(requestedPath: String, entry: PersistedRepositoryEntry) {
    self.requestedPath = requestedPath
    self.entry = entry
    self.failure = nil
  }

  init(requestedPath: String, failure: RepositoryAddOutcome.Status) {
    self.requestedPath = requestedPath
    self.entry = nil
    self.failure = failure
  }
}

extension RepositoriesFeature {
  /// Runs what waited for a load to settle: the folders Finder or the Dock asked to open, or else
  /// the reload that an add/open deferred. An open reloads the whole list, so it covers the reload.
  func effectAfterLoad(state: inout State) -> Effect<Action> {
    if state.canOpenSystemFolders, !state.pendingSystemFolderURLs.isEmpty {
      let urls = state.pendingSystemFolderURLs
      state.pendingSystemFolderURLs = []
      state.needsReloadAfterOpen = false
      return .send(.repositoryManagement(.openRepositories(urls)))
    }
    if state.needsReloadAfterOpen {
      state.needsReloadAfterOpen = false
      return .send(.reloadRepositories(animated: false))
    }
    return .none
  }
}
