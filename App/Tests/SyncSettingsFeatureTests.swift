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

  private nonisolated static let finding = SyncFinding(
    stage: .push, commit: "abc", path: "commands.json", line: 1, kind: .githubToken, preview: "ghp_xx… (40 characters)")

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

    await store.send(.task) { $0.isPageShown = true }
    await store.receive(\.refresh) { $0.operation = .checking }
    await store.receive(\.gitHubChecked) { $0.gitHubSignedIn = true }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = Self.status(.notSetUp)
    }
    await store.send(.pageDisappeared) { $0.isPageShown = false }
  }

  @Test(.dependencies) func anAutomaticRunMakesThePageReadTheStatusAgain() async {
    let store = makeStore { client in client.status = { Self.status(.connected) } }

    await store.send(.task) { $0.isPageShown = true }
    await store.receive(\.refresh) { $0.operation = .checking }
    await store.receive(\.gitHubChecked)
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = Self.status(.connected)
    }
    store.state.$autoSync.withLock { $0.finishedRuns += 1 }
    await store.receive(\.engineChanged) { $0.operation = .checking }
    await store.receive(\.statusLoaded.success) { $0.operation = nil }
    await store.send(.pageDisappeared) { $0.isPageShown = false }
  }

  @Test(.dependencies) func aReadThatWaitedForASkipHappensOnceItEnds() async {
    let reads = LockIsolated(0)
    let store = makeStore { client in
      client.status = {
        reads.withValue { $0 += 1 }
        return Self.status(.connected)
      }
    }
    store.state.$autoSync.withLock { $0.isRunning = true }

    await store.send(.task) { $0.isPageShown = true }
    await store.receive(\.refresh) { $0.hasDeferredRead = true }
    await store.receive(\.gitHubChecked)
    // The run was a skip: no finished run, only the end of the run.
    store.state.$autoSync.withLock { $0.isRunning = false }
    await store.receive(\.engineChanged) {
      $0.hasDeferredRead = false
      $0.operation = .checking
    }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = Self.status(.connected)
    }
    // Another skip, with nothing waiting: no read.
    store.state.$autoSync.withLock { $0.isRunning = true }
    await store.receive(\.engineChanged)
    store.state.$autoSync.withLock { $0.isRunning = false }
    await store.receive(\.engineChanged)
    #expect(reads.value == 1)
    await store.send(.pageDisappeared) { $0.isPageShown = false }
  }

  @Test(.dependencies) func aConflictFromTheCLIMakesThePageReadTheStatus() async {
    let merging = Self.status(.connected, unmerged: ["a.json"], operation: "merge")
    let current = LockIsolated(Self.status(.connected))
    let store = makeStore { client in client.status = { current.value } }

    await store.send(.task) { $0.isPageShown = true }
    await store.receive(\.refresh) { $0.operation = .checking }
    await store.receive(\.gitHubChecked)
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = Self.status(.connected)
    }
    current.setValue(merging)
    store.state.$autoSync.withLock {
      $0.snapshot = AutomaticSyncSnapshot(
        isConnected: true, autoSync: ConfigSyncAutoSync(enabled: true), hasSyncConflict: true, hasGitWork: true)
    }
    await store.receive(\.engineChanged) { $0.operation = .checking }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = merging
      $0.conflictAction = .pull
      $0.conflict = ConfigSyncClient.testValue.conflictDetails(["a.json"], .pull)
    }
    // Resume waits for the Git work.
    await store.send(.resumeAutomaticSyncTapped)
    await store.send(.pageDisappeared) { $0.isPageShown = false }
  }

  @Test(.dependencies) func aFreshCleanStatusLetsResumeRunAfterGitWorkEndedOutsideProwl() async {
    let resumed = LockIsolated(0)
    let state = SyncSettingsFeature.State()
    // The engine saw the merge; it ended with Git in a terminal, without a sync.json write.
    state.$autoSync.withLock {
      $0.snapshot = AutomaticSyncSnapshot(
        isConnected: true,
        autoSync: ConfigSyncAutoSync(
          enabled: true, pause: .init(code: ConfigSyncErrorCode.mergeConflict, message: "Conflict.", since: Date())),
        hasSyncConflict: true, hasGitWork: true)
    }
    let store = makeStore(state) { client in
      client.status = { Self.status(.connected) }
      client.resumeAutomaticSync = { resumed.withValue { $0 += 1 } }
    }

    await store.send(.refresh) { $0.operation = .checking }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = Self.status(.connected)
    }
    // The engine reads its snapshot again.
    await store.receive(\.delegate.automaticSyncChanged)
    await store.send(.resumeAutomaticSyncTapped)
    await store.receive(\.automaticSyncChanged.success)
    await store.receive(\.delegate.automaticSyncChanged)
    #expect(resumed.value == 1)
  }

  @Test(.dependencies) func theToggleAndResumeTellTheEngine() async {
    let enabled = LockIsolated<[Bool]>([])
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.connected)
    let store = makeStore(state) { client in
      client.setAutomaticSync = { value in enabled.withValue { $0.append(value) } }
      client.resumeAutomaticSync = {}
    }
    store.exhaustivity = .off

    await store.send(.automaticSyncToggled(false))
    await store.receive(\.delegate.automaticSyncChanged)
    await store.send(.resumeAutomaticSyncTapped)
    await store.receive(\.delegate.automaticSyncChanged)
    #expect(enabled.value == [false])
  }

  @Test(.dependencies) func aConflictWithAutomaticSyncOnNeedsAttentionWithoutAStoredPause() {
    let state = SyncSettingsFeature.State()
    state.$autoSync.withLock {
      $0.snapshot = AutomaticSyncSnapshot(
        isConnected: true, autoSync: ConfigSyncAutoSync(enabled: true), hasSyncConflict: true, hasGitWork: true)
    }
    #expect(state.automaticSyncNeedsAttention)
    #expect(state.automaticPause == nil)
    state.$autoSync.withLock { $0.snapshot.autoSync = ConfigSyncAutoSync(enabled: false) }
    #expect(!state.automaticSyncNeedsAttention)
  }

  @Test(.dependencies) func resumeWaitsForGitWork() async {
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.connected, unmerged: ["a.json"], operation: "merge")
    let store = makeStore(state) { _ in }

    await store.send(.resumeAutomaticSyncTapped)
  }

  @Test(.dependencies) func aStatusThatCannotBeReadCanBeTriedAgain() async {
    let fails = LockIsolated(true)
    let busy = ConfigSyncFailure(code: ConfigSyncErrorCode.busy, message: "Another sync is running.")
    let store = makeStore { client in
      client.status = {
        if fails.value { throw busy }
        return Self.status(.notSetUp)
      }
    }

    await store.send(.refresh) { $0.operation = .checking }
    await store.receive(\.statusLoaded.failure) {
      $0.operation = nil
      $0.loadFailure = busy
    }
    fails.setValue(false)
    await store.send(.refresh) { $0.operation = .checking }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.loadFailure = nil
      $0.status = Self.status(.notSetUp)
    }
  }

  @Test(.dependencies) func connectUsesTheRequestOfTheTapAndStaysBusyToTheEnd() async {
    let requests = LockIsolated<[GitSyncSetupRequest]>([])
    // The probe waits until the test has edited the field.
    let (gate, open) = AsyncStream.makeStream(of: Void.self)
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.notSetUp)
    state.remoteURL = "git@example.com:me/conf.git"
    let store = makeStore(state) { client in
      client.setup = { request in
        requests.withValue { $0.append(request) }
        if request.dryRun {
          for await _ in gate { break }
        }
        return Self.setupResult
      }
      client.transfer = { action, approved in
        #expect(action == .sync)
        #expect(approved.isEmpty)
        return Self.transferResult
      }
      client.status = { Self.status(.connected) }
    }
    let submitted = GitSyncSetupRequest(remote: .url("git@example.com:me/conf.git"), enablesAutomaticSync: true)

    await store.send(.connectTapped) {
      $0.operation = .connecting
      $0.submittedRequest = submitted
    }
    // An edit while the probe runs does not change where the setup goes.
    await store.send(.binding(.set(\.remoteURL, "git@example.com:me/other.git"))) {
      $0.remoteURL = "git@example.com:me/other.git"
    }
    open.yield()
    await store.receive(\.probeCompleted.success)
    await store.receive(\.setupCompleted.success) {
      $0.submittedRequest = nil
      $0.operation = .syncing(.sync)
    }
    await store.receive(\.transferCompleted.success) {
      $0.operation = .checking
      $0.lastResult = Self.transferResult
    }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = Self.status(.connected)
    }
    #expect(requests.value.map(\.dryRun) == [true, false])
    #expect(requests.value.map(\.remote) == [submitted.remote, submitted.remote])
  }

  @Test(.dependencies) func differentSettingsAskForAChoiceWhileThePageStaysBusy() async {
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

    await store.send(.connectTapped) {
      $0.operation = .connecting
      $0.submittedRequest = GitSyncSetupRequest(remote: .url("git@example.com:me/conf.git"), enablesAutomaticSync: true)
    }
    await store.receive(\.probeCompleted.failure) { $0.alert = SyncSettingsFeature.choiceAlert }
    #expect(store.state.isBusy)
    await store.send(.alert(.presented(.merge))) { $0.alert = nil }
    await store.receive(\.setupCompleted.success) {
      $0.submittedRequest = nil
      $0.operation = .syncing(.sync)
    }
    await store.receive(\.transferCompleted.success) {
      $0.operation = .checking
      $0.lastResult = Self.transferResult
    }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = Self.status(.connected)
    }
    #expect(choices.value == [nil, .merge])
  }

  @Test(.dependencies) func cancellingTheChoiceEndsTheConnectWithoutAChange() async {
    var state = SyncSettingsFeature.State()
    state.remoteURL = "git@example.com:me/conf.git"
    let store = makeStore(state) { client in
      client.setup = { _ in throw ConfigSyncFailure(code: ConfigSyncErrorCode.choiceRequired, message: "Choose.") }
    }

    await store.send(.connectTapped) {
      $0.operation = .connecting
      $0.submittedRequest = GitSyncSetupRequest(remote: .url("git@example.com:me/conf.git"), enablesAutomaticSync: true)
    }
    await store.receive(\.probeCompleted.failure) { $0.alert = SyncSettingsFeature.choiceAlert }
    await store.send(.alert(.dismiss)) {
      $0.alert = nil
      $0.operation = nil
      $0.submittedRequest = nil
    }
  }

  @Test(.dependencies) func conflictKeepsItsActionAndAnErrorIsNotReplacedByTheStatus() async {
    let copied = LockIsolated<[String]>([])
    let calls = LockIsolated(0)
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.connected)
    let conflictFailure = ConfigSyncFailure(
      code: ConfigSyncErrorCode.mergeConflict, message: "Conflicts.", conflict: Self.conflict)
    let identity = ConfigSyncFailure(code: ConfigSyncErrorCode.identityMissing, message: "Set user.name.")
    let record = ConfigSyncPendingConflict(action: "sync", paths: ["profiles/index.json"], head: "h", mergeHead: "m")
    let merging = Self.status(.connected, unmerged: [], operation: "merge", pendingConflict: record)
    let store = makeStore(state) { client in
      client.transfer = { _, _ in
        calls.withValue { $0 += 1 }
        throw calls.value == 1 ? conflictFailure : identity
      }
      client.status = { merging }
      client.copy = { text in copied.withValue { $0.append(text) } }
    }

    await store.send(.syncTapped(.sync)) { $0.operation = .syncing(.sync) }
    await store.receive(\.transferCompleted.failure) {
      $0.operation = .checking
      $0.conflict = Self.conflict
      $0.conflictAction = .sync
      $0.conflictFromRun = true
    }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = merging
      $0.conflictRecord = record
      $0.conflictFromRun = false
    }
    await store.receive(\.delegate.automaticSyncChanged)

    // Finish fails for another reason: the error shows, and the conflict stays.
    await store.send(.syncTapped(.sync)) { $0.operation = .syncing(.sync) }
    await store.receive(\.transferCompleted.failure) {
      $0.operation = .checking
      $0.failure = identity
    }
    await store.receive(\.statusLoaded.success) { $0.operation = nil }
    await store.receive(\.delegate.automaticSyncChanged)
    #expect(store.state.conflict == Self.conflict)

    await store.send(.copyPromptTapped)
    await store.finish()
    #expect(copied.value == ["Resolve profiles/index.json."])
  }

  @Test(.dependencies) func reopeningThePageInAMergeRebuildsTheConflict() async {
    let pending = ConfigSyncPendingConflict(action: "sync", paths: ["commands.json"])
    let merging = Self.status(.connected, unmerged: [], operation: "merge", pendingConflict: pending)
    let store = makeStore { client in client.status = { merging } }

    await store.send(.refresh) { $0.operation = .checking }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = merging
      $0.conflictAction = .sync
      $0.conflictRecord = pending
      $0.conflict = ConfigSyncClient.testValue.conflictDetails(["commands.json"], .sync)
    }
    await store.receive(\.delegate.automaticSyncChanged)
  }

  @Test(.dependencies) func sendAnywayAllowsOnlyTheFindingsThatTheSheetShowed() async {
    let approvals = LockIsolated<[[SyncFinding]]>([])
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.connected)
    let details = SyncFindingsDetails(findings: [Self.finding], advice: "Remove it.")
    let store = makeStore(state) { client in
      client.transfer = { _, approved in
        approvals.withValue { $0.append(approved) }
        if approved.isEmpty {
          throw ConfigSyncFailure(code: ConfigSyncErrorCode.findingsBlockPush, message: "Found.", findings: details)
        }
        return Self.transferResult
      }
      client.status = { Self.status(.connected) }
    }

    await store.send(.syncTapped(.push)) { $0.operation = .syncing(.push) }
    await store.receive(\.transferCompleted.failure) {
      $0.operation = .checking
      $0.findingsPrompt = .init(details: details, action: .push)
    }
    await store.receive(\.statusLoaded.success) { $0.operation = nil }
    await store.send(.pushAnywayTapped) {
      $0.findingsPrompt = nil
      $0.operation = .syncing(.push)
    }
    await store.receive(\.transferCompleted.success) {
      $0.operation = .checking
      $0.lastResult = Self.transferResult
    }
    await store.receive(\.statusLoaded.success) { $0.operation = nil }
    #expect(approvals.value == [[], [Self.finding]])
  }

  @Test(.dependencies) func commitFindingsCannotBeSentAnyway() async {
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.connected)
    let failure = ConfigSyncFailure(
      code: ConfigSyncErrorCode.findingsBlockCommit, message: "Not committed.",
      findings: SyncFindingsDetails(findings: [Self.finding], advice: "Remove it."))
    let store = makeStore(state) { client in
      client.transfer = { _, _ in throw failure }
      client.status = { Self.status(.connected) }
    }

    await store.send(.syncTapped(.sync)) { $0.operation = .syncing(.sync) }
    await store.receive(\.transferCompleted.failure) {
      $0.operation = .checking
      $0.failure = failure
    }
    await store.receive(\.statusLoaded.success) { $0.operation = nil }
    #expect(store.state.findingsPrompt == nil)
  }

  @Test(.dependencies) func stopSyncingIsNotOfferedDuringAMerge() async {
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.connected, unmerged: ["commands.json"], operation: "merge")
    let store = makeStore(state) { _ in }

    await store.send(.disconnectTapped)
  }

  @Test(.dependencies) func stopSyncingWaitsWhileAConflictHasNoReliableStatus() async {
    // The conflict arrived, but the status read after it failed: the old clean status must not
    // allow Stop Syncing.
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.connected)
    state.conflict = Self.conflict
    state.loadFailure = ConfigSyncFailure(code: ConfigSyncErrorCode.busy, message: "Busy.")
    let store = makeStore(state) { _ in }

    #expect(!store.state.canDisconnect)
    await store.send(.disconnectTapped)
  }

  @Test(.dependencies) func aRebaseInProgressBlocksConnectAndStop() async {
    var state = SyncSettingsFeature.State()
    state.remoteURL = "git@example.com:me/conf.git"
    state.status = Self.status(.notConnected, unmerged: ["a.json"], operation: "rebase")
    #expect(state.hasUnfinishedGitWork)
    #expect(!state.canConnect)
    state.status = Self.status(.connected, operation: "rebase")
    #expect(!state.canDisconnect)
    let store = makeStore(state) { _ in }
    await store.send(.connectTapped)
    await store.send(.disconnectTapped)
  }

  @Test(.dependencies) func anotherMergeReplacesTheKnownConflict() async {
    let pending = ConfigSyncPendingConflict(action: "pull", paths: ["b.json"])
    let merging = Self.status(.connected, unmerged: ["b.json"], operation: "merge", pendingConflict: pending)
    var state = SyncSettingsFeature.State()
    state.conflict = Self.conflict
    state.conflictAction = .sync
    let store = makeStore(state) { client in client.status = { merging } }

    await store.send(.refresh) { $0.operation = .checking }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = merging
      $0.conflictAction = .pull
      $0.conflictRecord = pending
      $0.conflict = ConfigSyncClient.testValue.conflictDetails(["b.json"], .pull)
    }
    await store.receive(\.delegate.automaticSyncChanged)
  }

  @Test(.dependencies) func aConflictWhoseRecordIsGoneContinuesAsAPull() async {
    // A sync conflict on A, then an external abort and a hand merge on the same file: the backend
    // no longer has a valid record, so Finish must not push.
    let record = ConfigSyncPendingConflict(action: "sync", paths: ["profiles/index.json"], head: "h1", mergeHead: "m1")
    let unrecorded = Self.status(.connected, unmerged: ["profiles/index.json"], operation: "merge")
    var state = SyncSettingsFeature.State()
    state.conflict = Self.conflict
    state.conflictAction = .sync
    state.conflictRecord = record
    let store = makeStore(state) { client in client.status = { unrecorded } }

    await store.send(.refresh) { $0.operation = .checking }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = unrecorded
      $0.conflictAction = .pull
      $0.conflictRecord = nil
      $0.conflict = ConfigSyncClient.testValue.conflictDetails(["profiles/index.json"], .pull)
    }
    await store.receive(\.delegate.automaticSyncChanged)
  }

  @Test(.dependencies) func aStagedMergeWithNewTipsIsAnotherConflict() async {
    let old = ConfigSyncPendingConflict(action: "sync", paths: ["profiles/index.json"], head: "h1", mergeHead: "m1")
    let new = ConfigSyncPendingConflict(action: "sync", paths: ["b.json"], head: "h2", mergeHead: "m2")
    let staged = Self.status(.connected, operation: "merge", pendingConflict: new)
    var state = SyncSettingsFeature.State()
    state.conflict = Self.conflict
    state.conflictAction = .sync
    state.conflictRecord = old
    let store = makeStore(state) { client in client.status = { staged } }

    await store.send(.refresh) { $0.operation = .checking }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = staged
      $0.conflictRecord = new
      $0.conflict = ConfigSyncClient.testValue.conflictDetails(["b.json"], .sync)
    }
    await store.receive(\.delegate.automaticSyncChanged)
  }

  @Test(.dependencies) func aStoppedRunKeepsItsDetailsAndTakesItsRecord() async {
    let record = ConfigSyncPendingConflict(action: "sync", paths: ["profiles/index.json"], head: "h1", mergeHead: "m1")
    let merging = Self.status(
      .connected, unmerged: ["profiles/index.json"], operation: "merge", pendingConflict: record)
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.connected)
    let store = makeStore(state) { client in
      client.transfer = { _, _ in
        throw ConfigSyncFailure(code: ConfigSyncErrorCode.mergeConflict, message: "C.", conflict: Self.conflict)
      }
      client.status = { merging }
    }

    await store.send(.syncTapped(.sync)) { $0.operation = .syncing(.sync) }
    await store.receive(\.transferCompleted.failure) {
      $0.operation = .checking
      $0.conflict = Self.conflict
      $0.conflictAction = .sync
      $0.conflictFromRun = true
    }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = merging
      $0.conflictRecord = record
      $0.conflictFromRun = false
    }
    await store.receive(\.delegate.automaticSyncChanged)
  }

  @Test(.dependencies) func anErrorShowsOnceAndTheNextVisitDropsIt() async {
    // Connect fails while the user is on another page: the error shows on return, and the visit
    // after that drops it.
    var state = SyncSettingsFeature.State()
    state.remoteURL = "git@example.com:me/conf.git"
    state.isPageShown = true
    let unreachable = ConfigSyncFailure(code: ConfigSyncErrorCode.remoteUnreachable, message: "Can't reach.")
    let (gate, open) = AsyncStream.makeStream(of: Void.self)
    let store = makeStore(state) { client in
      client.setup = { _ in
        for await _ in gate { break }
        throw unreachable
      }
      client.status = { Self.status(.notSetUp) }
    }

    await store.send(.connectTapped) {
      $0.operation = .connecting
      $0.submittedRequest = GitSyncSetupRequest(remote: .url("git@example.com:me/conf.git"), enablesAutomaticSync: true)
    }
    await store.send(.pageDisappeared) { $0.isPageShown = false }
    open.yield()
    await store.receive(\.probeCompleted.failure) {
      $0.failure = unreachable
      $0.submittedRequest = nil
      $0.operation = .checking
    }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = Self.status(.notSetUp)
    }

    await store.send(.task) {
      $0.isPageShown = true
      $0.failureWasShown = true
    }
    await store.receive(\.refresh) { $0.operation = .checking }
    await store.receive(\.gitHubChecked)
    await store.receive(\.statusLoaded.success) { $0.operation = nil }
    #expect(store.state.failure == unreachable)

    await store.send(.pageDisappeared) { $0.isPageShown = false }
    await store.send(.task) {
      $0.isPageShown = true
      $0.failure = nil
    }
    await store.receive(\.refresh) { $0.operation = .checking }
    await store.receive(\.gitHubChecked)
    await store.receive(\.statusLoaded.success) { $0.operation = nil }
    await store.send(.pageDisappeared) { $0.isPageShown = false }
  }

  @Test(.dependencies) func aStagedMarkerDiagnosisOfAPullSurvivesTheStatus() async {
    // Finish Pull of a merge that Prowl did not start: the file is staged with markers, so the
    // status has no unmerged file and no record. The run's diagnosis must stay.
    let staged = SyncConflictDetails(
      paths: [SyncConflictPath(path: "commands.json", kind: .markersStaged)], continueCommand: "prowl sync pull",
      abortCommand: "prowl sync abort", resolvePrompt: "Resolve commands.json.")
    let merging = Self.status(.connected, operation: "merge")
    var state = SyncSettingsFeature.State()
    state.status = merging
    state.conflict = Self.conflict
    let store = makeStore(state) { client in
      client.transfer = { _, _ in
        throw ConfigSyncFailure(code: ConfigSyncErrorCode.resolutionNotStaged, message: "M.", conflict: staged)
      }
      client.status = { merging }
    }

    await store.send(.syncTapped(.pull)) { $0.operation = .syncing(.pull) }
    await store.receive(\.transferCompleted.failure) {
      $0.operation = .checking
      $0.conflict = staged
      $0.conflictAction = .pull
      $0.conflictFromRun = true
    }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.conflictFromRun = false
    }
    await store.receive(\.delegate.automaticSyncChanged)
    #expect(store.state.conflict?.paths.first?.kind == .markersStaged)
  }

  @Test func aConflictWithoutAKnownOperationOffersNoReset() {
    #expect(SyncSettingsView.gitAbortCommand(nil) == nil)
    #expect(!SyncSettingsView.gitWorkAdvice(nil).contains("reset"))
    #expect(SyncSettingsView.gitWorkAdvice("rebase").contains("git rebase --abort"))
  }

  @Test(.dependencies) func aRebaseBlocksSyncNow() async {
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.connected, operation: "rebase")
    let store = makeStore(state) { _ in }

    await store.send(.syncTapped(.sync))
  }

  @Test func aStalledLoginShellDoesNotHoldTheGitHubLookup() async throws {
    let folder = URL.temporaryDirectory.appending(path: "sync-gh-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let stalled = folder.appending(path: "zsh")
    let fallback = folder.appending(path: "gh")
    try Data("#!/bin/sh\nexec /bin/sleep 60\n".utf8).write(to: stalled)
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fallback)
    for file in [stalled, fallback] {
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path(percentEncoded: false))
    }
    var shell = ShellClient.probe(timeout: 0.1, userShell: stalled)
    // gh is not on the process PATH.
    shell.run = { _, _, _ in ShellOutput(stdout: "", stderr: "", exitCode: 1) }
    let resolver = GithubCLIExecutableResolver(fallbackExecutableURLs: [fallback])

    let path = await ConfigSyncClient.gitHubCLIPath(shell: shell, resolver: resolver)
    #expect(path == fallback.path(percentEncoded: false))
  }

  @Test(.dependencies) func cancelReadsTheStatusAfterTheCancelledRunLetGoOfTheLock() async {
    let clock = TestClock()
    let reads = LockIsolated(0)
    var state = SyncSettingsFeature.State()
    state.status = Self.status(.connected)
    let store = makeStore(state) { client in
      client.transfer = { _, _ in
        try await Task.never()
        return Self.transferResult
      }
      client.status = {
        reads.withValue { $0 += 1 }
        if reads.value == 1 { throw ConfigSyncFailure(code: ConfigSyncErrorCode.busy, message: "Busy.") }
        return Self.status(.connected)
      }
    }
    store.dependencies.continuousClock = clock

    await store.send(.syncTapped(.sync)) { $0.operation = .syncing(.sync) }
    await store.send(.cancelTapped) { $0.operation = .checking }
    await clock.advance(by: .milliseconds(250))
    await store.receive(\.statusLoaded.success) { $0.operation = nil }
    #expect(reads.value == 2)
  }

  @Test func gitHubSignInUsesTheResolvedCLI() async throws {
    // gh is only where the resolver finds it, not on the process PATH.
    let folder = URL.temporaryDirectory.appending(path: "sync-gh-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let fakeGH = folder.appending(path: "gh")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeGH)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeGH.path(percentEncoded: false))
    let client = ConfigSyncClient.live(root: folder, gitHubCLI: { fakeGH.path(percentEncoded: false) })

    #expect(await client.gitHubSignedIn())
  }

  @Test(.dependencies) func profileListKeepsSettingsOrderAndTracksLinksByID() async throws {
    let paths = ConfigSyncPaths(root: URL.temporaryDirectory.appending(path: UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let first = AgentProfile(name: "Work", runtime: .codex, bindsDedicatedHome: true)
    let second = AgentProfile(name: "Work", runtime: .claude, bindsDedicatedHome: true)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock {
      $0.agentProfiles = [second, AgentProfile(name: "Default", runtime: .codex), first]
    }
    for profile in [first, second] {
      let folder = paths.config.appending(path: "profiles/\(profile.id.uuidString)")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try JSONEncoder().encode(profile).write(to: folder.appending(path: "profile.json"))
    }

    var state = SyncSettingsFeature.State()
    state.status = Self.status(.connected)
    state.profileFiles = paths.profileFiles()
    state.profilePath = [first.id]
    let openFile = try #require(state.profileFiles.first { $0.profileID == first.id })
    state.alert = SyncSettingsFeature.moveAlert(openFile)
    #expect(state.syncProfiles.map(\.id) == [second.id, first.id])
    let store = makeStore(state) { client in client.profileFiles = { paths.profileFiles() } }
    let remaining = state.profileFiles.filter { $0.profileID == second.id }
    try FileManager.default.removeItem(at: paths.config.appending(path: "profiles/\(first.id.uuidString)"))
    await store.send(.inspectProfileFiles)
    await store.receive(\.profileFilesLoaded) {
      $0.profileFiles = remaining
      $0.profilePath = []
      $0.alert = nil
    }
    #expect(store.state.syncProfiles.map(\.id) == [second.id])
  }

  @Test(.dependencies) func moveNeedsConfirmationAndRefreshesChoices() async throws {
    let paths = ConfigSyncPaths(root: URL.temporaryDirectory.appending(path: UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: paths.root) }
    let id = UUID().uuidString
    let profile = paths.config.appending(path: "profiles/\(id)")
    try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
    let json = """
      {"id":"\(id)","name":"Work","runtime":"claude","bindsDedicatedHome":true}
      """
    try Data(json.utf8).write(to: profile.appending(path: "profile.json"))
    let files = paths.profileFiles()
    let file = try #require(files.first)
    let moves = LockIsolated<[SyncProfileFile]>([])
    var state = SyncSettingsFeature.State()
    state.profileFiles = files
    let store = makeStore(state) { client in
      client.status = { Self.status(.connected) }
      client.moveProfileFile = { item in moves.withValue { $0.append(item) } }
      client.profileFiles = { paths.profileFiles() }
    }

    await store.send(.moveFileTapped(file))
    await store.send(.refresh) { $0.operation = .checking }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = Self.status(.connected)
    }
    await store.send(.moveFileTapped(file)) { $0.alert = SyncSettingsFeature.moveAlert(file) }
    #expect(moves.value.isEmpty)
    try Data().write(to: profile.appending(path: file.filename))
    await store.send(.alert(.presented(.moveFile(file)))) {
      $0.alert = nil
      $0.operation = .movingFile
    }
    await store.receive(\.fileMoved) { $0.operation = .checking }
    await store.receive(\.profileFilesLoaded) { $0.profileFiles = paths.profileFiles() }
    await store.receive(\.statusLoaded.success) { $0.operation = nil }
    #expect(moves.value == [file])
    await store.send(.moveFileTapped(file))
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
    await store.receive(\.disconnectCompleted.success) { $0.operation = .checking }
    await store.receive(\.statusLoaded.success) {
      $0.operation = nil
      $0.status = Self.status(.notConnected)
    }
  }
}

struct SyncFindingKindNameTests {
  @MainActor @Test func everyKindHasAName() {
    for kind in SyncFinding.Kind.allCases {
      #expect(SyncFinding.Kind.displayNames[kind] != nil, "\(kind.rawValue) has no name")
    }
  }
}
