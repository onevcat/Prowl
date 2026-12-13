import ComposableArchitecture
import Foundation
import ProwlCLIShared

/// Settings › Sync (docs-ai 102 S4): connect `config/` to a Git remote, show the state, sync, and
/// hand off a conflict. The page calls the same shared operations as `prowl sync`, so the two never
/// disagree, and one lock keeps them from running at the same time.
@Reducer
struct SyncSettingsFeature {
  enum Operation: Equatable {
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

  /// A push that stopped at findings; **Push Anyway** repeats it with them allowed.
  struct FindingsPrompt: Equatable {
    let details: SyncFindingsDetails
    let action: SyncTransferAction
  }

  @ObservableState
  struct State: Equatable {
    var status: SyncStatusPayload?
    var operation: Operation?
    var remoteMode: RemoteMode = .url
    var remoteURL = ""
    var branch = ""
    var repositoryName = "prowl-config"
    var gitHubSignedIn = false
    var failure: ConfigSyncFailure?
    var lastResult: SyncTransferPayload?
    var findingsPrompt: FindingsPrompt?
    @Presents var alert: AlertState<Alert>?

    var isBusy: Bool { operation != nil }
    var isConnected: Bool { status?.state == .connected }

    /// The conflict to show: from the last run, or (after the page or the app opened again) from
    /// the paths that Git still has unmerged.
    var conflict: SyncConflictDetails? {
      if let conflict = failure?.conflict { return conflict }
      return nil
    }

    /// The action that stopped in the conflict. Without a record of it, the safe default is a pull.
    var continueAction: SyncTransferAction {
      status?.pendingConflict?.action == SyncTransferAction.sync.rawValue ? .sync : .pull
    }

    var hasUnresolvedMerge: Bool {
      status?.gitOperation == "merge" || !(status?.unmergedPaths.isEmpty ?? true)
    }

    var canConnect: Bool {
      switch remoteMode {
      case .url: !remoteURL.trimmingCharacters(in: .whitespaces).isEmpty
      case .create: gitHubSignedIn && !repositoryName.trimmingCharacters(in: .whitespaces).isEmpty
      }
    }

    fileprivate func request(choice: GitSyncSetupRequest.Choice? = nil, dryRun: Bool) -> GitSyncSetupRequest {
      let branch = branch.trimmingCharacters(in: .whitespaces)
      let remote: GitSyncSetupRequest.Remote =
        switch remoteMode {
        case .url: .url(remoteURL.trimmingCharacters(in: .whitespaces))
        case .create: .create(repositoryName.trimmingCharacters(in: .whitespaces))
        }
      return GitSyncSetupRequest(remote: remote, branch: branch.isEmpty ? nil : branch, choice: choice, dryRun: dryRun)
    }
  }

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    case task
    case refresh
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
    case alert(PresentationAction<Alert>)
  }

  enum Alert: Equatable {
    case merge
    case replaceLocal
    case disconnect
  }

  private nonisolated enum CancelID {
    case operation
  }

  @Dependency(ConfigSyncClient.self) private var client

  var body: some Reducer<State, Action> {
    BindingReducer()
    Reduce { state, action in
      switch action {
      case .binding:
        return .none

      case .task:
        return .merge(
          .send(.refresh),
          .run { [client] send in await send(.gitHubChecked(await client.gitHubSignedIn())) }
        )

      case .refresh:
        guard state.operation == nil else { return .none }
        state.operation = .checking
        return status()

      case .statusLoaded(.success(let status)):
        if state.operation == .checking { state.operation = nil }
        state.status = status
        // A conflict that a run reported stays until Git has no merge in progress.
        if !state.hasUnresolvedMerge, state.failure?.conflict != nil { state.failure = nil }
        if state.hasUnresolvedMerge, state.failure?.conflict == nil {
          state.failure = ConfigSyncFailure(
            code: ConfigSyncErrorCode.mergeConflict,
            message: String(localized: "Some settings changed on two Macs."),
            conflict: client.conflictDetails(status.unmergedPaths, state.continueAction))
        }
        return .none

      case .statusLoaded(.failure(let failure)):
        if state.operation == .checking { state.operation = nil }
        state.failure = failure
        return .none

      case .gitHubChecked(let signedIn):
        state.gitHubSignedIn = signedIn
        return .none

      case .connectTapped:
        guard state.canConnect, !state.isBusy else { return .none }
        state.operation = .connecting
        state.failure = nil
        let request = state.request(dryRun: true)
        return .run { [client] send in
          await send(.probeCompleted(await Self.catching { try await client.setup(request) }))
        }
        .cancellable(id: CancelID.operation, cancelInFlight: true)

      case .probeCompleted(.success):
        return setup(state.request(dryRun: false))

      case .probeCompleted(.failure(let failure)):
        state.operation = nil
        guard failure.code == ConfigSyncErrorCode.choiceRequired else {
          state.failure = failure
          return .none
        }
        state.alert = Self.choiceAlert
        return .none

      case .setupCompleted(.success):
        // The first sync: a first push, or the first merge of the two sets of settings.
        state.operation = .syncing(.sync)
        return transfer(.sync, allowFindings: false)

      case .setupCompleted(.failure(let failure)):
        state.operation = nil
        state.failure = failure
        return status()

      case .syncTapped(let action):
        guard !state.isBusy else { return .none }
        state.operation = .syncing(action)
        state.failure = nil
        state.findingsPrompt = nil
        return transfer(action, allowFindings: false)

      case .transferCompleted(.success(let result)):
        state.operation = nil
        state.lastResult = result
        return status()

      case .transferCompleted(.failure(let failure)):
        let action: SyncTransferAction = if case .syncing(let action) = state.operation { action } else { .sync }
        state.operation = nil
        state.lastResult = nil
        // A push finding can be allowed after the user checked it; a commit finding cannot: the
        // user removes the value from the file.
        if failure.code == ConfigSyncErrorCode.findingsBlockPush, let details = failure.findings {
          state.findingsPrompt = FindingsPrompt(details: details, action: action)
        } else {
          state.failure = failure
        }
        return status()

      case .pushAnywayTapped:
        guard let prompt = state.findingsPrompt, !state.isBusy else { return .none }
        state.findingsPrompt = nil
        state.operation = .syncing(prompt.action)
        return transfer(prompt.action, allowFindings: true)

      case .findingsDismissed:
        state.findingsPrompt = nil
        return .none

      case .abortTapped:
        guard !state.isBusy else { return .none }
        state.operation = .aborting
        return .run { [client] send in
          await send(.abortCompleted(await Self.catching { try await client.abort() }))
        }
        .cancellable(id: CancelID.operation, cancelInFlight: true)

      case .abortCompleted(.success):
        state.operation = nil
        state.failure = nil
        return status()

      case .abortCompleted(.failure(let failure)):
        state.operation = nil
        state.failure = failure
        return status()

      case .disconnectTapped:
        state.alert = Self.disconnectAlert
        return .none

      case .disconnectCompleted(.success):
        state.operation = nil
        state.lastResult = nil
        state.failure = nil
        return status()

      case .disconnectCompleted(.failure(let failure)):
        state.operation = nil
        state.failure = failure
        return .none

      case .copyPromptTapped:
        guard let prompt = state.conflict?.resolvePrompt else { return .none }
        return .run { [client] _ in client.copy(prompt) }

      case .showInFinderTapped(let path):
        return .run { [client] _ in client.reveal(path) }

      case .cancelTapped:
        state.operation = nil
        return .cancel(id: CancelID.operation)

      case .alert(.presented(.merge)):
        return setup(state.request(choice: .merge, dryRun: false))

      case .alert(.presented(.replaceLocal)):
        return setup(state.request(choice: .replaceLocal, dryRun: false))

      case .alert(.presented(.disconnect)):
        state.operation = .disconnecting
        return .run { [client] send in
          await send(.disconnectCompleted(await Self.catching { try await client.disconnect() }))
        }

      case .alert:
        return .none
      }
    }
    .ifLet(\.$alert, action: \.alert)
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

  private func status() -> Effect<Action> {
    .run { [client] send in
      await send(.statusLoaded(await Self.catching { try await client.status() }))
    }
  }

  private func setup(_ request: GitSyncSetupRequest) -> Effect<Action> {
    .run { [client] send in
      await send(.setupCompleted(await Self.catching { try await client.setup(request) }))
    }
    .cancellable(id: CancelID.operation, cancelInFlight: true)
  }

  private func transfer(_ action: SyncTransferAction, allowFindings: Bool) -> Effect<Action> {
    .run { [client] send in
      await send(
        .transferCompleted(
          await Self.catching { try await client.transfer(action, allowFindings) }))
    }
    .cancellable(id: CancelID.operation, cancelInFlight: true)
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
