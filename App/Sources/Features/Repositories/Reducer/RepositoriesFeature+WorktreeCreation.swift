import ComposableArchitecture
import Foundation

nonisolated private let worktreeCreationLogger = ProwlLogger("WorktreeCreation")

extension RepositoriesFeature {
  // swiftlint:disable:next cyclomatic_complexity function_body_length
  func reduceWorktreeCreation(
    state: inout State,
    action: WorktreeCreationAction
  ) -> Effect<Action> {
    switch action {
    case .promptCanceled, .promptDismissed:
      state.worktreeCreationPrompt = nil
      return .merge(
        .cancel(id: CancelID.worktreePromptLoad),
        .cancel(id: CancelID.worktreePromptValidation),
        .cancel(id: CancelID.branchNameSuggestion)
      )

    case .createRandomWorktree:
      if let selectedRepository = state.selectedRepository,
        !selectedRepository.capabilities.supportsWorktrees
      {
        state.alert = messageAlert(
          title: String(localized: "Unable to create worktree"),
          message: String(localized: "This folder doesn't support worktrees.")
        )
        return .none
      }
      guard let repository = repositoryForWorktreeCreation(state) else {
        let message: String
        if state.listedRepositories.isEmpty {
          message = String(localized: "Open a repository to create a worktree.")
        } else if state.selectedWorktreeID == nil && state.listedRepositories.count > 1 {
          message = String(localized: "Select a worktree to choose which repository to use.")
        } else {
          message = String(localized: "Unable to resolve a repository for the new worktree.")
        }
        state.alert = messageAlert(title: String(localized: "Unable to create worktree"), message: message)
        return .none
      }
      return .send(.worktreeCreation(.createRandomWorktreeInRepository(repository.id)))

    case .createRandomWorktreeInRepository(let repositoryID):
      let repository: Repository
      switch worktreeCreationTarget(repositoryID, state: state) {
      case .success(let target):
        repository = target
      case .failure(let refusal):
        state.alert = messageAlert(title: String(localized: "Unable to create worktree"), message: refusal.message)
        return .none
      }
      @Shared(.settingsFile) var settingsFile
      if !settingsFile.global.promptForWorktreeCreation {
        return .merge(
          .cancel(id: CancelID.worktreePromptLoad),
          .send(
            .worktreeCreation(
              .createWorktreeInRepository(
                repositoryID: repository.id,
                nameSource: .random,
                baseRefSource: .repositorySetting,
                fetchRemote: settingsFile.global.fetchOriginBeforeWorktreeCreation
              )
            )
          )
        )
      }
      @Shared(.repositorySettings(repository.location)) var repositorySettings
      let selectedBaseRef = repositorySettings.worktreeBaseRef
      let repositoryHost = repositoryHost
      let repositoryLocation = repository.location
      return .run { send in
        // A remote repository places worktrees by its host's home; read it alongside the refs.
        async let homeRead = Result { try await repositoryHost.remoteHomeDirectory(in: repositoryLocation) }
        let automaticBaseRef = await repositoryHost.automaticWorktreeBaseRef(in: repositoryLocation) ?? "HEAD"
        guard !Task.isCancelled else {
          return
        }
        let baseRefOptions: [String]
        do {
          let refs = try await repositoryHost.branchRefs(in: repositoryLocation)
          guard !Task.isCancelled else {
            return
          }
          var options = refs
          if !automaticBaseRef.isEmpty, !options.contains(automaticBaseRef) {
            options.append(automaticBaseRef)
          }
          if let selectedBaseRef, !selectedBaseRef.isEmpty, !options.contains(selectedBaseRef) {
            options.append(selectedBaseRef)
          }
          baseRefOptions = options.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        } catch {
          guard !Task.isCancelled else {
            return
          }
          var options: [String] = []
          if !automaticBaseRef.isEmpty {
            options.append(automaticBaseRef)
          }
          if let selectedBaseRef, !selectedBaseRef.isEmpty, !options.contains(selectedBaseRef) {
            options.append(selectedBaseRef)
          }
          baseRefOptions = options
        }
        let remoteHomeDirectory: String?
        switch await homeRead {
        case .success(let home):
          remoteHomeDirectory = home
        case .failure(let error):
          guard !Task.isCancelled else { return }
          await send(.worktreeCreation(.promptLoadFailed(message: error.localizedDescription)))
          return
        }
        guard !Task.isCancelled else {
          return
        }
        await send(
          .worktreeCreation(
            .promptedWorktreeCreationDataLoaded(
              repositoryID: repositoryID,
              baseRefOptions: baseRefOptions,
              automaticBaseRef: automaticBaseRef,
              selectedBaseRef: selectedBaseRef,
              remoteHomeDirectory: remoteHomeDirectory
            )
          )
        )
      }
      .cancellable(id: CancelID.worktreePromptLoad, cancelInFlight: true)

    case .promptLoadFailed(let message):
      state.alert = messageAlert(title: String(localized: "Unable to create worktree"), message: message)
      return .none

    case .promptedWorktreeCreationDataLoaded(
      let repositoryID,
      let baseRefOptions,
      let automaticBaseRef,
      let selectedBaseRef,
      let remoteHomeDirectory
    ):
      guard let repository = state.repositories[id: repositoryID] else {
        return .none
      }
      guard let placement = Self.worktreePlacement(for: repository.location, remoteHomeDirectory: remoteHomeDirectory)
      else {
        state.alert = messageAlert(
          title: String(localized: "Unable to create worktree"),
          message: RemoteRepositoryHostError.connection(.unreachable).localizedDescription)
        return .none
      }
      @Shared(.settingsFile) var settingsFile
      @Shared(.repositorySettings(repository.location)) var repositorySettings
      let defaultWorktreeBaseDirectory = placement.defaultBaseDirectory(
        globalDefaultPath: settingsFile.global.defaultWorktreeBaseDirectoryPath,
        repositoryOverridePath: repositorySettings.worktreeBaseDirectoryPath
      )
      let existingNames = Set(
        repository.worktrees.map(\.name) + baseRefOptions
      )
      let randomPlaceholder =
        WorktreeNameGenerator.nextName(excluding: existingNames)
        ?? "new-worktree"
      state.worktreeCreationPrompt = WorktreeCreationPromptFeature.State(
        repositoryID: repository.id,
        placement: placement,
        repositoryName: repository.name,
        automaticBaseRef: automaticBaseRef,
        baseRefOptions: baseRefOptions,
        branchName: "",
        selectedBaseRef: selectedBaseRef,
        fetchRemote: settingsFile.global.fetchOriginBeforeWorktreeCreation,
        defaultWorktreeBaseDirectory: defaultWorktreeBaseDirectory.path(percentEncoded: false),
        validationMessage: nil,
        isSuggestingName: true,
        randomPlaceholder: randomPlaceholder
      )
      let branchNameSuggestionClient = branchNameSuggestionClient
      let repositoryName = repository.name
      let repositoryLocation = repository.location
      let repositoryHost = repositoryHost
      return .run { send in
        // Base ref options mix local and remote-tracking refs; without the remote part,
        // `origin/` would look like the repository's branch prefix.
        let remotes = (try? await repositoryHost.remoteNames(in: repositoryLocation)) ?? []
        let context = await branchNameSuggestionClient.gatherContext(
          repositoryName,
          repositoryLocation,
          BranchNameSanitizer.branchNames(fromRefs: baseRefOptions, remotes: remotes)
        )
        let suggestion = await branchNameSuggestionClient.suggest(context)
        await send(.worktreeCreationPrompt(.presented(.branchNameSuggestionReceived(suggestion))))
      }
      .cancellable(id: CancelID.branchNameSuggestion, cancelInFlight: true)

    case .startPromptedWorktreeCreation(let repositoryID, let branchName, let baseRef, let placement):
      guard let repository = state.repositories[id: repositoryID] else {
        state.worktreeCreationPrompt = nil
        state.alert = messageAlert(
          title: String(localized: "Unable to create worktree"),
          message: String(localized: "Unable to resolve a repository for the new worktree.")
        )
        return .none
      }
      @Shared(.settingsFile) var settingsFile
      let fetchRemote =
        state.worktreeCreationPrompt?.fetchRemote ?? settingsFile.global.fetchOriginBeforeWorktreeCreation
      state.worktreeCreationPrompt?.validationMessage = nil
      state.worktreeCreationPrompt?.isValidating = true
      let normalizedBranchName = branchName.lowercased()
      if repository.worktrees.contains(where: { $0.name.lowercased() == normalizedBranchName }) {
        state.worktreeCreationPrompt?.isValidating = false
        state.worktreeCreationPrompt?.validationMessage = String(localized: "Branch name already exists.")
        return .none
      }
      let repositoryHost = repositoryHost
      let repositoryLocation = repository.location
      return .run { send in
        let localBranchNames = (try? await repositoryHost.localBranchNames(in: repositoryLocation)) ?? []
        let duplicateMessage =
          localBranchNames.contains(normalizedBranchName)
          ? String(localized: "Branch name already exists.")
          : nil
        await send(
          .worktreeCreation(
            .promptedWorktreeCreationChecked(
              repositoryID: repositoryID,
              branchName: branchName,
              baseRef: baseRef,
              fetchRemote: fetchRemote,
              placement: placement,
              duplicateMessage: duplicateMessage
            )
          )
        )
      }
      .cancellable(id: CancelID.worktreePromptValidation, cancelInFlight: true)

    case .promptedWorktreeCreationChecked(
      let repositoryID,
      let branchName,
      let baseRef,
      let fetchRemote,
      let placement,
      let duplicateMessage
    ):
      guard let prompt = state.worktreeCreationPrompt, prompt.repositoryID == repositoryID else {
        return .none
      }
      state.worktreeCreationPrompt?.isValidating = false
      if let duplicateMessage {
        state.worktreeCreationPrompt?.validationMessage = duplicateMessage
        return .none
      }
      state.worktreeCreationPrompt = nil
      return .send(
        .worktreeCreation(
          .createWorktreeInRepository(
            repositoryID: repositoryID,
            nameSource: .explicit(branchName),
            baseRefSource: .explicit(baseRef),
            fetchRemote: fetchRemote,
            placement: placement
          )
        )
      )

    case .createWorktreeInRepository(
      let repositoryID, let nameSource, let baseRefSource, let fetchRemote, let placement, let origin):
      if case .background(let requestID) = origin {
        state.awaitedBackgroundWorktreeCreationIDs.insert(requestID)
      }
      let repository: Repository
      switch worktreeCreationTarget(repositoryID, state: state) {
      case .success(let target):
        repository = target
      case .failure(let refusal):
        rejectWorktreeCreation(refusal.failure, message: refusal.message, origin: origin, state: &state)
        return .none
      }
      let previousSelection = state.selectedWorktreeID
      let pendingID = "pending:\(uuid().uuidString)"
      @Shared(.settingsFile) var settingsFile
      @Shared(.repositorySettings(repository.location)) var repositorySettings
      let globalDefaultWorktreeBaseDirectoryPath = settingsFile.global.defaultWorktreeBaseDirectoryPath
      let repositoryWorktreeBaseDirectoryPath = repositorySettings.worktreeBaseDirectoryPath
      let selectedBaseRef = repositorySettings.worktreeBaseRef
      let copyIgnoredOnWorktreeCreate =
        repositorySettings.copyIgnoredOnWorktreeCreate ?? settingsFile.global.copyIgnoredOnWorktreeCreate
      let copyUntrackedOnWorktreeCreate =
        repositorySettings.copyUntrackedOnWorktreeCreate ?? settingsFile.global.copyUntrackedOnWorktreeCreate
      state.pendingWorktrees.append(
        PendingWorktree(
          id: pendingID,
          repositoryID: repository.id,
          progress: WorktreeCreationProgress(stage: .loadingLocalBranches)
        )
      )
      // A background creation shows its pending row and leaves the selection as it is.
      if origin == .interactive {
        setSingleWorktreeSelection(pendingID, state: &state, recordHistory: true)
      }
      // The names that other creations in this repository hold count as branches that
      // exist: two attempts for one branch would both reach `git worktree add`, and the
      // cleanup of the one that fails would remove the worktree of the other.
      let heldNames = Set(
        state.worktreeCreationReservations.values.lazy
          .filter { $0.repositoryID == repository.id }
          .compactMap(\.name))
      var requestedName: String?
      if case .explicit(let explicitName) = nameSource {
        let trimmed = explicitName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        requestedName = trimmed.isEmpty ? nil : trimmed
      }
      state.worktreeCreationReservations[pendingID] = WorktreeCreationReservation(
        repositoryID: repository.id, name: requestedName)
      let existingNames = Set(repository.worktrees.map { $0.name.lowercased() }).union(heldNames)
      let repositoryHost = repositoryHost
      let repositoryLocation = repository.location
      let attempt = WorktreeCreationAttempt(
        pendingID: pendingID,
        previousSelection: previousSelection,
        repositoryID: repository.id,
        repositoryLocation: repositoryLocation,
        origin: origin
      )
      return .run { send in
        var newWorktreeName: String?
        var fetchFailure: String?
        var createdWorktreeLocation: RepositoryLocation?
        var branch: WorktreeCreationBranch?
        var progress = WorktreeCreationProgress(stage: .loadingLocalBranches)
        var progressUpdateThrottle = WorktreeCreationProgressUpdateThrottle(
          stride: worktreeCreationProgressUpdateStride
        )
        do {
          await send(
            .worktreeCreation(
              .pendingWorktreeProgressUpdated(
                id: pendingID,
                progress: progress
              )
            )
          )
          let branchNames = try await repositoryHost.localBranchNames(in: repositoryLocation)
          let existing = existingNames.union(branchNames)
          let name: String
          switch nameSource {
          case .random:
            progress.stage = .choosingWorktreeName
            await send(
              .worktreeCreation(
                .pendingWorktreeProgressUpdated(
                  id: pendingID,
                  progress: progress
                )
              )
            )
            let generatedName = await MainActor.run {
              WorktreeNameGenerator.nextName(excluding: existing)
            }
            guard let generatedName else {
              let message = String(
                localized: """
                  All default adjective-animal names are already in use. \
                  Delete a worktree or rename a branch, then try again.
                  """
              )
              await send(
                attempt.failed(
                  .noAvailableName, title: String(localized: "No available worktree names"), message: message)
              )
              return
            }
            name = generatedName
            // Hold the name before the next suspension, so a later creation does not take it.
            progress.worktreeName = name
            await send(.worktreeCreation(.pendingWorktreeProgressUpdated(id: pendingID, progress: progress)))
          case .explicit(let explicitName):
            let trimmed = explicitName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
              await send(
                attempt.failed(
                  .branchNameInvalid, title: String(localized: "Branch name required"),
                  message: String(localized: "Enter a branch name to create a worktree."))
              )
              return
            }
            guard !trimmed.contains(where: \.isWhitespace) else {
              await send(
                attempt.failed(
                  .branchNameInvalid, title: String(localized: "Branch name invalid"),
                  message: String(localized: "Branch names can't contain spaces."))
              )
              return
            }
            guard await repositoryHost.isValidBranchName(trimmed, in: repositoryLocation) else {
              await send(
                attempt.failed(
                  .branchNameInvalid, title: String(localized: "Branch name invalid"),
                  message: String(localized: "Enter a valid git branch name and try again."))
              )
              return
            }
            guard !existing.contains(trimmed.lowercased()) else {
              await send(
                attempt.failed(
                  .branchAlreadyExists, title: String(localized: "Branch name already exists"),
                  message: String(localized: "Choose a different branch name and try again."))
              )
              return
            }
            name = trimmed
          }
          newWorktreeName = name
          progress.worktreeName = name
          // A remote repository places worktrees by its host's home (docs-ai 084 B3d). This
          // runs before the fetch and the file counts, so a host that cannot place the
          // worktree fails before that work.
          let worktreePlacement = try await Self.worktreePlacement(for: repositoryLocation, host: repositoryHost)
          if case .remote = worktreePlacement {
            for path in [repositoryWorktreeBaseDirectoryPath, placement.path]
            where WorktreePlacement.namesAnotherUsersHome(path) {
              throw WorktreePlacementError.anotherUsersHome(path ?? "")
            }
          }
          let worktreeBaseDirectory = worktreePlacement.defaultBaseDirectory(
            globalDefaultPath: globalDefaultWorktreeBaseDirectoryPath,
            repositoryOverridePath: repositoryWorktreeBaseDirectoryPath
          )
          // Resolve an explicit destination from the dialog's name / parent-folder
          // overrides; nil is the default `base/<branch>` placement.
          let directoryOverride = worktreePlacement.resolvedDirectory(
            defaultBaseDirectory: worktreeBaseDirectory,
            nameOverride: placement.name,
            pathOverride: placement.path,
            branchName: name
          )
          // Failure cleanup deletes the directory outright, so it only takes one this attempt creates.
          let worktreeDirectory =
            directoryOverride ?? worktreeBaseDirectory.appending(path: name, directoryHint: .isDirectory)
          // A remote attempt owns only the worktree that its own `git worktree add`
          // registered, which the host reports with the failure; a free destination now
          // does not prove that another creation does not take it first.
          var destinationWasFree = false
          if case .local = repositoryLocation {
            let destinationPath = worktreeDirectory.path(percentEncoded: false)
            if !FileManager.default.fileExists(atPath: destinationPath) {
              destinationWasFree = true
            } else if (try? FileManager.default.contentsOfDirectory(atPath: destinationPath))?.isEmpty != true {
              // `git worktree add` refuses this destination; refuse it before git makes the branch.
              throw WorktreePlacementError.destinationNotEmpty(destinationPath)
            }
          }
          progress.stage = .checkingRepositoryMode
          await send(
            .worktreeCreation(
              .pendingWorktreeProgressUpdated(
                id: pendingID,
                progress: progress
              )
            )
          )
          let isBareRepository = (try? await repositoryHost.isBareRepository(repositoryLocation)) ?? false
          let copyIgnored = isBareRepository ? false : copyIgnoredOnWorktreeCreate
          let copyUntracked = isBareRepository ? false : copyUntrackedOnWorktreeCreate
          progress.stage = .resolvingBaseReference
          await send(
            .worktreeCreation(
              .pendingWorktreeProgressUpdated(
                id: pendingID,
                progress: progress
              )
            )
          )
          let resolvedBaseRef: String
          switch baseRefSource {
          case .repositorySetting:
            if (selectedBaseRef ?? "").isEmpty {
              resolvedBaseRef = await repositoryHost.automaticWorktreeBaseRef(in: repositoryLocation) ?? ""
            } else {
              resolvedBaseRef = selectedBaseRef ?? ""
            }
          case .explicit(let explicitBaseRef):
            if let explicitBaseRef, !explicitBaseRef.isEmpty {
              resolvedBaseRef = explicitBaseRef
            } else {
              resolvedBaseRef = await repositoryHost.automaticWorktreeBaseRef(in: repositoryLocation) ?? ""
            }
          }
          progress.baseRef = resolvedBaseRef
          // No branch or tag name starts with `-`, and `git fetch` and `git branch` read such
          // a ref as an option. So it names no commit, and no git command gets it.
          if resolvedBaseRef.hasPrefix("-") {
            await send(
              attempt.failed(
                .baseRefNotFound(resolvedBaseRef),
                title: String(localized: "Unable to create worktree"),
                message: String(localized: "The base ref \(resolvedBaseRef) does not name a commit.")
              )
            )
            return
          }
          if fetchRemote, !resolvedBaseRef.isEmpty {
            do {
              let remotes = try await repositoryHost.remoteNames(in: repositoryLocation)
              if let matchedRemote = GitRemoteMatcher.remoteToFetch(forBaseRef: resolvedBaseRef, from: remotes) {
                progress.fetchRemoteName = matchedRemote
                progress.stage = .fetchingRemote
                await send(
                  .worktreeCreation(
                    .pendingWorktreeProgressUpdated(
                      id: pendingID,
                      progress: progress
                    )
                  )
                )
                try await repositoryHost.fetchRemote(matchedRemote, in: repositoryLocation)
              }
            } catch {
              let errorMessage = "git fetch failed: \(error.localizedDescription)"
              progress.appendOutputLine(errorMessage, maxLines: worktreeCreationProgressLineLimit)
              fetchFailure = "git fetch failed: \(Self.worktreeCreationErrorDescription(error))"
            }
          }
          // The commit that the branch starts at, which the cleanup compares the branch with.
          // A caller that waits needs a failure that names its cause, and git reports a base
          // ref without a commit only as text. The check is after the fetch, so a ref that
          // the fetch brings counts. Nothing exists yet: there is nothing to clean up.
          // Without a base ref, the branch starts at `HEAD`.
          let checkedRef = resolvedBaseRef.isEmpty ? "HEAD" : resolvedBaseRef
          guard let startCommit = try await repositoryHost.commitID(of: checkedRef, in: repositoryLocation) else {
            await send(
              attempt.failed(
                .baseRefNotFound(checkedRef),
                title: String(localized: "Unable to create worktree"),
                message: String(localized: "The base ref \(checkedRef) does not name a commit.")
              )
            )
            return
          }
          progress.copyIgnored = copyIgnored
          progress.copyUntracked = copyUntracked
          progress.ignoredFilesToCopyCount =
            copyIgnored ? ((try? await repositoryHost.ignoredFileCount(in: repositoryLocation)) ?? 0) : 0
          progress.untrackedFilesToCopyCount =
            copyUntracked ? ((try? await repositoryHost.untrackedFileCount(in: repositoryLocation)) ?? 0) : 0
          progress.stage = .creatingWorktree
          progress.commandText = worktreeCreateCommand(
            baseDirectoryURL: worktreeBaseDirectory,
            name: name,
            copyIgnored: copyIgnored,
            copyUntracked: copyUntracked,
            baseRef: "",
            directoryOverride: worktreeDirectory
          )
          await send(
            .worktreeCreation(
              .pendingWorktreeProgressUpdated(
                id: pendingID,
                progress: progress
              )
            )
          )
          // The cleanup deletes only a branch that this attempt proved that it made. That no
          // branch had the name at the validation is no proof: another tool can make one
          // after it. So git makes the branch first, as its own step: `git branch` refuses a
          // name that exists, and its ref update is atomic. A base ref goes to git by its
          // name, so a remote-tracking branch becomes the upstream, as with
          // `git worktree add -b`; a branch from `HEAD` starts at its commit, as in `wt`.
          do {
            try await repositoryHost.createBranch(
              named: name, in: repositoryLocation, startPoint: resolvedBaseRef.isEmpty ? startCommit : resolvedBaseRef)
          } catch let error as GitClientError where !Task.isCancelled {
            // Git can fail after it wrote the ref, for example when it cannot write the
            // upstream config. The validation found no branch with the name, so a branch with
            // it now is of another tool or of this call: the attempt keeps it and names it,
            // with the error of git. Without the branches, the attempt cannot tell.
            guard let branchNames = try? await repositoryHost.localBranchNames(in: repositoryLocation) else {
              branch = .unconfirmed(name)
              throw error
            }
            if branchNames.contains(name.lowercased()) {
              await send(
                attempt.failed(
                  .branchAlreadyExists, title: String(localized: "Branch name already exists"),
                  message: String(
                    localized: """
                      Git could not create the branch, and a branch with this name exists now. It can be from \
                      this attempt or from another tool: check it before you use or delete it.
                      """),
                  outputTail: Array(
                    Self.worktreeCreationErrorDescription(error).split(whereSeparator: \.isNewline).map(String.init)
                      .suffix(WorktreeCreationOutcome.outputTailLimit)),
                  branch: .unconfirmed(name))
              )
              return
            }
            throw error
          } catch {
            // Git can have made the branch (the connection dropped after the command was
            // sent): the cleanup keeps it, and the failure names it.
            branch = .unconfirmed(name)
            throw error
          }
          branch = .created(name: name, commit: startCommit)
          if destinationWasFree {
            createdWorktreeLocation = Self.location(of: worktreeDirectory, in: repositoryLocation)
          }
          // `wt` checks out a branch that exists only at a given path; without one it stops
          // with "branch exists without worktree". So the destination always goes to `wt`,
          // also for the default placement. `wt` ignores `--from` for a branch that exists.
          let stream = repositoryHost.createWorktreeStream(
            in: repositoryLocation,
            GitWorktreeCreateRequest(
              name: name,
              repoRoot: worktreePlacement.repositoryRootURL,
              baseDirectory: worktreeBaseDirectory,
              copyFiles: GitWorktreeCreateRequest.CopyFiles(ignored: copyIgnored, untracked: copyUntracked),
              baseRef: "",
              directoryOverride: worktreeDirectory
            )
          )
          for try await event in stream {
            switch event {
            case .outputLine(let outputLine):
              let line = outputLine.text.trimmingCharacters(in: .whitespacesAndNewlines)
              guard !line.isEmpty else {
                continue
              }
              progress.appendOutputLine(line, maxLines: worktreeCreationProgressLineLimit)
              if progressUpdateThrottle.recordLine() {
                await send(
                  .worktreeCreation(
                    .pendingWorktreeProgressUpdated(
                      id: pendingID,
                      progress: progress
                    )
                  )
                )
              }
            case .finished(let newWorktree):
              if progressUpdateThrottle.flush() {
                await send(
                  .worktreeCreation(
                    .pendingWorktreeProgressUpdated(
                      id: pendingID,
                      progress: progress
                    )
                  )
                )
              }
              await send(
                .worktreeCreation(
                  .createRandomWorktreeSucceeded(
                    newWorktree,
                    repositoryID: repository.id,
                    pendingID: pendingID,
                    origin: origin,
                    baseRef: resolvedBaseRef,
                    fetchFailure: fetchFailure
                  )
                )
              )
              return
            }
          }
          throw GitClientError.commandFailed(
            command: "wt sw",
            message: String(localized: "Worktree creation finished without a result.")
          )
        } catch {
          // A remote creation reports the worktree that it registered before it failed.
          if let failure = error as? RemoteWorktreeCreationError, let addedPath = failure.addedPath {
            createdWorktreeLocation = Self.location(
              of: URL(filePath: addedPath, directoryHint: .isDirectory), in: repositoryLocation)
          }
          if progressUpdateThrottle.flush() {
            await send(
              .worktreeCreation(
                .pendingWorktreeProgressUpdated(
                  id: pendingID,
                  progress: progress
                )
              )
            )
          }
          await send(
            attempt.failed(
              .creationFailed(Self.worktreeCreationErrorDescription(error)),
              title: String(localized: "Unable to create worktree"),
              message: error.localizedDescription,
              name: newWorktreeName,
              worktreeLocation: createdWorktreeLocation,
              outputTail: Array(progress.outputLines.suffix(WorktreeCreationOutcome.outputTailLimit)),
              branch: branch
            )
          )
        }
      }

    case .pendingWorktreeProgressUpdated(let id, let progress):
      updatePendingWorktreeProgress(id, progress: progress, state: &state)
      if let reservation = state.worktreeCreationReservations[id] {
        if reservation.name == nil, let name = progress.worktreeName {
          state.worktreeCreationReservations[id]?.name = name.lowercased()
        }
        if progress.stage == .creatingWorktree, !reservation.hidesCheckout {
          state.worktreeCreationReservations[id]?.hidesCheckout = true
        }
      }
      return .none

    case .createRandomWorktreeSucceeded(
      let worktree,
      let repositoryID,
      let pendingID,
      let origin,
      let baseRef,
      let fetchFailure
    ):
      analyticsClient.capture("worktree_created", [String: Any]?.none)
      state.pendingSetupScriptWorktreeIDs.insert(worktree.id)
      // The first tab of a background creation opens without the focus.
      if origin == .interactive {
        state.pendingTerminalFocusWorktreeIDs.insert(worktree.id)
      }
      state.$prowlCreatedWorktreeIDs.withLock {
        if !$0.contains(worktree.id) {
          $0.append(worktree.id)
        }
      }
      removePendingWorktree(pendingID, state: &state)
      // The worktree is in the repository now, so its name needs no reservation.
      state.worktreeCreationReservations.removeValue(forKey: pendingID)
      // The person can select the pending row of a background creation; then the selection
      // follows it, as for a creation from the Mac.
      let followsPendingRow = state.selection == .worktree(pendingID)
      if followsPendingRow {
        setSingleWorktreeSelection(worktree.id, state: &state, recordHistory: false)
      }
      insertWorktree(worktree, repositoryID: repositoryID, state: &state)
      // A load or a poll that read the repository before now lacks the worktree.
      state.worktreeCreationGeneration += 1
      state.lastWorktreeCreationGenerations[repositoryID] = state.worktreeCreationGeneration
      if case .background(let requestID) = origin {
        recordBackgroundWorktreeCreationOutcome(
          .created(
            WorktreeCreationOutcome.Created(
              worktree: worktree, repositoryID: repositoryID, baseRef: baseRef, fetchFailure: fetchFailure)),
          requestID: requestID,
          state: &state
        )
      }
      var effects: [Effect<Action>] = [
        .send(.reloadRepositories(animated: false)),
        .send(.delegate(.repositoriesChanged(state.repositories))),
      ]
      // The delegate resets the state of the selected worktree in the app, so a background
      // creation that left the selection alone does not send it.
      if origin == .interactive || followsPendingRow {
        effects.append(.send(.delegate(.selectedWorktreeChanged(state.worktree(for: state.selectedWorktreeID)))))
      }
      effects.append(.send(.delegate(.worktreeCreated(worktree))))
      return .merge(effects)

    case .createRandomWorktreeFailed(
      let title,
      let message,
      let pendingID,
      let previousSelection,
      let repositoryID,
      let repositoryLocation,
      let name,
      let worktreeLocation,
      let failure,
      let origin,
      let outputTail,
      let branch
    ):
      // A creation from the Mac selected its pending row without a delegate, so its failure
      // compares with the selection from before the creation. A background creation never
      // changed the selection: only this failure can change it, when the person selected the
      // pending row. A selection that the person made meanwhile is not a change.
      let comparedSelection = origin == .interactive ? previousSelection : state.selectedWorktreeID
      let previousSelectedWorktree = state.worktree(for: comparedSelection)
      removePendingWorktree(pendingID, state: &state)
      restoreSelection(previousSelection, pendingID: pendingID, state: &state)
      let cleanup = cleanupFailedWorktree(
        repositoryID: repositoryID,
        repositoryLocation: repositoryLocation,
        name: name,
        worktreeLocation: worktreeLocation,
        state: &state
      )
      let createdBranch: (name: String, commit: String)? =
        if case .created(let name, let commit)? = branch { (name, commit) } else { nil }
      let unconfirmedBranch: String? = if case .unconfirmed(let name)? = branch { name } else { nil }
      let outcome = WorktreeCreationOutcome.failed(failure, outputTail: outputTail, keptBranch: unconfirmedBranch)
      // A cleanup runs when the attempt left a worktree, a folder or a branch that it made.
      let cleanupWorktree = cleanup.worktree
      let cleansUp = cleanupWorktree != nil || createdBranch != nil
      switch origin {
      case .interactive:
        state.alert = messageAlert(title: title, message: message)
      case .background(let requestID):
        // With a cleanup, the outcome waits for its end (`creationCleanupFinished`).
        if !cleansUp {
          recordBackgroundWorktreeCreationOutcome(outcome, requestID: requestID, state: &state)
        }
      }
      let selectedWorktree = state.worktree(for: state.selectedWorktreeID)
      let selectionChanged = selectionDidChange(
        previousSelectionID: comparedSelection,
        previousSelectedWorktree: previousSelectedWorktree,
        selectedWorktreeID: state.selectedWorktreeID,
        selectedWorktree: selectedWorktree
      )
      // The attempt holds its name until its cleanup ends: the cleanup removes the worktree
      // at its destination on its branch, and the branch.
      let holdsName = state.worktreeCreationReservations[pendingID] != nil
      if !cleansUp {
        state.worktreeCreationReservations.removeValue(forKey: pendingID)
      }
      var effects: [Effect<Action>] = []
      if cleanup.didRemoveWorktree {
        effects.append(.send(.delegate(.repositoriesChanged(state.repositories))))
      }
      if selectionChanged {
        effects.append(.send(.delegate(.selectedWorktreeChanged(selectedWorktree))))
      }
      if cleanup.didUpdatePinned {
        let pinnedWorktreeIDs = state.pinnedWorktreeIDs
        effects.append(
          .run { _ in
            await repositoryPersistence.savePinnedWorktreeIDs(pinnedWorktreeIDs)
          }
        )
      }
      if cleanup.didUpdateOrder {
        let worktreeOrderByRepository = state.worktreeOrderByRepository
        effects.append(
          .run { _ in
            await repositoryPersistence.saveWorktreeOrderByRepository(worktreeOrderByRepository)
          }
        )
      }
      if cleansUp {
        let repositoryLocation = cleanupWorktree?.repositoryLocation ?? repositoryLocation
        let repositoryHost = repositoryHost
        let reportsEnd = holdsName || origin != .interactive
        effects.append(
          .run { send in
            if let cleanupWorktree {
              let branch = cleanupWorktree.name
              // Git lists a remote worktree by its physical path; the destination was placed
              // by text, so resolve it on the host before comparing.
              let destination = await repositoryHost.physicalLocation(cleanupWorktree.location)
              // Another creation can register this destination first; its worktree is not ours.
              let registered = (try? await repositoryHost.worktrees(in: repositoryLocation)) ?? []
              let ownedWorktree = await MainActor.run {
                registered.first { worktree in
                  Self.isSameDestination(worktree.location, destination) && worktree.name == branch
                }
              }
              if let ownedWorktree {
                try? await repositoryHost.removeWorktree(ownedWorktree, deleteBranch: false)
              }
            }
            _ = try? await repositoryHost.pruneWorktrees(in: repositoryLocation)
            var outcome = outcome
            if let createdBranch,
              await !Self.deleteCreatedBranch(
                createdBranch.name, at: createdBranch.commit, in: repositoryLocation, host: repositoryHost)
            {
              outcome = .failed(failure, outputTail: outputTail, keptBranch: createdBranch.name)
            }
            if reportsEnd {
              await send(.worktreeCreation(.creationCleanupFinished(pendingID, origin: origin, outcome: outcome)))
            }
            await send(.reloadRepositories(animated: true))
          }
        )
      }
      return .merge(effects)

    case .backgroundCreationOutcomeConsumed(let requestID):
      state.awaitedBackgroundWorktreeCreationIDs.remove(requestID)
      state.backgroundWorktreeCreationOutcomes.removeValue(forKey: requestID)
      return .none

    case .creationCleanupFinished(let pendingID, let origin, let outcome):
      state.worktreeCreationReservations.removeValue(forKey: pendingID)
      if case .background(let requestID) = origin {
        recordBackgroundWorktreeCreationOutcome(outcome, requestID: requestID, state: &state)
      }
      return .none

    case .consumeSetupScript(let id):
      state.pendingSetupScriptWorktreeIDs.remove(id)
      return .none

    case .consumeTerminalFocus(let id):
      state.pendingTerminalFocusWorktreeIDs.remove(id)
      return .none
    }
  }

  var worktreeCreationReducer: some ReducerOf<Self> {
    Reduce { state, action in
      guard case .worktreeCreation(let action) = action else {
        return .none
      }
      return reduceWorktreeCreation(state: &state, action: action)
    }
  }
}

/// What each end of one creation attempt carries back to the reducer.
nonisolated struct WorktreeCreationAttempt: Sendable {
  let pendingID: Worktree.ID
  let previousSelection: Worktree.ID?
  let repositoryID: Repository.ID
  let repositoryLocation: RepositoryLocation
  let origin: WorktreeCreationOrigin

  /// The action for a failed attempt. `title` and `message` are the alert of a creation from
  /// the Mac. `name` and `worktreeLocation` are the branch and the folder that the attempt
  /// made, for the cleanup; nil when it made none. `branch` is the branch that the attempt
  /// asked git to make; nil when it did not ask.
  func failed(
    _ failure: WorktreeCreationFailure,
    title: String,
    message: String,
    name: String? = nil,
    worktreeLocation: RepositoryLocation? = nil,
    outputTail: [String] = [],
    branch: WorktreeCreationBranch? = nil
  ) -> RepositoriesFeature.Action {
    .worktreeCreation(
      .createRandomWorktreeFailed(
        title: title,
        message: message,
        pendingID: pendingID,
        previousSelection: previousSelection,
        repositoryID: repositoryID,
        repositoryLocation: repositoryLocation,
        name: name,
        worktreeLocation: worktreeLocation,
        failure: failure,
        origin: origin,
        outputTail: outputTail,
        branch: branch
      )
    )
  }
}

/// Why a worktree creation cannot start in a repository.
nonisolated struct WorktreeCreationRefusal: Error, Equatable {
  let failure: WorktreeCreationFailure
  /// The text of the alert for the person on the Mac.
  let message: String
}

extension RepositoriesFeature {
  /// The repository for a new worktree, or why a creation cannot start in it. The menu, the
  /// creation panel and a caller that waits make the same checks.
  func worktreeCreationTarget(
    _ repositoryID: Repository.ID, state: State
  ) -> Result<Repository, WorktreeCreationRefusal> {
    guard let repository = state.repositories[id: repositoryID] else {
      return .failure(
        WorktreeCreationRefusal(
          failure: .repositoryNotFound,
          message: String(localized: "Unable to resolve a repository for the new worktree.")))
    }
    guard repository.capabilities.supportsWorktrees else {
      return .failure(
        WorktreeCreationRefusal(
          failure: .notGitRepository, message: String(localized: "This folder doesn't support worktrees.")))
    }
    if let reason = repository.availability(of: .worktreeCreation).unavailableReason {
      return .failure(WorktreeCreationRefusal(failure: .creationFailed(reason.message), message: reason.message))
    }
    if state.removingRepositoryIDs.contains(repository.id) {
      return .failure(
        WorktreeCreationRefusal(
          failure: .repositoryBeingRemoved, message: String(localized: "This repository is being removed.")))
    }
    return .success(repository)
  }

  /// A creation that cannot start: an alert for the person on the Mac, the outcome for a
  /// caller that waits.
  func rejectWorktreeCreation(
    _ failure: WorktreeCreationFailure,
    message: String,
    origin: WorktreeCreationOrigin,
    state: inout State
  ) {
    switch origin {
    case .interactive:
      state.alert = messageAlert(title: String(localized: "Unable to create worktree"), message: message)
    case .background(let requestID):
      recordBackgroundWorktreeCreationOutcome(.failed(failure, outputTail: []), requestID: requestID, state: &state)
    }
  }

  /// The description of a creation error for a caller that waits. A failed git command is
  /// in fixed English with the output of git, because a CLI caller reads it; any other
  /// error has its own description.
  nonisolated static func worktreeCreationErrorDescription(_ error: any Error) -> String {
    let error = (error as? RemoteWorktreeCreationError)?.underlying ?? error
    if case GitClientError.commandFailed(let command, let message) = error {
      return message.isEmpty ? "Git command failed: \(command)" : "Git command failed: \(command)\n\(message)"
    }
    return error.localizedDescription
  }

  /// Deletes the branch that a failed attempt made at `commit`; true when git deleted it.
  /// Each step keeps the branch when it fails or finds a reason to keep it:
  ///
  /// - A protected name (`main`, `master`, the default branch) stays.
  /// - A branch that a worktree has checked out stays (`git worktree list --porcelain`).
  /// - `git update-ref -d` with the old value deletes the branch only while it is at
  ///   `commit`, in one locked update: a branch that got a commit after the attempt made it
  ///   stays, also when the commit comes during the cleanup. `git branch -D` would delete it.
  ///
  /// A checkout that starts after the list is not seen (013.003, known limits). The update
  /// leaves the upstream that `git branch` set, so the `branch.<name>` section goes after
  /// it, unless a branch with the name exists again: that config can be of the new branch.
  nonisolated static func deleteCreatedBranch(
    _ name: String, at commit: String, in repository: RepositoryLocation, host: RepositoryHost
  ) async -> Bool {
    let ref = "refs/heads/\(name)"
    do {
      guard try await !host.protectedBranchNames(in: repository).contains(name.lowercased()) else { return false }
      guard try await !host.checkedOutBranchRefs(in: repository).contains(ref) else { return false }
      try await host.deleteBranch(named: name, ifAt: commit, in: repository)
    } catch {
      return false
    }
    // The branch is gone, so a failure here does not keep it.
    do {
      guard try await host.commitID(of: ref, in: repository) == nil else { return true }
      try await host.removeBranchConfig(named: name, in: repository)
    } catch {
      worktreeCreationLogger.warning("The config of a deleted branch stays", error: error)
    }
    return true
  }

  /// Keeps the outcome for its caller. A caller that gave up does not take it, so it is not
  /// kept.
  func recordBackgroundWorktreeCreationOutcome(
    _ outcome: WorktreeCreationOutcome,
    requestID: UUID,
    state: inout State
  ) {
    guard state.awaitedBackgroundWorktreeCreationIDs.contains(requestID) else { return }
    state.backgroundWorktreeCreationOutcomes[requestID] = outcome
  }

  /// Marks each created worktree that the state has after a live load, and takes the
  /// worktree of the state: its ID is the ID that the app keeps (a creation and a load can
  /// spell one folder in two ways). Call it after the load is applied.
  ///
  /// `loadedRepositoryIDs` are the repositories that the load answered for. A repository
  /// that failed to load is not one of them, and neither is a repository that a refresh of
  /// another repository only carried along: for them the state shows the worktree that the
  /// creation put there, which is no evidence that git lists it.
  func settleBackgroundWorktreeCreations(loadedRepositoryIDs: Set<Repository.ID>, state: inout State) {
    for (requestID, outcome) in state.backgroundWorktreeCreationOutcomes {
      guard case .created(var created) = outcome, !created.isLoaded,
        loadedRepositoryIDs.contains(created.repositoryID),
        let repository = state.repositories[id: created.repositoryID],
        let worktree = repository.worktrees[id: created.worktree.id]
          ?? repository.worktrees.first(where: {
            Self.isSameDestination($0.location, created.worktree.location)
          })
      else { continue }
      created.worktree = worktree
      created.isLoaded = true
      state.backgroundWorktreeCreationOutcomes[requestID] = .created(created)
    }
  }
}

extension RepositoriesFeature {
  /// The placement of new worktrees in `repository`; nil for a remote repository whose
  /// host's home is unknown.
  nonisolated static func worktreePlacement(
    for repository: RepositoryLocation, remoteHomeDirectory: String?
  ) -> WorktreePlacement? {
    switch repository {
    case .local(let url):
      return .local(repositoryRootURL: url)
    case .remote(_, let path):
      guard let remoteHomeDirectory else { return nil }
      return .remote(repositoryPath: path, homeDirectory: remoteHomeDirectory)
    }
  }

  /// The placement of new worktrees in `repository`, reading the host's home for a remote one.
  nonisolated static func worktreePlacement(
    for repository: RepositoryLocation, host: RepositoryHost
  ) async throws -> WorktreePlacement {
    let home = try await host.remoteHomeDirectory(in: repository)
    guard let placement = worktreePlacement(for: repository, remoteHomeDirectory: home) else {
      throw RepositoryHostError.remoteUnavailable(repository)
    }
    return placement
  }

  /// A destination folder as a location on the repository's host.
  nonisolated static func location(of directory: URL, in repository: RepositoryLocation) -> RepositoryLocation {
    switch repository {
    case .local:
      return .local(directory.standardizedFileURL)
    case .remote(let hostProfileID, _):
      return .remote(
        hostProfileID: hostProfileID, path: RemotePaths.canonicalPath(directory.path(percentEncoded: false)))
    }
  }

  /// Whether two worktree folders are the same: local paths as the file system compares
  /// them, host paths as text on the same host.
  @MainActor
  static func isSameDestination(_ lhs: RepositoryLocation, _ rhs: RepositoryLocation) -> Bool {
    switch (lhs, rhs) {
    case (.local(let lhsURL), .local(let rhsURL)):
      comparableWorktreePath(lhsURL) == comparableWorktreePath(rhsURL)
    case (.remote(let lhsHost, let lhsPath), .remote(let rhsHost, let rhsPath)):
      lhsHost == rhsHost && RemotePaths.components(lhsPath) == RemotePaths.components(rhsPath)
    default:
      false
    }
  }
}
