import Combine
import ComposableArchitecture
import Foundation
import ProwlCLIShared

/// Settings › Sync (docs-ai 102 S4): connect `config/` to a Git repository, show the state, sync,
/// and hand off a conflict. The page calls the same shared operations as `prowl sync`, and one lock
/// keeps the two from running at the same time.
///
/// The page is busy from the first request of a chain to the status read at its end, so its own
/// status read never holds the lock when the user can start the next request.
@Reducer
struct SyncSettingsFeature {
  enum Operation: Equatable {
    case movingFile
    case checking
    case connecting
    case syncing(SyncTransferAction)
    case aborting
    case disconnecting
  }

  enum RemoteMode: String, Equatable, CaseIterable {
    case url
    case create
  }

  /// A push that stopped at findings. **Send Anyway** repeats it, and only these findings may pass.
  struct FindingsPrompt: Equatable {
    let details: SyncFindingsDetails
    let action: SyncTransferAction
  }

  @ObservableState
  struct State: Equatable {
    @SharedReader(.userGlobalSettings) var settings
    var profileFiles: [SyncProfileFile] = []
    var profilePath: [UUID] = []

    var syncProfiles: [AgentProfile] {
      // The profile list owns order and icons. A file name or display name cannot identify a profile.
      let ids = Set(profileFiles.map(\.profileID))
      return settings.agentProfiles.filter { $0.bindsDedicatedHome && ids.contains($0.id) }
    }

    var status: SyncStatusPayload?
    var operation: Operation?
    var remoteMode: RemoteMode = .url
    var remoteURL = ""
    var branch = ""
    var repositoryName = "prowl-settings"
    var gitHubSignedIn = false
    /// The request of Connect, fixed when the user pressed it: later edits of the fields do not
    /// change where the probe, the choice and the setup go.
    var submittedRequest: GitSyncSetupRequest?
    /// The conflict of a merge in progress, and the action that stopped in it.
    var conflict: SyncConflictDetails?
    var conflictAction: SyncTransferAction = .pull
    /// The validated record of the merge that `conflict` belongs to.
    var conflictRecord: ConfigSyncPendingConflict?
    /// `conflict` came from a run that just stopped; the next status gives its record.
    var conflictFromRun = false
    /// The error of the last request; a status read does not replace it.
    var failure: ConfigSyncFailure?
    /// The page is on screen. A request runs on when the user leaves, so its error can arrive unseen.
    var isPageShown = false
    /// The user had the page on screen with `failure`: the next visit drops it.
    var failureWasShown = false
    /// The status could not be read (for example another sync holds the lock).
    var loadFailure: ConfigSyncFailure?
    var lastResult: SyncTransferPayload?
    var findingsPrompt: FindingsPrompt?
    @Presents var alert: AlertState<Alert>?

    /// Automatic sync (S5), from the engine of `AppFeature`.
    @Shared(.configAutoSync) var autoSync
    /// A status read waits for the end of an automatic run, which holds the lock.
    var hasDeferredRead = false
    /// A request of this page, or an automatic run: both hold the lock.
    var isBusy: Bool { operation != nil || autoSync.isRunning }
    var isAutomaticSyncOn: Bool { autoSync.snapshot.isEnabled }
    /// The same predicate as the sidebar mark: a stored pause, or a sync conflict, with it on.
    var automaticSyncNeedsAttention: Bool { autoSync.needsAttention }
    var automaticPause: ConfigSyncAutoSync.Pause? { isAutomaticSyncOn ? autoSync.snapshot.autoSync?.pause : nil }

    mutating func report(_ failure: ConfigSyncFailure) {
      self.failure = failure
      failureWasShown = isPageShown
    }
    var isConnected: Bool { status?.state == .connected }

    var continueAction: SyncTransferAction { conflictAction }

    /// A merge, rebase or other Git operation is in progress, or a file is unmerged: Prowl does not
    /// sync, connect or disconnect until the user finished it.
    var hasUnfinishedGitWork: Bool {
      status?.gitOperation != nil || !(status?.unmergedPaths.isEmpty ?? true)
    }

    /// Stop Syncing would leave a conflict that only the connection can finish, so it waits for a
    /// reliable status without one.
    var canDisconnect: Bool {
      !isBusy && conflict == nil && loadFailure == nil && !hasUnfinishedGitWork
    }

    func canMove(_ file: SyncProfileFile) -> Bool {
      isConnected && canDisconnect && file.isActive && (file.linkState == .local || file.linkState == .missing)
        && profileFiles.contains(file)
    }

    var canConnect: Bool {
      guard !isBusy, !hasUnfinishedGitWork else { return false }
      switch remoteMode {
      case .url: return !remoteURL.trimmingCharacters(in: .whitespaces).isEmpty
      case .create: return gitHubSignedIn && !repositoryName.trimmingCharacters(in: .whitespaces).isEmpty
      }
    }

    fileprivate func request() -> GitSyncSetupRequest {
      let branch = branch.trimmingCharacters(in: .whitespaces)
      let remote: GitSyncSetupRequest.Remote =
        switch remoteMode {
        case .url: .url(remoteURL.trimmingCharacters(in: .whitespaces))
        case .create: .create(repositoryName.trimmingCharacters(in: .whitespaces))
        }
      // A connection made here syncs automatically while Prowl is open (S5).
      return GitSyncSetupRequest(remote: remote, branch: branch.isEmpty ? nil : branch, enablesAutomaticSync: true)
    }
  }

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    case task
    case pageDisappeared
    case refresh
    case inspectProfileFiles
    case profileFilesLoaded([SyncProfileFile])
    case moveFileTapped(SyncProfileFile)
    case fileMoved(ConfigSyncFailure?)
    case statusLoaded(Result<SyncStatusPayload, ConfigSyncFailure>)
    case gitHubChecked(Bool)
    case connectTapped
    case probeCompleted(Result<SyncSetupPayload, ConfigSyncFailure>)
    case setupCompleted(Result<SyncSetupPayload, ConfigSyncFailure>)
    case syncTapped(SyncTransferAction)
    case transferCompleted(Result<SyncTransferPayload, ConfigSyncFailure>)
    case pushAnywayTapped
    case findingsDismissed
    case abortTapped
    case abortCompleted(Result<SyncAbortPayload, ConfigSyncFailure>)
    case disconnectTapped
    case disconnectCompleted(Result<SyncDisconnectPayload, ConfigSyncFailure>)
    case copyPromptTapped
    case showInFinderTapped(String?)
    case cancelTapped
    case automaticSyncToggled(Bool)
    case resumeAutomaticSyncTapped
    case automaticSyncChanged(Result<Bool, ConfigSyncFailure>)
    case engineChanged(previous: EngineSignal, current: EngineSignal)
    case delegate(Delegate)
    case alert(PresentationAction<Alert>)
  }

  /// What of the engine state makes the page read the status: a finished run that wrote, the end
  /// of a run (for a deferred read), or a sync conflict or Git work that came or went (a CLI run).
  nonisolated struct EngineSignal: Equatable, Sendable {
    var finishedRuns: Int
    var isRunning: Bool
    var hasSyncConflict: Bool
    var hasGitWork: Bool

    init(_ status: ConfigAutoSyncStatus) {
      finishedRuns = status.finishedRuns
      isRunning = status.isRunning
      hasSyncConflict = status.snapshot.hasSyncConflict
      hasGitWork = status.snapshot.hasGitWork
    }
  }

  @CasePathable
  enum Delegate: Equatable {
    /// The engine reads `sync.json` again; after a resume it also runs once now.
    case automaticSyncChanged(resumed: Bool)
  }

  enum Alert: Equatable {
    case moveFile(SyncProfileFile)
    case merge
    case replaceLocal
    case disconnect
  }

  private nonisolated enum CancelID {
    case operation
    case engine
    case inspection
  }

  @Dependency(ConfigSyncClient.self) private var client
  @Dependency(\.continuousClock) private var clock

  var body: some Reducer<State, Action> {
    BindingReducer()
    Reduce { state, action in
      switch action {
      case .binding:
        return .none

      case .task:
        // A new visit drops an error that the user saw; an error that arrived while the page was
        // away shows now, once.
        state.isPageShown = true
        if state.failure != nil {
          if state.failureWasShown, !state.isBusy { state.failure = nil } else { state.failureWasShown = true }
        }
        return .merge(
          .send(.refresh),
          .run { [client] send in await send(.gitHubChecked(await client.gitHubSignedIn())) },
          .run { [autoSync = state.$autoSync] send in
            var previous = EngineSignal(autoSync.wrappedValue)
            for await signal in autoSync.publisher.map(EngineSignal.init).removeDuplicates().values {
              guard signal != previous else { continue }
              defer { previous = signal }
              await send(.engineChanged(previous: previous, current: signal))
            }
          }
          .cancellable(id: CancelID.engine, cancelInFlight: true)
        )

      case .engineChanged(let previous, let signal):
        guard state.operation == nil, !signal.isRunning else { return .none }
        // A run that wrote, or a conflict or Git work that came or went (also from the CLI). The
        // end of a skip reads only when a read waited for it.
        let changed =
          signal.finishedRuns != previous.finishedRuns || signal.hasSyncConflict != previous.hasSyncConflict
          || signal.hasGitWork != previous.hasGitWork
        guard changed || state.hasDeferredRead else { return .none }
        state.hasDeferredRead = false
        return refresh(&state)

      case .automaticSyncToggled(let enabled):
        guard !state.isBusy else { return .none }
        return .run { [client] send in
          await send(
            .automaticSyncChanged(await Self.catching { try await client.setAutomaticSync(enabled) }.map { false }))
        }

      case .resumeAutomaticSyncTapped:
        // The page status is fresh; the shared library checks the folder again under the lock.
        guard !state.isBusy, !state.hasUnfinishedGitWork else { return .none }
        return .run { [client] send in
          await send(.automaticSyncChanged(await Self.catching { try await client.resumeAutomaticSync() }.map { true }))
        }

      case .automaticSyncChanged(.success(let resumed)):
        return .send(.delegate(.automaticSyncChanged(resumed: resumed)))

      case .automaticSyncChanged(.failure(let failure)):
        state.report(failure)
        return .none

      case .delegate:
        return .none

      case .refresh:
        // During an automatic run the lock is taken; the page reads the status when it ends.
        guard state.operation == nil else { return .none }
        guard !state.autoSync.isRunning else {
          state.hasDeferredRead = true
          return .none
        }
        return refresh(&state)

      case .inspectProfileFiles:
        guard state.isConnected, !state.isBusy else { return .none }
        return .run { [client] send in
          await send(.profileFilesLoaded(await client.profileFiles()))
        }
        .cancellable(id: CancelID.inspection, cancelInFlight: true)

      case .profileFilesLoaded(let files):
        state.profileFiles = files
        if let selected = state.profilePath.last, !files.contains(where: { $0.profileID == selected }) {
          state.profilePath.removeAll()
          // A question about a file of the closed page must not move to the root page.
          state.alert = nil
        }
        return .none

      case .moveFileTapped(let file):
        guard state.canMove(file) else { return .none }
        state.alert = Self.moveAlert(file)
        return .none

      case .alert(.presented(.moveFile(let file))):
        guard state.canMove(file) else { return .none }
        state.operation = .movingFile
        state.failure = nil
        return .run { [client] send in
          do {
            try await client.moveProfileFile(file)
            await send(.fileMoved(nil))
          } catch {
            await send(.fileMoved(ConfigSyncFailure(error)))
          }
        }

      case .fileMoved(let failure):
        if let failure { state.report(failure) }
        return refresh(&state)

      case .statusLoaded(.success(let status)):
        state.operation = nil
        state.loadFailure = nil
        state.status = status
        reconcileConflict(&state)
        // Git work changes only `.git`, which the engine does not watch: a fresh read that differs
        // from the engine's snapshot makes the engine read it again (the badge, Resume).
        let hasGitWork = status.gitOperation != nil || !status.unmergedPaths.isEmpty
        guard status.state == .connected, hasGitWork != state.autoSync.snapshot.hasGitWork else { return .none }
        return .send(.delegate(.automaticSyncChanged(resumed: false)))

      case .statusLoaded(.failure(let failure)):
        state.operation = nil
        state.loadFailure = failure
        return .none

      case .pageDisappeared:
        state.isPageShown = false
        return .merge(.cancel(id: CancelID.engine), .cancel(id: CancelID.inspection))

      case .gitHubChecked(let signedIn):
        state.gitHubSignedIn = signedIn
        return .none

      case .connectTapped:
        guard state.canConnect else { return .none }
        let request = state.request()
        state.submittedRequest = request
        state.operation = .connecting
        state.failure = nil
        var dryRun = request
        dryRun.dryRun = true
        let probe = dryRun
        return .run { [client] send in
          await send(.probeCompleted(await Self.catching { try await client.setup(probe) }))
        }
        .cancellable(id: CancelID.operation, cancelInFlight: true)

      case .probeCompleted(.success):
        guard let request = state.submittedRequest else { return .none }
        return setup(request)

      case .probeCompleted(.failure(let failure)):
        guard failure.code == ConfigSyncErrorCode.choiceRequired else {
          state.report(failure)
          state.submittedRequest = nil
          return refresh(&state)
        }
        // The page stays busy until the user chose: nothing else may start meanwhile.
        state.alert = Self.choiceAlert
        return .none

      case .setupCompleted(.success):
        state.submittedRequest = nil
        // The first sync: a first push, or the first merge of the two sets of settings.
        state.operation = .syncing(.sync)
        return transfer(.sync, approved: [])

      case .setupCompleted(.failure(let failure)):
        state.submittedRequest = nil
        state.report(failure)
        return refresh(&state)

      case .syncTapped(let action):
        // Finish continues a merge; any other Git work blocks a sync.
        guard !state.isBusy, !state.hasUnfinishedGitWork || state.conflict != nil else { return .none }
        state.operation = .syncing(action)
        state.failure = nil
        state.findingsPrompt = nil
        return transfer(action, approved: [])

      case .transferCompleted(.success(let result)):
        state.lastResult = result
        state.failure = nil
        return refresh(&state)

      case .transferCompleted(.failure(let failure)):
        let action: SyncTransferAction = if case .syncing(let action) = state.operation { action } else { .sync }
        state.lastResult = nil
        if let conflict = failure.conflict {
          state.conflict = conflict
          state.conflictAction = Self.action(of: conflict)
          state.conflictFromRun = true
        } else if failure.code == ConfigSyncErrorCode.findingsBlockPush, let details = failure.findings {
          // A push finding can be sent after the user checked it; a commit finding cannot: the
          // user removes the value from the file.
          state.findingsPrompt = FindingsPrompt(details: details, action: action)
        } else {
          state.report(failure)
        }
        return refresh(&state)

      case .pushAnywayTapped:
        guard let prompt = state.findingsPrompt, !state.isBusy else { return .none }
        state.findingsPrompt = nil
        state.operation = .syncing(prompt.action)
        return transfer(prompt.action, approved: prompt.details.findings)

      case .findingsDismissed:
        state.findingsPrompt = nil
        return .none

      case .abortTapped:
        guard !state.isBusy else { return .none }
        state.operation = .aborting
        state.failure = nil
        return .run { [client] send in
          await send(.abortCompleted(await Self.catching { try await client.abort() }))
        }
        .cancellable(id: CancelID.operation, cancelInFlight: true)

      case .abortCompleted(.success):
        state.conflict = nil
        return refresh(&state)

      case .abortCompleted(.failure(let failure)):
        state.report(failure)
        return refresh(&state)

      case .disconnectTapped:
        // Without the connection, a merge in progress could not be finished or undone here.
        guard state.canDisconnect else { return .none }
        state.alert = Self.disconnectAlert
        return .none

      case .disconnectCompleted(.success):
        state.lastResult = nil
        state.failure = nil
        return refresh(&state)

      case .disconnectCompleted(.failure(let failure)):
        state.report(failure)
        return refresh(&state)

      case .copyPromptTapped:
        guard let prompt = state.conflict?.resolvePrompt else { return .none }
        return .run { [client] _ in client.copy(prompt) }

      case .showInFinderTapped(let path):
        return .run { [client] _ in client.reveal(path) }

      case .cancelTapped:
        // A step that already finished (a local commit, a merge) stays; the status shows it. The
        // cancelled run holds the lock until its Git process ended, so the read waits for it.
        state.submittedRequest = nil
        state.operation = .checking
        return .concatenate(
          .cancel(id: CancelID.operation),
          .run { [client, clock, files = state.profileFiles] send in
            var result = await Self.catching { try await client.status() }
            for _ in 0..<Self.busyRetries {
              guard case .failure(let failure) = result, failure.code == ConfigSyncErrorCode.busy else { break }
              try await clock.sleep(for: .milliseconds(250))
              result = await Self.catching { try await client.status() }
            }
            await Self.deliver(result, previous: files, client: client, send: send)
          })

      case .alert(.presented(.merge)):
        guard var request = state.submittedRequest else { return .none }
        request.choice = .merge
        return setup(request)

      case .alert(.presented(.replaceLocal)):
        guard var request = state.submittedRequest else { return .none }
        request.choice = .replaceLocal
        return setup(request)

      case .alert(.presented(.disconnect)):
        state.operation = .disconnecting
        return .run { [client] send in
          await send(.disconnectCompleted(await Self.catching { try await client.disconnect() }))
        }

      case .alert(.dismiss):
        // The choice alert was cancelled: the Connect request ends without a change.
        if state.operation == .connecting {
          state.submittedRequest = nil
          state.operation = nil
        }
        return .none

      case .alert:
        return .none
      }
    }
    .ifLet(\.$alert, action: \.alert)
  }

  /// About 5 seconds for a cancelled Git process to end.
  private nonisolated static let busyRetries = 20

  /// The conflict follows the backend's validated record (`HEAD` and `MERGE_HEAD` of the merge that
  /// stopped), not the file names. The conflict of a run that just stopped keeps its details and
  /// takes the record of its own merge. Any other record, or no record, makes the conflict again;
  /// without a record the continuation is a pull, as in the backend. No merge drops it.
  private func reconcileConflict(_ state: inout State) {
    guard let status = state.status, status.state == .connected, status.gitOperation == "merge" else {
      state.conflict = nil
      state.conflictRecord = nil
      state.conflictFromRun = false
      return
    }
    let record = status.pendingConflict
    let action: SyncTransferAction = record?.action == SyncTransferAction.sync.rawValue ? .sync : .pull
    let knownPaths = Set(state.conflict?.paths.map(\.path) ?? [])
    let pathsKnown = Set(status.unmergedPaths).isSubset(of: knownPaths)
    defer { state.conflictFromRun = false }
    // The run's own diagnosis (kinds, a staged file with markers) stays. Without a record that run
    // was a pull of a merge that Prowl did not start, so only a pull conflict keeps it.
    let runMatches = record == nil ? state.conflictAction == .pull : action == state.conflictAction
    if state.conflict != nil, state.conflictFromRun, runMatches, pathsKnown {
      state.conflictRecord = record
      return
    }
    if state.conflict != nil, !state.conflictFromRun, record == state.conflictRecord, pathsKnown { return }
    let paths = status.unmergedPaths.isEmpty ? record?.paths ?? [] : status.unmergedPaths
    state.conflictAction = action
    state.conflictRecord = record
    state.conflict = client.conflictDetails(paths, action)
  }

  /// The action that a conflict hands off to: its continue command is the stopped action.
  private static func action(of conflict: SyncConflictDetails) -> SyncTransferAction {
    conflict.continueCommand.hasSuffix("prowl sync") ? .sync : .pull
  }

  private nonisolated static func catching<T: Sendable>(
    _ body: () async throws -> T
  ) async -> Result<T, ConfigSyncFailure> {
    do {
      return .success(try await body())
    } catch {
      return .failure(ConfigSyncFailure(error))
    }
  }

  /// Reads the status as the last step of a chain; the page stays busy until it arrives.
  private func refresh(_ state: inout State) -> Effect<Action> {
    state.operation = .checking
    return .run { [client, files = state.profileFiles] send in
      let result = await Self.catching { try await client.status() }
      await Self.deliver(result, previous: files, client: client, send: send)
    }
  }

  private nonisolated static func deliver(
    _ result: Result<SyncStatusPayload, ConfigSyncFailure>, previous: [SyncProfileFile],
    client: ConfigSyncClient, send: Send<Action>
  ) async {
    if case .success(let status) = result {
      let files = status.state == .connected ? await client.profileFiles() : []
      if files != previous { await send(.profileFilesLoaded(files)) }
    }
    await send(.statusLoaded(result))
  }

  private func setup(_ request: GitSyncSetupRequest) -> Effect<Action> {
    .run { [client] send in
      await send(.setupCompleted(await Self.catching { try await client.setup(request) }))
    }
    .cancellable(id: CancelID.operation, cancelInFlight: true)
  }

  private func transfer(_ action: SyncTransferAction, approved: [SyncFinding]) -> Effect<Action> {
    .run { [client] send in
      await send(.transferCompleted(await Self.catching { try await client.transfer(action, approved) }))
    }
    .cancellable(id: CancelID.operation, cancelInFlight: true)
  }

  static func moveAlert(_ file: SyncProfileFile) -> AlertState<Alert> {
    AlertState {
      TextState(String(localized: "Sync \(file.filename) for \(file.profileName)?"))
    } actions: {
      ButtonState(action: .moveFile(file)) {
        TextState(
          file.linkState == .missing
            ? String(localized: "Create in Sync Folder") : String(localized: "Move to Sync Folder"))
      }
      ButtonState(role: .cancel) { TextState(String(localized: "Cancel")) }
    } message: {
      TextState(
        String(
          localized: """
            Prowl moves this item to the sync folder, or creates it there if it is missing. \
            The profile uses a link on each Mac. Check for secrets first. \
            The next sync sends the contents to your repository.
            """))
    }
  }

  static let choiceAlert = AlertState<Alert> {
    TextState(String(localized: "This Mac Already Has Settings"))
  } actions: {
    ButtonState(action: .merge) { TextState(String(localized: "Merge Both")) }
    ButtonState(role: .destructive, action: .replaceLocal) {
      TextState(String(localized: "Use the Repository's Settings"))
    }
    ButtonState(role: .cancel) { TextState(String(localized: "Cancel")) }
  } message: {
    TextState(
      String(
        localized: """
          The repository has settings from another Mac.

          Merge Both keeps everything. If the same setting changed on both Macs, you choose which version \
          to keep.

          Use the Repository's Settings replaces the settings of this Mac. They go to the Trash, so you can \
          still get them back.
          """))
  }

  static let disconnectAlert = AlertState<Alert> {
    TextState(String(localized: "Stop Syncing This Mac?"))
  } actions: {
    ButtonState(role: .destructive, action: .disconnect) { TextState(String(localized: "Stop Syncing")) }
    ButtonState(role: .cancel) { TextState(String(localized: "Cancel")) }
  } message: {
    TextState(
      String(
        localized: """
          Your settings stay on this Mac and in the repository, and nothing is deleted. You can connect \
          again later.
          """))
  }
}
