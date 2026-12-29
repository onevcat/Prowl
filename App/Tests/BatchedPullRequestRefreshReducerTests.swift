import Clocks
import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import IdentifiedCollections
import Testing

@testable import Prowl

@Suite(.dependency(\.continuousClock, ImmediateClock()))
@MainActor
struct BatchedPullRequestRefreshReducerTests {
  @Test func refreshDispatchesViaCoordinatorUsingCurrentRemoteInfos() async {
    let context = makeContext()
    let enqueued = LockIsolated<[PullRequestRefreshCoordinator.Request]>([])
    let upstreamInfo = GithubRemoteInfo(host: "github.com", owner: "khoi", repo: "upstream")

    let store = TestStore(initialState: context.state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.gitClient.githubRemoteInfos = { _ in [context.remoteInfo, upstreamInfo] }
      $0.githubCLI.resolveRemoteInfo = { _ in
        Issue.record("gh resolveRemoteInfo should not run when git remotes resolve")
        return nil
      }
      $0.githubCLI.batchPullRequests = { _, _, _, _, _, _ in
        Issue.record("Legacy batchPullRequests should not run on coordinator path")
        return [:]
      }
      $0.pullRequestRefreshCoordinator = PullRequestRefreshCoordinatorClient(
        enqueue: { request in
          enqueued.withValue { $0.append(request) }
        },
        cancelHost: { _ in },
        reset: {}
      )
    }

    await store.send(
      .worktreeInfoEvent(
        .repositoryPullRequestRefresh(
          repository: .local(context.repoRootURL),
          worktreeIDs: context.worktreeIDs
        )
      )
    )
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshRequested) {
      $0.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    }
    await store.receive(\.githubIntegration.pullRequestRefreshBatchCountResolved) {
      $0.githubHostsByRepositoryID[context.repository.id] = ["github.com"]
      $0.prRefreshBatchCountsByRepositoryID[context.repository.id] = 1
      $0.prRefreshRemotePrioritiesByRepositoryID[context.repository.id] = [
        "github.com/khoi/alpha": 0,
        "github.com/khoi/upstream": 1,
      ]
    }
    await store.finish()

    let snapshot = enqueued.value
    #expect(snapshot.count == 1)
    let request = snapshot[0]
    #expect(request.host == "github.com")
    #expect(request.repositories == [context.remoteInfo, upstreamInfo])
    #expect(request.branches == ["main", "feature"])
  }

  @Test func refreshListsChecksOnlyForTheSelectedWorktree() async {
    let context = makeContext()
    var initialState = context.state
    initialState.selection = .worktree(context.featureWorktree.id)
    let enqueued = LockIsolated<[PullRequestRefreshCoordinator.Request]>([])

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.gitClient.githubRemoteInfos = { _ in [context.remoteInfo] }
      $0.pullRequestRefreshCoordinator = PullRequestRefreshCoordinatorClient(
        enqueue: { request in enqueued.withValue { $0.append(request) } },
        cancelHost: { _ in },
        reset: {}
      )
    }
    store.exhaustivity = .off

    await store.send(
      .worktreeInfoEvent(
        .repositoryPullRequestRefresh(
          repository: .local(context.repoRootURL),
          worktreeIDs: context.worktreeIDs
        )
      )
    )
    await store.finish()

    #expect(enqueued.value.map(\.detailBranches) == [[context.featureWorktree.name]])
  }

  @Test func periodicRefreshAsksOnlyForDueWorktrees() async {
    let context = makeContext()
    let now = Date(timeIntervalSince1970: 1_000_000)
    var initialState = context.state
    var merged = WorktreeInfoEntry()
    merged.pullRequest = makePullRequestFixture(state: "MERGED")
    initialState.worktreeInfoByID[context.featureWorktree.id] = merged
    // The merged pull request was answered a minute ago; the branch without one ten minutes ago.
    initialState.pullRequestRefreshCheckpointByWorktreeID = [
      context.featureWorktree.id: makeCheckpoint(
        branch: "feature", pullRequest: merged.pullRequest, answeredAt: now.addingTimeInterval(-60)
      ),
      context.mainWorktree.id: makeCheckpoint(branch: "main", answeredAt: now.addingTimeInterval(-600)),
    ]
    let enqueued = LockIsolated<[PullRequestRefreshCoordinator.Request]>([])

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = now
      $0.gitClient.githubRemoteInfos = { _ in [context.remoteInfo] }
      $0.pullRequestRefreshCoordinator = PullRequestRefreshCoordinatorClient(
        enqueue: { request in enqueued.withValue { $0.append(request) } },
        cancelHost: { _ in },
        reset: {}
      )
    }
    store.exhaustivity = .off

    await store.send(
      .worktreeInfoEvent(
        .repositoryPullRequestRefresh(repository: .local(context.repoRootURL), worktreeIDs: context.worktreeIDs)
      )
    )
    await store.finish()

    #expect(enqueued.value.map(\.branches) == [["main"]])
    #expect(enqueued.value.map(\.worktreeIDs) == [[context.mainWorktree.id]])
  }

  @Test func periodicRefreshWithNothingDueSendsNoQuery() async {
    let context = makeContext()
    let now = Date(timeIntervalSince1970: 1_000_000)
    var initialState = context.state
    initialState.pullRequestRefreshCheckpointByWorktreeID = [
      context.featureWorktree.id: makeCheckpoint(branch: "feature", answeredAt: now.addingTimeInterval(-60)),
      context.mainWorktree.id: makeCheckpoint(branch: "main", answeredAt: now.addingTimeInterval(-60)),
    ]

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = now
      $0.pullRequestRefreshCoordinator = PullRequestRefreshCoordinatorClient(
        enqueue: { _ in Issue.record("Nothing is due, so nothing should be enqueued") },
        cancelHost: { _ in },
        reset: {}
      )
    }

    await store.send(
      .worktreeInfoEvent(
        .repositoryPullRequestRefresh(repository: .local(context.repoRootURL), worktreeIDs: context.worktreeIDs)
      )
    )
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshRequested)
    await store.finish()
  }

  @Test func selectedWorktreeIsAskedForEvenWhenRecentlyAnswered() async {
    let context = makeContext()
    let now = Date(timeIntervalSince1970: 1_000_000)
    var initialState = context.state
    initialState.selection = .worktree(context.featureWorktree.id)
    initialState.pullRequestRefreshCheckpointByWorktreeID = [
      context.featureWorktree.id: makeCheckpoint(branch: "feature", answeredAt: now.addingTimeInterval(-5)),
      context.mainWorktree.id: makeCheckpoint(branch: "main", answeredAt: now.addingTimeInterval(-5)),
    ]
    let enqueued = LockIsolated<[PullRequestRefreshCoordinator.Request]>([])

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = now
      $0.gitClient.githubRemoteInfos = { _ in [context.remoteInfo] }
      $0.pullRequestRefreshCoordinator = PullRequestRefreshCoordinatorClient(
        enqueue: { request in enqueued.withValue { $0.append(request) } },
        cancelHost: { _ in },
        reset: {}
      )
    }
    store.exhaustivity = .off

    await store.send(
      .worktreeInfoEvent(
        .repositoryPullRequestRefresh(repository: .local(context.repoRootURL), worktreeIDs: context.worktreeIDs)
      )
    )
    await store.finish()

    #expect(enqueued.value.map(\.branches) == [["feature"]])
  }

  @Test func markedWorktreeIsAskedDespiteARecentAnswerAndThenUnmarked() async {
    let context = makeContext()
    let now = Date(timeIntervalSince1970: 1_000_000)
    var initialState = context.state
    var merged = WorktreeInfoEntry()
    merged.pullRequest = makePullRequestFixture(state: "MERGED")
    initialState.worktreeInfoByID[context.featureWorktree.id] = merged
    // An answer from the old remote, or before an action, recorded a fresh time.
    initialState.pullRequestRefreshCheckpointByWorktreeID = [
      context.featureWorktree.id: makeCheckpoint(
        branch: "feature", pullRequest: merged.pullRequest, answeredAt: now.addingTimeInterval(-10)
      ),
      context.mainWorktree.id: makeCheckpoint(branch: "main", answeredAt: now.addingTimeInterval(-10)),
    ]
    initialState.pullRequestRefreshForcedWorktreeIDs = [context.featureWorktree.id]
    let enqueued = LockIsolated<[PullRequestRefreshCoordinator.Request]>([])

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = now
      $0.gitClient.githubRemoteInfos = { _ in [context.remoteInfo] }
      $0.pullRequestRefreshCoordinator = PullRequestRefreshCoordinatorClient(
        enqueue: { request in enqueued.withValue { $0.append(request) } },
        cancelHost: { _ in },
        reset: {}
      )
    }
    store.exhaustivity = .off

    await store.send(
      .worktreeInfoEvent(
        .repositoryPullRequestRefresh(repository: .local(context.repoRootURL), worktreeIDs: context.worktreeIDs)
      )
    )
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshRequested) {
      $0.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
      $0.pullRequestRefreshForcedWorktreeIDs = []
      $0.sentPullRequestRefreshMarks = [context.repository.id: [context.featureWorktree.id]]
    }
    await store.finish()

    #expect(enqueued.value.map(\.branches) == [["feature"]])
  }

  @Test func markSurvivesARefreshThatNeverReachesGitHub() async {
    let context = makeContext()
    let now = Date(timeIntervalSince1970: 1_000_000)
    var initialState = context.state
    initialState.pullRequestRefreshCheckpointByWorktreeID = [
      context.featureWorktree.id: makeCheckpoint(branch: "feature", answeredAt: now.addingTimeInterval(-10))
    ]
    initialState.pullRequestRefreshForcedWorktreeIDs = [context.featureWorktree.id]

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = now
      // No GitHub remote resolves, so the refresh completes without a query.
      $0.gitClient.githubRemoteInfos = { _ in [] }
      $0.githubCLI.resolveRemoteInfo = { _ in nil }
      $0.pullRequestRefreshCoordinator = .unimplemented
    }
    store.exhaustivity = .off

    await store.send(
      .worktreeInfoEvent(
        .repositoryPullRequestRefresh(repository: .local(context.repoRootURL), worktreeIDs: context.worktreeIDs)
      )
    )
    await store.finish()
    await store.skipReceivedActions()

    #expect(store.state.pullRequestRefreshForcedWorktreeIDs == [context.featureWorktree.id])
    #expect(store.state.sentPullRequestRefreshMarks.isEmpty)
  }

  @Test func answeredBranchDropsItsMarkAndAnUnansweredOneKeepsIt() async {
    let context = makeContext()
    let now = Date(timeIntervalSince1970: 1_000_000)
    var initialState = context.state
    initialState.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    initialState.sentPullRequestRefreshMarks = [
      context.repository.id: [context.featureWorktree.id, context.mainWorktree.id]
    ]

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = now
      $0.pullRequestRefreshCoordinator = .unimplemented
    }
    store.exhaustivity = .off

    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .refreshed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            prsByBranch: ["feature": makePullRequestFixture()],
            confirmedNoPrBranches: []
          )
        ))
    )
    #expect(
      store.state.sentPullRequestRefreshMarks == [context.repository.id: [context.mainWorktree.id]]
    )
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshCompleted)
    await store.finish()

    #expect(store.state.pullRequestRefreshForcedWorktreeIDs == [context.mainWorktree.id])
    #expect(store.state.sentPullRequestRefreshMarks.isEmpty)
  }

  @Test func markSurvivesWhenOneHostConfirmsAndAnotherFails() async {
    let context = makeContext()
    var initialState = context.state
    initialState.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    initialState.prRefreshBatchCountsByRepositoryID[context.repository.id] = 2
    initialState.sentPullRequestRefreshMarks = [context.repository.id: [context.featureWorktree.id]]

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = refreshDate
      $0.pullRequestRefreshCoordinator = .unimplemented
    }
    store.exhaustivity = .off

    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .refreshed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            prsByBranch: [:],
            confirmedNoPrBranches: ["feature"]
          )
        ))
    )
    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .failed(repositoryID: context.repository.id, worktreeIDs: context.worktreeIDs, message: "host down")
        ))
    )
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshCompleted)
    await store.finish()

    // The failed host leaves the branch's status unknown: no answer is recorded and the mark is back.
    #expect(store.state.pullRequestRefreshCheckpointByWorktreeID.isEmpty)
    #expect(store.state.pullRequestRefreshForcedWorktreeIDs == [context.featureWorktree.id])
  }

  @Test func aBranchWithoutAnAnswerFromGitlabSaysSoUntilTheNextAnswer() async {
    let context = makeContext()
    let host = "git.example.com"
    var initialState = context.state
    initialState.worktreeInfoByID[context.featureWorktree.id] = WorktreeInfoEntry(pullRequest: makePullRequestFixture())
    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = refreshDate
      $0.pullRequestRefreshCoordinator = .unimplemented
    }
    store.exhaustivity = .off
    func info(_ worktree: Worktree) -> WorktreeInfoEntry? { store.state.worktreeInfoByID[worktree.id] }
    func receive(_ outcome: PullRequestRefreshCoordinator.Outcome) async {
      await store.send(.githubIntegration(.pullRequestRefreshBatchOutcome(outcome)))
      await store.finish()
      await store.skipReceivedActions(strict: false)
    }

    await receive(
      .failed(
        repositoryID: context.repository.id, worktreeIDs: context.worktreeIDs, message: "slow",
        uncheckedGitlabHost: host))
    // The old state stays and the row can say that it is old. The other branch does not look like one with no request.
    #expect(info(context.featureWorktree)?.pullRequest != nil)
    #expect(info(context.featureWorktree)?.uncheckedGitlabHost == host)
    #expect(info(context.mainWorktree)?.pullRequest == nil)
    #expect(info(context.mainWorktree)?.uncheckedGitlabHost == host)

    // One remote answered with a merge request, and a different one did not answer.
    await receive(
      .refreshed(
        repositoryID: context.repository.id, worktreeIDs: context.worktreeIDs,
        prsByBranch: ["feature": makePullRequestFixture()], confirmedNoPrBranches: [], isPartial: true,
        uncheckedGitlabHost: host))
    #expect(info(context.featureWorktree)?.uncheckedGitlabHost == nil)
    #expect(info(context.mainWorktree)?.uncheckedGitlabHost == host)

    await receive(
      .refreshed(
        repositoryID: context.repository.id, worktreeIDs: context.worktreeIDs, prsByBranch: [:],
        confirmedNoPrBranches: ["main", "feature"]))
    #expect(info(context.featureWorktree) == nil && info(context.mainWorktree) == nil)

    // GitHub failures keep their own way to tell it.
    await receive(
      .failed(repositoryID: context.repository.id, worktreeIDs: context.worktreeIDs, message: "host down"))
    #expect(info(context.mainWorktree) == nil)
  }

  /// The repository has a remote on GitLab, which has no merge request now, and one on GitHub, which fails.
  @Test(arguments: [true, false])
  func aMergeRequestThatStaysDoesNotLookCurrent(gitlabIsFirst: Bool) async {
    let context = makeContext()
    let host = "git.example.com"
    var initialState = context.state
    initialState.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    initialState.prRefreshBatchCountsByRepositoryID[context.repository.id] = 2
    initialState.worktreeInfoByID[context.featureWorktree.id] = WorktreeInfoEntry(
      pullRequest: makePullRequestFixture(url: "https://\(host)/group/app/-/merge_requests/7"),
      uncheckedGitlabHost: host)
    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = refreshDate
      $0.pullRequestRefreshCoordinator = .unimplemented
    }
    store.exhaustivity = .off

    let outcomes: [PullRequestRefreshCoordinator.Outcome] = [
      .refreshed(
        repositoryID: context.repository.id, worktreeIDs: context.worktreeIDs, prsByBranch: [:],
        confirmedNoPrBranches: ["main", "feature"]),
      .failed(repositoryID: context.repository.id, worktreeIDs: context.worktreeIDs, message: "GitHub is down"),
    ]
    for outcome in gitlabIsFirst ? outcomes : outcomes.reversed() {
      await store.send(.githubIntegration(.pullRequestRefreshBatchOutcome(outcome)))
    }
    await store.finish()
    await store.skipReceivedActions(strict: false)

    let info = store.state.worktreeInfoByID[context.featureWorktree.id]
    #expect(info?.pullRequest?.reference == "!7" && info?.uncheckedGitlabHost == host)
    // GitLab answered, so the failure of GitHub is not a merge request that nobody checked.
    #expect(store.state.worktreeInfoByID[context.mainWorktree.id]?.uncheckedGitlabHost == nil)
  }

  @Test func aLateAnswerChangesNothingAfterTheIntegrationIsOff() async {
    let context = makeContext()
    var initialState = context.state
    initialState.githubIntegrationAvailability = .disabled
    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    }
    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .failed(
            repositoryID: context.repository.id, worktreeIDs: context.worktreeIDs, message: "slow",
            uncheckedGitlabHost: "git.example.com"))))
    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .refreshed(
            repositoryID: context.repository.id, worktreeIDs: context.worktreeIDs,
            prsByBranch: ["feature": makePullRequestFixture()], confirmedNoPrBranches: []))))
  }

  @Test func pullRequestActionMarksItsWorktreeForTheNextRefresh() async {
    let context = makeContext()
    let store = TestStore(initialState: context.state) {
      RepositoriesFeature()
    }
    store.exhaustivity = .off

    await store.send(.githubIntegration(.delayedPullRequestRefresh(context.featureWorktree.id))) {
      $0.pullRequestRefreshForcedWorktreeIDs = [context.featureWorktree.id]
    }
    // The action's delayed refresh runs on the wall clock; under load it may already be done.
    await store.skipInFlightEffects(strict: false)
  }

  @Test func answeredRefreshRecordsWhenEachBranchWasAnswered() async {
    let context = makeContext()
    let now = Date(timeIntervalSince1970: 1_000_000)
    var initialState = context.state
    initialState.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = now
      $0.pullRequestRefreshCoordinator = .unimplemented
    }
    store.exhaustivity = .off

    // GitHub answered for "feature"; "main" stayed unknown after a partial failure.
    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .refreshed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            prsByBranch: ["feature": makePullRequestFixture()],
            confirmedNoPrBranches: []
          )
        ))
    ) {
      $0.pullRequestRefreshCheckpointByWorktreeID = [
        context.featureWorktree.id: makeCheckpoint(
          branch: "feature", pullRequest: makePullRequestFixture(), answeredAt: now
        )
      ]
    }
    await store.finish()
  }

  @Test func periodicRefreshAsksAboutASwitchedBranchAtOnce() async {
    let context = makeContext()
    let now = Date(timeIntervalSince1970: 1_000_000)
    var initialState = context.state
    var merged = WorktreeInfoEntry()
    merged.pullRequest = makePullRequestFixture(state: "MERGED")
    initialState.worktreeInfoByID[context.featureWorktree.id] = merged
    // GitHub answered a minute ago for the merged branch this worktree was on; it is on "feature" now.
    initialState.pullRequestRefreshCheckpointByWorktreeID = [
      context.featureWorktree.id: makeCheckpoint(
        branch: "merged-feature", pullRequest: merged.pullRequest, answeredAt: now.addingTimeInterval(-60)
      ),
      context.mainWorktree.id: makeCheckpoint(branch: "main", answeredAt: now.addingTimeInterval(-60)),
    ]
    let enqueued = LockIsolated<[PullRequestRefreshCoordinator.Request]>([])

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = now
      $0.gitClient.githubRemoteInfos = { _ in [context.remoteInfo] }
      $0.pullRequestRefreshCoordinator = PullRequestRefreshCoordinatorClient(
        enqueue: { request in enqueued.withValue { $0.append(request) } },
        cancelHost: { _ in },
        reset: {}
      )
    }
    store.exhaustivity = .off

    await store.send(
      .worktreeInfoEvent(
        .repositoryPullRequestRefresh(repository: .local(context.repoRootURL), worktreeIDs: context.worktreeIDs)
      )
    )
    await store.finish()

    #expect(enqueued.value.map(\.branches) == [["feature"]])
  }

  @Test func unknownMergeabilityKeepsThePullRequestActiveWhileTheDisplayKeepsTheKnownState() async {
    let context = makeContext()
    let now = Date(timeIntervalSince1970: 1_000_000)
    var initialState = context.state
    initialState.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    var known = WorktreeInfoEntry()
    known.pullRequest = makePullRequestFixture(mergeable: "MERGEABLE", mergeStateStatus: "CLEAN")
    initialState.worktreeInfoByID[context.featureWorktree.id] = known
    let enqueued = LockIsolated<[PullRequestRefreshCoordinator.Request]>([])

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = now
      $0.gitClient.githubRemoteInfos = { _ in [context.remoteInfo] }
      $0.pullRequestRefreshCoordinator = PullRequestRefreshCoordinatorClient(
        enqueue: { request in enqueued.withValue { $0.append(request) } },
        cancelHost: { _ in },
        reset: {}
      )
    }
    store.exhaustivity = .off

    // GitHub is computing mergeability again; the display keeps the known state meanwhile.
    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .refreshed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            prsByBranch: ["feature": makePullRequestFixture(mergeable: "UNKNOWN", mergeStateStatus: "UNKNOWN")],
            confirmedNoPrBranches: ["main"]
          )
        ))
    )
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshCompleted)
    await store.finish()

    #expect(store.state.worktreeInfoByID[context.featureWorktree.id]?.pullRequest?.mergeable == "MERGEABLE")
    #expect(store.state.pullRequestRefreshCheckpointByWorktreeID[context.featureWorktree.id]?.interval == nil)

    // A minute later only the pull request GitHub is still computing is asked about.
    store.dependencies.date.now = now.addingTimeInterval(60)
    await store.send(
      .worktreeInfoEvent(
        .repositoryPullRequestRefresh(repository: .local(context.repoRootURL), worktreeIDs: context.worktreeIDs)
      )
    )
    await store.finish()

    #expect(enqueued.value.map(\.branches) == [["feature"]])
  }

  @Test func partialAnswerShowsItsPullRequestsButRecordsNoCheckpointAndKeepsTheMark() async {
    let context = makeContext()
    var initialState = context.state
    initialState.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    initialState.sentPullRequestRefreshMarks = [context.repository.id: [context.featureWorktree.id]]
    let merged = makePullRequestFixture(state: "MERGED")

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = refreshDate
      $0.pullRequestRefreshCoordinator = .unimplemented
    }
    store.exhaustivity = .off

    // The preferred remote and its fallback failed; a secondary remote answered with a merged PR.
    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .refreshed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            prsByBranch: ["feature": merged],
            confirmedNoPrBranches: [],
            isPartial: true
          )
        ))
    )
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshCompleted)
    await store.finish()

    #expect(store.state.worktreeInfoByID[context.featureWorktree.id]?.pullRequest == merged)
    #expect(store.state.pullRequestRefreshCheckpointByWorktreeID.isEmpty)
    #expect(store.state.pullRequestRefreshForcedWorktreeIDs == [context.featureWorktree.id])
    #expect(store.state.sentPullRequestRefreshMarks.isEmpty)
  }

  @Test func refreshWaitsForAllHostBatchesBeforeCompleting() async {
    let context = makeContext()
    let enqueued = LockIsolated<[PullRequestRefreshCoordinator.Request]>([])
    let githubPullRequest = makePullRequestFixture()
    let enterpriseInfo = GithubRemoteInfo(host: "ghe.example", owner: "khoi", repo: "alpha")

    let store = TestStore(initialState: context.state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = refreshDate
      $0.gitClient.githubRemoteInfos = { _ in [context.remoteInfo, enterpriseInfo] }
      $0.pullRequestRefreshCoordinator = PullRequestRefreshCoordinatorClient(
        enqueue: { request in
          enqueued.withValue { $0.append(request) }
        },
        cancelHost: { _ in },
        reset: {}
      )
    }

    await store.send(
      .worktreeInfoEvent(
        .repositoryPullRequestRefresh(
          repository: .local(context.repoRootURL),
          worktreeIDs: context.worktreeIDs
        )
      )
    )
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshRequested) {
      $0.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    }
    await store.receive(\.githubIntegration.pullRequestRefreshBatchCountResolved) {
      $0.githubHostsByRepositoryID[context.repository.id] = ["github.com", "ghe.example"]
      $0.prRefreshBatchCountsByRepositoryID[context.repository.id] = 2
      $0.prRefreshRemotePrioritiesByRepositoryID[context.repository.id] = [
        "ghe.example/khoi/alpha": 1,
        "github.com/khoi/alpha": 0,
      ]
    }

    #expect(Set(enqueued.value.map(\.host)) == ["github.com", "ghe.example"])

    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .refreshed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            prsByBranch: ["feature": githubPullRequest],
            confirmedNoPrBranches: []
          )
        ))
    ) {
      $0.prRefreshBatchCountsByRepositoryID[context.repository.id] = 1
      $0.prRefreshResultsByRepositoryID[context.repository.id] = ["feature": githubPullRequest]
      $0.prRefreshNoPrBranchesByID[context.repository.id] = []
      $0.prRefreshResultPrioritiesByRepositoryID[context.repository.id] = ["feature": .max]
    }

    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .refreshed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            prsByBranch: [:],
            confirmedNoPrBranches: []
          )
        ))
    ) {
      $0.pullRequestRefreshCheckpointByWorktreeID[context.featureWorktree.id] = makeCheckpoint(
        branch: "feature", pullRequest: githubPullRequest, answeredAt: refreshDate
      )
      $0.prRefreshBatchCountsByRepositoryID = [:]
      $0.prRefreshResultsByRepositoryID = [:]
      $0.prRefreshNoPrBranchesByID = [:]
      $0.prRefreshResultPrioritiesByRepositoryID = [:]
    }
    await store.receive(\.githubIntegration.repositoryPullRequestsLoaded) {
      var entry = WorktreeInfoEntry()
      entry.pullRequest = githubPullRequest
      $0.worktreeInfoByID[context.featureWorktree.id] = entry
    }
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshCompleted) {
      $0.inFlightPullRequestRefreshRepositoryIDs = []
      $0.prRefreshBatchCountsByRepositoryID = [:]
      $0.prRefreshRemotePrioritiesByRepositoryID = [:]
    }
    await store.finish()
  }

  @Test func refreshPrefersHigherPriorityRemoteWhenHostBatchResultsRace() async {
    let context = makeContext()
    let enqueued = LockIsolated<[PullRequestRefreshCoordinator.Request]>([])
    let enterpriseInfo = GithubRemoteInfo(host: "github.enterprise.test", owner: "khoi", repo: "alpha")
    let enterprisePullRequest = makePullRequestFixture(
      title: "Enterprise PR",
      url: "https://github.enterprise.test/khoi/alpha/pull/8"
    )
    let originPullRequest = makePullRequestFixture(
      title: "Origin PR",
      url: "https://github.com/khoi/alpha/pull/7"
    )

    let store = TestStore(initialState: context.state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = refreshDate
      $0.gitClient.githubRemoteInfos = { _ in [context.remoteInfo, enterpriseInfo] }
      $0.pullRequestRefreshCoordinator = PullRequestRefreshCoordinatorClient(
        enqueue: { request in
          enqueued.withValue { $0.append(request) }
        },
        cancelHost: { _ in },
        reset: {}
      )
    }

    await store.send(
      .worktreeInfoEvent(
        .repositoryPullRequestRefresh(
          repository: .local(context.repoRootURL),
          worktreeIDs: context.worktreeIDs
        )
      )
    )
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshRequested) {
      $0.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    }
    await store.receive(\.githubIntegration.pullRequestRefreshBatchCountResolved) {
      $0.githubHostsByRepositoryID[context.repository.id] = ["github.com", "github.enterprise.test"]
      $0.prRefreshBatchCountsByRepositoryID[context.repository.id] = 2
      $0.prRefreshRemotePrioritiesByRepositoryID[context.repository.id] = [
        "github.com/khoi/alpha": 0,
        "github.enterprise.test/khoi/alpha": 1,
      ]
    }

    #expect(Set(enqueued.value.map(\.host)) == ["github.com", "github.enterprise.test"])

    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .refreshed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            prsByBranch: ["feature": enterprisePullRequest],
            confirmedNoPrBranches: []
          )
        ))
    ) {
      $0.prRefreshBatchCountsByRepositoryID[context.repository.id] = 1
      $0.prRefreshResultsByRepositoryID[context.repository.id] = ["feature": enterprisePullRequest]
      $0.prRefreshNoPrBranchesByID[context.repository.id] = []
      $0.prRefreshResultPrioritiesByRepositoryID[context.repository.id] = ["feature": 1]
    }

    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .refreshed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            prsByBranch: ["feature": originPullRequest],
            confirmedNoPrBranches: []
          )
        ))
    ) {
      $0.pullRequestRefreshCheckpointByWorktreeID[context.featureWorktree.id] = makeCheckpoint(
        branch: "feature", pullRequest: originPullRequest, answeredAt: refreshDate
      )
      $0.prRefreshBatchCountsByRepositoryID = [:]
      $0.prRefreshResultsByRepositoryID = [:]
      $0.prRefreshNoPrBranchesByID = [:]
      $0.prRefreshResultPrioritiesByRepositoryID = [:]
    }
    await store.receive(\.githubIntegration.repositoryPullRequestsLoaded) {
      var entry = WorktreeInfoEntry()
      entry.pullRequest = originPullRequest
      $0.worktreeInfoByID[context.featureWorktree.id] = entry
    }
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshCompleted) {
      $0.inFlightPullRequestRefreshRepositoryIDs = []
      $0.prRefreshBatchCountsByRepositoryID = [:]
      $0.prRefreshRemotePrioritiesByRepositoryID = [:]
    }
    await store.finish()
  }

  @Test func refreshResolvesRemoteInfosOnFirstRun() async {
    let context = makeContext()
    let enqueued = LockIsolated<[PullRequestRefreshCoordinator.Request]>([])
    let initialState = context.state

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.gitClient.githubRemoteInfos = { _ in [context.remoteInfo] }
      $0.githubCLI.resolveRemoteInfo = { _ in
        Issue.record("gh resolveRemoteInfo should not run when git remotes resolve")
        return nil
      }
      $0.pullRequestRefreshCoordinator = PullRequestRefreshCoordinatorClient(
        enqueue: { request in
          enqueued.withValue { $0.append(request) }
        },
        cancelHost: { _ in },
        reset: {}
      )
    }

    await store.send(
      .worktreeInfoEvent(
        .repositoryPullRequestRefresh(
          repository: .local(context.repoRootURL),
          worktreeIDs: context.worktreeIDs
        )
      )
    )
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshRequested) {
      $0.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    }
    await store.receive(\.githubIntegration.pullRequestRefreshBatchCountResolved) {
      $0.githubHostsByRepositoryID[context.repository.id] = ["github.com"]
      $0.prRefreshBatchCountsByRepositoryID[context.repository.id] = 1
      $0.prRefreshRemotePrioritiesByRepositoryID[context.repository.id] = [
        "github.com/khoi/alpha": 0
      ]
    }
    await store.finish()

    #expect(enqueued.value.count == 1)
  }

  @Test func refreshPreservesPullRequestsWhenGithubRemotesUnavailable() async {
    let context = makeContext()
    let enqueued = LockIsolated<[PullRequestRefreshCoordinator.Request]>([])
    let stalePullRequest = makePullRequestFixture(url: "https://github.com/khoi/alpha/pull/7")
    var initialState = context.state
    var staleEntry = WorktreeInfoEntry()
    staleEntry.pullRequest = stalePullRequest
    initialState.worktreeInfoByID[context.featureWorktree.id] = staleEntry

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.gitClient.githubRemoteInfos = { _ in [] }
      $0.githubCLI.resolveRemoteInfo = { _ in nil }
      $0.pullRequestRefreshCoordinator = PullRequestRefreshCoordinatorClient(
        enqueue: { request in
          enqueued.withValue { $0.append(request) }
        },
        cancelHost: { _ in },
        reset: {}
      )
    }

    await store.send(
      .worktreeInfoEvent(
        .repositoryPullRequestRefresh(
          repository: .local(context.repoRootURL),
          worktreeIDs: context.worktreeIDs
        )
      )
    )
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshRequested) {
      $0.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    }
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshCompleted) {
      $0.inFlightPullRequestRefreshRepositoryIDs = []
    }
    await store.finish()

    #expect(enqueued.value.isEmpty)
  }

  @Test func coordinatorOutcomeRefreshedTranslatesToLoadedAndCompleted() async {
    let context = makeContext()
    var initialState = context.state
    initialState.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = refreshDate
      $0.pullRequestRefreshCoordinator = .unimplemented
    }

    let pullRequest = makePullRequestFixture()
    let outcome = PullRequestRefreshCoordinator.Outcome.refreshed(
      repositoryID: context.repository.id,
      worktreeIDs: context.worktreeIDs,
      prsByBranch: ["feature": pullRequest],
      confirmedNoPrBranches: []
    )

    await store.send(.githubIntegration(.pullRequestRefreshBatchOutcome(outcome))) {
      $0.pullRequestRefreshCheckpointByWorktreeID[context.featureWorktree.id] = makeCheckpoint(
        branch: "feature", pullRequest: pullRequest, answeredAt: refreshDate
      )
    }
    await store.receive(\.githubIntegration.repositoryPullRequestsLoaded) {
      var entry = WorktreeInfoEntry()
      entry.pullRequest = pullRequest
      $0.worktreeInfoByID[context.featureWorktree.id] = entry
    }
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshCompleted) {
      $0.inFlightPullRequestRefreshRepositoryIDs = []
    }
    await store.finish()
  }

  @Test func coordinatorOutcomeFailedClearsInFlight() async {
    let context = makeContext()
    var initialState = context.state
    initialState.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.pullRequestRefreshCoordinator = .unimplemented
    }

    let outcome = PullRequestRefreshCoordinator.Outcome.failed(
      repositoryID: context.repository.id,
      worktreeIDs: context.worktreeIDs,
      message: "boom"
    )

    await store.send(.githubIntegration(.pullRequestRefreshBatchOutcome(outcome)))
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshCompleted) {
      $0.inFlightPullRequestRefreshRepositoryIDs = []
    }
    await store.finish()
  }

  @Test func rateLimitBlocksFollowTheGate() async {
    let context = makeContext()
    let blocks = [GithubRateLimitBlockFixture.graphQL(host: "github.com")]
    let store = TestStore(initialState: context.state) {
      RepositoriesFeature()
    }

    await store.send(.githubIntegration(.rateLimitBlocksChanged(blocks))) {
      $0.githubRateLimitBlocks = blocks
    }
    await store.send(.githubIntegration(.rateLimitBlocksChanged([]))) {
      $0.githubRateLimitBlocks = []
    }
  }

  @Test func taskForwardsTheGateBlocks() async {
    let context = makeContext()
    let blocks = [GithubRateLimitBlockFixture.graphQL(host: "github.com")]
    let store = TestStore(initialState: context.state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.githubCLI.rateLimitBlocks = {
        AsyncStream { continuation in
          continuation.yield(blocks)
          continuation.yield([])
          continuation.finish()
        }
      }
    }

    store.exhaustivity = .off
    await store.send(.task)
    await store.receive(\.githubIntegration.rateLimitBlocksChanged) {
      $0.githubRateLimitBlocks = blocks
    }
    await store.receive(\.githubIntegration.rateLimitBlocksChanged) {
      $0.githubRateLimitBlocks = []
    }
  }

  @Test func retryNowReleasesTheGateAndRefreshesTheSelectedWorktree() async {
    let context = makeContext()
    var initialState = context.state
    initialState.selection = .worktree(context.featureWorktree.id)
    let retried = LockIsolated(0)
    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.githubCLI.retryRateLimitedRequests = { retried.withValue { $0 += 1 } }
    }
    store.exhaustivity = .off

    await store.send(.githubIntegration(.retryRateLimitedRequests)) {
      $0.pullRequestRefreshForcedWorktreeIDs = [context.featureWorktree.id]
    }
    await store.receive(\.worktreeInfoEvent)

    #expect(retried.value == 1)
  }

  @Test func coordinatorOutcomeConfirmedNoPrClearsStalePullRequest() async {
    let context = makeContext()
    let stalePullRequest = makePullRequestFixture(url: "https://github.com/khoi/alpha/pull/7")
    var initialState = context.state
    initialState.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    var staleEntry = WorktreeInfoEntry()
    staleEntry.pullRequest = stalePullRequest
    initialState.worktreeInfoByID[context.featureWorktree.id] = staleEntry

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = refreshDate
      $0.pullRequestRefreshCoordinator = .unimplemented
    }

    let outcome = PullRequestRefreshCoordinator.Outcome.refreshed(
      repositoryID: context.repository.id,
      worktreeIDs: context.worktreeIDs,
      prsByBranch: [:],
      confirmedNoPrBranches: ["feature"]
    )

    await store.send(.githubIntegration(.pullRequestRefreshBatchOutcome(outcome))) {
      $0.pullRequestRefreshCheckpointByWorktreeID[context.featureWorktree.id] = makeCheckpoint(
        branch: "feature", answeredAt: refreshDate
      )
    }
    await store.receive(\.githubIntegration.repositoryPullRequestsLoaded) {
      $0.worktreeInfoByID.removeValue(forKey: context.featureWorktree.id)
    }
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshCompleted) {
      $0.inFlightPullRequestRefreshRepositoryIDs = []
    }
    await store.finish()
  }

  @Test func coordinatorOutcomeUnknownBranchStatusPreservesPullRequest() async {
    let context = makeContext()
    let stalePullRequest = makePullRequestFixture(url: "https://github.com/khoi/alpha/pull/7")
    var initialState = context.state
    initialState.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    var staleEntry = WorktreeInfoEntry()
    staleEntry.pullRequest = stalePullRequest
    initialState.worktreeInfoByID[context.featureWorktree.id] = staleEntry

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.pullRequestRefreshCoordinator = .unimplemented
    }

    let outcome = PullRequestRefreshCoordinator.Outcome.refreshed(
      repositoryID: context.repository.id,
      worktreeIDs: context.worktreeIDs,
      prsByBranch: [:],
      confirmedNoPrBranches: []
    )

    await store.send(.githubIntegration(.pullRequestRefreshBatchOutcome(outcome)))
    await store.receive(\.githubIntegration.repositoryPullRequestsLoaded)
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshCompleted) {
      $0.inFlightPullRequestRefreshRepositoryIDs = []
    }
    await store.finish()

    #expect(store.state.worktreeInfoByID[context.featureWorktree.id]?.pullRequest == stalePullRequest)
  }

  @Test func confirmedNoPrClearIsSuppressedWhenAnotherHostBatchFailedFirst() async {
    let context = makeContext()
    let stalePullRequest = makePullRequestFixture(url: "https://ghe.example/khoi/alpha/pull/9")
    var initialState = context.state
    initialState.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    initialState.prRefreshBatchCountsByRepositoryID[context.repository.id] = 2
    var staleEntry = WorktreeInfoEntry()
    staleEntry.pullRequest = stalePullRequest
    initialState.worktreeInfoByID[context.featureWorktree.id] = staleEntry

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = refreshDate
      $0.pullRequestRefreshCoordinator = .unimplemented
    }

    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .failed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            message: "enterprise host down"
          )
        ))
    ) {
      $0.prRefreshFailedBatchRepositoryIDs = [context.repository.id]
      $0.prRefreshBatchCountsByRepositoryID[context.repository.id] = 1
    }

    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .refreshed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            prsByBranch: [:],
            confirmedNoPrBranches: ["feature"]
          )
        ))
    ) {
      $0.prRefreshBatchCountsByRepositoryID = [:]
      $0.prRefreshFailedBatchRepositoryIDs = []
    }
    await store.receive(\.githubIntegration.repositoryPullRequestsLoaded)
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshCompleted) {
      $0.inFlightPullRequestRefreshRepositoryIDs = []
    }
    await store.finish()

    #expect(store.state.worktreeInfoByID[context.featureWorktree.id]?.pullRequest == stalePullRequest)
  }

  @Test func confirmedNoPrClearIsDiscardedWhenFinalHostBatchFails() async {
    let context = makeContext()
    let stalePullRequest = makePullRequestFixture(url: "https://ghe.example/khoi/alpha/pull/9")
    var initialState = context.state
    initialState.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    initialState.prRefreshBatchCountsByRepositoryID[context.repository.id] = 2
    var staleEntry = WorktreeInfoEntry()
    staleEntry.pullRequest = stalePullRequest
    initialState.worktreeInfoByID[context.featureWorktree.id] = staleEntry

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = refreshDate
      $0.pullRequestRefreshCoordinator = .unimplemented
    }

    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .refreshed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            prsByBranch: [:],
            confirmedNoPrBranches: ["feature"]
          )
        ))
    ) {
      $0.prRefreshBatchCountsByRepositoryID[context.repository.id] = 1
      $0.prRefreshResultsByRepositoryID[context.repository.id] = [:]
      $0.prRefreshNoPrBranchesByID[context.repository.id] = ["feature"]
      $0.prRefreshResultPrioritiesByRepositoryID[context.repository.id] = [:]
    }

    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .failed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            message: "enterprise host down"
          )
        ))
    ) {
      $0.prRefreshBatchCountsByRepositoryID = [:]
      $0.prRefreshResultsByRepositoryID = [:]
      $0.prRefreshNoPrBranchesByID = [:]
      $0.prRefreshResultPrioritiesByRepositoryID = [:]
    }
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshCompleted) {
      $0.inFlightPullRequestRefreshRepositoryIDs = []
    }
    await store.finish()

    #expect(store.state.worktreeInfoByID[context.featureWorktree.id]?.pullRequest == stalePullRequest)
  }

  @Test func pullRequestFromLaterHostBatchOverridesEarlierConfirmedNoPr() async {
    let context = makeContext()
    let pullRequest = makePullRequestFixture()
    var initialState = context.state
    initialState.inFlightPullRequestRefreshRepositoryIDs = [context.repository.id]
    initialState.prRefreshBatchCountsByRepositoryID[context.repository.id] = 2

    let store = TestStore(initialState: initialState) {
      RepositoriesFeature()
    } withDependencies: {
      $0.date.now = refreshDate
      $0.pullRequestRefreshCoordinator = .unimplemented
    }

    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .refreshed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            prsByBranch: [:],
            confirmedNoPrBranches: ["feature"]
          )
        ))
    ) {
      $0.prRefreshBatchCountsByRepositoryID[context.repository.id] = 1
      $0.prRefreshResultsByRepositoryID[context.repository.id] = [:]
      $0.prRefreshNoPrBranchesByID[context.repository.id] = ["feature"]
      $0.prRefreshResultPrioritiesByRepositoryID[context.repository.id] = [:]
    }

    await store.send(
      .githubIntegration(
        .pullRequestRefreshBatchOutcome(
          .refreshed(
            repositoryID: context.repository.id,
            worktreeIDs: context.worktreeIDs,
            prsByBranch: ["feature": pullRequest],
            confirmedNoPrBranches: []
          )
        ))
    ) {
      $0.pullRequestRefreshCheckpointByWorktreeID[context.featureWorktree.id] = makeCheckpoint(
        branch: "feature", pullRequest: pullRequest, answeredAt: refreshDate
      )
      $0.prRefreshBatchCountsByRepositoryID = [:]
      $0.prRefreshResultsByRepositoryID = [:]
      $0.prRefreshNoPrBranchesByID = [:]
      $0.prRefreshResultPrioritiesByRepositoryID = [:]
    }
    await store.receive(\.githubIntegration.repositoryPullRequestsLoaded) {
      var entry = WorktreeInfoEntry()
      entry.pullRequest = pullRequest
      $0.worktreeInfoByID[context.featureWorktree.id] = entry
    }
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshCompleted) {
      $0.inFlightPullRequestRefreshRepositoryIDs = []
    }
    await store.finish()
  }

  @Test(.dependencies) func refreshSkippedWhenPullRequestStateFetchDisabled() async {
    let context = makeContext()
    let enqueued = LockIsolated<[PullRequestRefreshCoordinator.Request]>([])

    @Shared(.repositorySettings(context.repoRootURL)) var repositorySettings
    $repositorySettings.withLock { $0.fetchPullRequestState = false }

    let store = TestStore(initialState: context.state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.pullRequestRefreshCoordinator = PullRequestRefreshCoordinatorClient(
        enqueue: { request in
          enqueued.withValue { $0.append(request) }
        },
        cancelHost: { _ in },
        reset: {}
      )
    }

    await store.send(
      .worktreeInfoEvent(
        .repositoryPullRequestRefresh(
          repository: .local(context.repoRootURL),
          worktreeIDs: context.worktreeIDs
        )
      )
    )
    await store.receive(\.githubIntegration.repositoryPullRequestRefreshRequested)
    await store.finish()

    #expect(enqueued.value.isEmpty)
  }
}

// MARK: - Fixtures

@MainActor
private func makeContext() -> RefreshTestContext {
  let repoRoot = "/tmp/coord-repo-\(UUID().uuidString)"
  let mainWorktree = Worktree(
    id: repoRoot,
    name: "main",
    detail: "detail",
    workingDirectory: URL(fileURLWithPath: repoRoot),
    repositoryRootURL: URL(fileURLWithPath: repoRoot)
  )
  let featureWorktree = Worktree(
    id: "\(repoRoot)/feature",
    name: "feature",
    detail: "detail",
    workingDirectory: URL(fileURLWithPath: "\(repoRoot)/feature"),
    repositoryRootURL: URL(fileURLWithPath: repoRoot)
  )
  let repository = Repository(
    id: repoRoot,
    rootURL: URL(fileURLWithPath: repoRoot),
    name: "alpha",
    worktrees: IdentifiedArrayOf(uniqueElements: [mainWorktree, featureWorktree])
  )
  var state = RepositoriesFeature.State()
  state.repositories = [repository]
  state.repositoryRoots = [repository.location]
  state.githubIntegrationAvailability = .available
  return RefreshTestContext(
    repoRoot: repoRoot,
    repository: repository,
    mainWorktree: mainWorktree,
    featureWorktree: featureWorktree,
    remoteInfo: GithubRemoteInfo(host: "github.com", owner: "khoi", repo: "alpha"),
    state: state
  )
}

nonisolated private let refreshDate = Date(timeIntervalSince1970: 1_700_000_000)

@MainActor
private struct RefreshTestContext {
  let repoRoot: String
  let repository: Repository
  let mainWorktree: Worktree
  let featureWorktree: Worktree
  let remoteInfo: GithubRemoteInfo
  let state: RepositoriesFeature.State

  var repoRootURL: URL { URL(fileURLWithPath: repoRoot) }
  var worktreeIDs: [Worktree.ID] { [mainWorktree.id, featureWorktree.id] }
}

nonisolated private func makeCheckpoint(
  branch: String,
  pullRequest: GithubPullRequest? = nil,
  answeredAt: Date
) -> PullRequestRefreshCadence.Checkpoint {
  PullRequestRefreshCadence.Checkpoint(branch: branch, pullRequest: pullRequest, answeredAt: answeredAt)
}

nonisolated private func makePullRequestFixture(
  title: String = "Coord PR",
  url: String = "https://example.com/coord-pr/7",
  state: String = "OPEN",
  mergeable: String? = nil,
  mergeStateStatus: String? = nil
) -> GithubPullRequest {
  GithubPullRequest(
    number: 7,
    title: title,
    state: state,
    additions: 0,
    deletions: 0,
    isDraft: false,
    reviewDecision: nil,
    mergeable: mergeable,
    mergeStateStatus: mergeStateStatus,
    updatedAt: nil,
    url: url,
    headRefName: "feature",
    baseRefName: "main",
    commitsCount: 1,
    authorLogin: "khoi",
    statusCheckRollup: nil
  )
}
