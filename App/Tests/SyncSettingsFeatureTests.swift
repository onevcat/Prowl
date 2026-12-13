import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// Settings › Sync (docs-ai 102 S4).
@MainActor
struct SyncSettingsFeatureTests {
  private nonisolated static func status(
    _ state: SyncConnectionState, unmerged: [String] = [], operation: String? = nil,
    pendingConflict: ConfigSyncPendingConflict? = nil
  ) -> SyncStatusPayload {
    SyncStatusPayload(
      state: state, configPath: "/root/config", backend: state == .connected ? "git" : nil, branch: "main",
      origin: "git@example.com:me/conf.git", gitOperation: operation, unmergedPaths: unmerged, changedPaths: [],
      fileCount: 1, pending: nil, remote: nil, pendingConflict: pendingConflict, lastRun: nil, warnings: [])
  }

  private nonisolated static let setupResult = SyncSetupPayload(
    dryRun: false, configPath: "/root/config", remote: "git@example.com:me/conf.git", branch: "main",
    remoteEmpty: true, visibility: .private, row: .commit, choice: .none, createsRepository: false, steps: [],
    warnings: [])

  private nonisolated static let transferResult = SyncTransferPayload(
    dryRun: false, configPath: "/root/config", committedPaths: [], pull: nil,
    push: SyncPushResult(result: .pushed, destination: "x", branch: "main", outgoingCommits: 1, firstPush: true),
    warnings: [])

  private nonisolated static let conflict = SyncConflictDetails(
    paths: [SyncConflictPath(path: "profiles/index.json", kind: .bothAdded)], continueCommand: "prowl sync",
    abortCommand: "prowl sync abort", resolvePrompt: "Resolve profiles/index.json.")

  private func makeStore(
    _ state: SyncSettingsFeature.State = .init(), _ configure: (inout ConfigSyncClient) -> Void
  ) -> TestStoreOf<SyncSettingsFeature> {
    var client = ConfigSyncClient.testValue
    configure(&client)
    let store = TestStore(initialState: state) {
      SyncSettingsFeature()
    } withDependencies: {
      $0.configSyncClient = client
    }
    store.timeout = .realWorkTestStoreTimeout
    return store
  }

  @Test(.dependencies) func openingThePageLoadsTheStatus() async {
    let store = makeStore { client in
      client.status = { Self.status(.notSetUp) }
      client.gitHubSignedIn = { true }
    }

    await store.send(.task)
    await store.receive(\.refresh) { $0.operation = .checking }
    await store.receive(\.gitHubChecked) { $0.gitHubSignedIn = true }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = Self.status(.notSetUp)
    }
  }

  @Test(.dependencies) func connectProbesThenSetsUpThenSyncs() async {
    let requests = LockIsolated<[GitSyncSetupRequest]>([])
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.notSetUp)
    state.remoteURL = "git@example.com:me/conf.git"
    let store = makeStore(state) { client in
      client.setup = { request in
        requests.withValue { $0.append(request) }
        return Self.setupResult
      }
      client.transfer = { action, allow in
        #expect(action == .sync)
        #expect(!allow)
        return Self.transferResult
      }
      client.status = { Self.status(.connected) }
    }

    await store.send(.connectTapped) { $0.operation = .connecting }
    await store.receive(\.probeCompleted.success)
    await store.receive(\.setupCompleted.success) { $0.operation = .syncing(.sync) }
    await store.receive(\.transferCompleted.success) {
      $0.operation = nil
      $0.lastResult = Self.transferResult
    }
    await store.receive(\.statusLoaded.success) { $0.status = Self.status(.connected) }
    #expect(requests.value.map(\.dryRun) == [true, false])
  }

  @Test(.dependencies) func differentSettingsAskForAChoiceAndMergeUsesIt() async {
    let choices = LockIsolated<[GitSyncSetupRequest.Choice?]>([])
    var state = SyncSettingsFeature.State()
    state.remoteURL = "git@example.com:me/conf.git"
    let store = makeStore(state) { client in
      client.setup = { request in
        choices.withValue { $0.append(request.choice) }
        if request.dryRun { throw ConfigSyncFailure(code: ConfigSyncErrorCode.choiceRequired, message: "Choose.") }
        return Self.setupResult
      }
      client.transfer = { _, _ in Self.transferResult }
      client.status = { Self.status(.connected) }
    }

    await store.send(.connectTapped) { $0.operation = .connecting }
    await store.receive(\.probeCompleted.failure) {
      $0.operation = nil
      $0.alert = SyncSettingsFeature.choiceAlert
    }
    await store.send(.alert(.presented(.merge))) { $0.alert = nil }
    await store.receive(\.setupCompleted.success) { $0.operation = .syncing(.sync) }
    await store.receive(\.transferCompleted.success) {
      $0.operation = nil
      $0.lastResult = Self.transferResult
    }
    await store.receive(\.statusLoaded.success) { $0.status = Self.status(.connected) }
    #expect(choices.value == [nil, .merge])
  }

  @Test(.dependencies) func conflictShowsItsPromptAndContinuesTheSameAction() async {
    let copied = LockIsolated<[String]>([])
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.connected)
    let failure = ConfigSyncFailure(
      code: ConfigSyncErrorCode.mergeConflict, message: "Conflicts.", conflict: Self.conflict)
    let pending = ConfigSyncPendingConflict(action: "pull", paths: ["profiles/index.json"])
    let store = makeStore(state) { client in
      client.transfer = { _, _ in throw failure }
      client.status = {
        Self.status(.connected, unmerged: ["profiles/index.json"], operation: "merge", pendingConflict: pending)
      }
      client.copy = { text in copied.withValue { $0.append(text) } }
    }

    await store.send(.syncTapped(.pull)) { $0.operation = .syncing(.pull) }
    await store.receive(\.transferCompleted.failure) {
      $0.operation = nil
      $0.failure = failure
    }
    await store.receive(\.statusLoaded.success) {
      $0.status = Self.status(
        .connected, unmerged: ["profiles/index.json"], operation: "merge", pendingConflict: pending)
    }
    #expect(store.state.conflict == Self.conflict)
    #expect(store.state.continueAction == .pull)

    await store.send(.copyPromptTapped)
    await store.finish()
    #expect(copied.value == ["Resolve profiles/index.json."])
  }

  @Test(.dependencies) func reopeningThePageInAMergeRebuildsTheConflict() async {
    let store = makeStore { client in
      client.status = { Self.status(.connected, unmerged: ["commands.json"], operation: "merge") }
    }

    await store.send(.refresh) { $0.operation = .checking }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = Self.status(.connected, unmerged: ["commands.json"], operation: "merge")
      $0.failure = ConfigSyncFailure(
        code: ConfigSyncErrorCode.mergeConflict, message: "Some settings changed on two Macs.",
        conflict: ConfigSyncClient.testValue.conflictDetails(["commands.json"], .pull))
    }
  }

  @Test(.dependencies) func pushFindingsCanBeAllowedButCommitFindingsCannot() async {
    let allowed = LockIsolated<[Bool]>([])
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.connected)
    let finding = SyncFinding(
      stage: .push, commit: "abc", path: "commands.json", line: 1, kind: .githubToken,
      preview: "ghp_xx… (40 characters)")
    let details = SyncFindingsDetails(findings: [finding], advice: "Remove it.")
    let store = makeStore(state) { client in
      client.transfer = { _, allow in
        allowed.withValue { $0.append(allow) }
        if !allow {
          throw ConfigSyncFailure(code: ConfigSyncErrorCode.findingsBlockPush, message: "Found.", findings: details)
        }
        return Self.transferResult
      }
      client.status = { Self.status(.connected) }
    }

    await store.send(.syncTapped(.push)) { $0.operation = .syncing(.push) }
    await store.receive(\.transferCompleted.failure) {
      $0.operation = nil
      $0.findingsPrompt = .init(details: details, action: .push)
    }
    await store.receive(\.statusLoaded.success)
    await store.send(.pushAnywayTapped) {
      $0.findingsPrompt = nil
      $0.operation = .syncing(.push)
    }
    await store.receive(\.transferCompleted.success) {
      $0.operation = nil
      $0.lastResult = Self.transferResult
    }
    await store.receive(\.statusLoaded.success)
    #expect(allowed.value == [false, true])

    let commitFailure = ConfigSyncFailure(
      code: ConfigSyncErrorCode.findingsBlockCommit, message: "Not committed.",
      findings: SyncFindingsDetails(findings: [finding], advice: "Remove it."))
    let commitStore = makeStore(state) { client in
      client.transfer = { _, _ in throw commitFailure }
      client.status = { Self.status(.connected) }
    }
    await commitStore.send(.syncTapped(.sync)) { $0.operation = .syncing(.sync) }
    await commitStore.receive(\.transferCompleted.failure) {
      $0.operation = nil
      $0.failure = commitFailure
    }
    await commitStore.receive(\.statusLoaded.success)
  }

  @Test(.dependencies) func disconnectAsksFirst() async {
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.connected)
    let store = makeStore(state) { client in
      client.disconnect = { SyncDisconnectPayload(dryRun: false, configPath: "/root/config", removed: true) }
      client.status = { Self.status(.notConnected) }
    }

    await store.send(.disconnectTapped) { $0.alert = SyncSettingsFeature.disconnectAlert }
    await store.send(.alert(.presented(.disconnect))) {
      $0.alert = nil
      $0.operation = .disconnecting
    }
    await store.receive(\.disconnectCompleted.success) { $0.operation = nil }
    await store.receive(\.statusLoaded.success) { $0.status = Self.status(.notConnected) }
  }
}
