import Clocks
import Foundation
import Testing

@testable import Prowl

private actor CallProbe {
  private(set) var calls: [[String]] = []

  func record(_ call: [String]) {
    calls.append(call)
  }
}

struct GitlabCLITests {
  private static let host = "git.gitlab-cli-tests.example"
  private static let remote = GithubRemoteInfo(host: host, owner: "group/sub", repo: "app")

  private func withHost(_ operation: () async throws -> Void) async rethrows {
    try await GitlabHosts.$current.withValue(GitlabHosts([GitlabHost(host: Self.host)])) {
      try await operation()
    }
  }

  /// Moves the time on until `operation` ends, because its timer can start late.
  private func whileTimePasses<Value>(
    on clock: TestClock<Duration>, by step: Duration, _ operation: () async throws -> Value
  ) async rethrows -> Value {
    let timer = Task {
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(5))
        await clock.advance(by: step)
      }
    }
    defer { timer.cancel() }
    return try await operation()
  }

  private func client(
    probe: CallProbe = CallProbe(),
    installed: Set<String> = ["gh", "glab"],
    respond: @escaping @Sendable ([String]) throws -> String
  ) -> GithubCLIClient {
    let shell = ShellClient(
      run: { _, arguments, _ in
        ShellOutput(stdout: installed.contains(arguments[0]) ? "/usr/bin/\(arguments[0])" : "", stderr: "", exitCode: 0)
      },
      runLoginImpl: { executableURL, arguments, _, _ in
        let call = [executableURL.lastPathComponent] + arguments
        await probe.record(call)
        guard call[0] != "which" else { return ShellOutput(stdout: "", stderr: "", exitCode: 0) }
        return ShellOutput(stdout: try respond(call), stderr: "", exitCode: 0)
      }
    )
    return GithubCLIClient.live(shell: shell, fallbackExecutableURLs: [])
      .routingGitlabHosts(to: GitlabCLI(shell: shell, fallbackExecutableURLs: []))
  }

  private func mergeRequest(
    iid: Int,
    state: String = "opened",
    status: String = "MERGEABLE",
    branch: String = "feat",
    source: String = "group/sub/app",
    pipeline: String = "null"
  ) -> String {
    """
    {"iid":"\(iid)","title":"T","state":"\(state)","draft":false,"detailedMergeStatus":"\(status)","approved":true,
    "webUrl":"https://\(Self.host)/group/sub/app/-/merge_requests/\(iid)","updatedAt":"2026-12-29T07:11:30Z",
    "sourceBranch":"\(branch)","targetBranch":"main","diffHeadSha":"abc","commitCount":2,
    "sourceProject":{"fullPath":"\(source)"},"author":{"username":"dev"},
    "diffStatsSummary":{"additions":10,"deletions":1},"headPipeline":\(pipeline)}
    """
  }

  private func response(_ nodes: [String], detailed: [String] = []) -> String {
    """
    {"data":{"project":{"mergeRequests":{"nodes":[\(nodes.joined(separator: ","))]},
    "detailed":{"nodes":[\(detailed.joined(separator: ","))]}}}}
    """
  }

  nonisolated private static let hostList = """
    {"hosts":[{"host":"Git.Custom.example","state":"error","token_source":"keyring","ssh_host":"ssh.custom.example"},
    {"host":"gitlab.com","state":"error","token_source":"none"}]}
    """

  nonisolated private static func failure(stdout: String = "", stderr: String = "") -> ShellClientError {
    ShellClientError(command: "glab", stdout: stdout, stderr: stderr, exitCode: 1)
  }

  @Test func hostsWithATokenAreGitlabEvenWhenGlabReportsAnError() async {
    let client = client { _ in throw Self.failure(stdout: Self.hostList) }
    await GitlabHosts.$current.withValue(GitlabHosts()) {
      #expect(CodeHost.from(host: "git.custom.example") == .unknown)
      #expect(await client.gitlabStatus() == .signedIn(["Git.Custom.example"]))
      #expect(CodeHost.from(host: "git.custom.example") == .gitlab)
      #expect(!GitlabHosts.contains("gitlab.com"))
      // `glab` gets the host as it spells it, also for a remote on the SSH host.
      let remote = GithubRemoteInfo(host: "Git.Custom.example", owner: "group", repo: "app")
      #expect(GitClient.parseGithubRemoteInfo("https://git.custom.example/group/app.git") == remote)
      #expect(GitClient.parseGithubRemoteInfo("git@ssh.custom.example:group/app.git") == remote)
    }
  }

  @Test func githubAvailabilityDoesNotAskGlab() async {
    let probe = CallProbe()
    let client = client(probe: probe) { _ in Self.hostList }
    await GitlabHosts.$current.withValue(GitlabHosts()) {
      #expect(await client.isAvailable())
      #expect(await probe.calls == [["gh", "--version"]])
      #expect(await client.loadGitlabHosts())
      #expect(await !client.loadGitlabHosts())
      #expect(await probe.calls.count == 2)
    }
  }

  @Test func onlyGlabMakesTheIntegrationAvailableWithoutLookingForGhAgain() async {
    let probe = CallProbe()
    let client = client(probe: probe, installed: ["glab"]) { _ in Self.hostList }
    await GitlabHosts.$current.withValue(GitlabHosts()) {
      #expect(await client.isAvailable())
      let calls = await probe.calls
      await #expect(throws: GithubCLIError.unavailable) {
        try await client.batchPullRequestsAcrossRepositories("github.com", [], nil)
      }
      #expect(await client.resolveRemoteInfo(URL(filePath: "/tmp/repo")) == nil)
      #expect(await probe.calls == calls)
    }
  }

  @Test func missingGlabIsLookedUpAgainOnlyForTheStatus() async {
    let probe = CallProbe()
    let client = client(probe: probe, installed: ["gh"]) { _ in "" }
    await GitlabHosts.$current.withValue(GitlabHosts()) {
      #expect(await !client.loadGitlabHosts())
      #expect(await !client.loadGitlabHosts())
      #expect(await probe.calls == [["which", "glab"]])
      #expect(await client.gitlabStatus() == .notInstalled)
      #expect(await probe.calls.count == 2)
    }
  }

  @Test func statusTellsWhyThereAreNoHosts() async {
    await GitlabHosts.$current.withValue(GitlabHosts()) {
      let outdated = client { _ in throw Self.failure(stderr: "  ERROR\n\n  Unknown flag: --output.") }
      #expect(await outdated.gitlabStatus() == .outdated)
      let signedOut = client { _ in
        throw Self.failure(stdout: #"{"hosts":[{"host":"gitlab.com","state":"error","token_source":"none"}]}"#)
      }
      #expect(await signedOut.gitlabStatus() == .notAuthenticated)
      let broken = client { _ in throw Self.failure(stderr: "boom") }
      guard case .error = await broken.gitlabStatus() else {
        Issue.record("Expected an error")
        return
      }
    }
  }

  @Test func remotesAndMergeRequestURLsKeepNestedGroups() async {
    #expect(GitClient.parseGithubRemoteInfo("git@\(Self.host):group/sub/app.git") == nil)
    await withHost {
      #expect(GitClient.parseGithubRemoteInfo("git@\(Self.host):group/sub/app.git") == Self.remote)
      #expect(
        GitClient.parseGithubRemoteInfo("https://\(Self.host)/group/sub/app/-/merge_requests/7") == Self.remote)
    }
  }

  @Test func aMergedGitlabHeadSupportsBothSavedAndLookedUpArchiveEvidence() async throws {
    let merged = mergeRequest(iid: 9, state: "merged", status: "NOT_OPEN")
    let output = response([merged], detailed: [merged])
    let client = client(installed: ["glab"]) { _ in output }
    let tree = Worktree(
      name: "feat", detail: "", location: .local(URL(filePath: "/feat")),
      repositoryLocation: .local(URL(filePath: "/main")))
    let revision = GitClient.ArchiveRevision(head: "abc", branch: "feat")
    try await withHost {
      let rows = try await client.batchPullRequests(Self.host, "group/sub", "app", ["feat"], [], nil)
      let saved = ArchivedWorktree.Identity(tree, revision: revision, merged: rows["feat"])
      #expect(saved.mergedHead == revision.head)

      let check = ArchiveInspection(
        id: UUID(), target: .init(worktreeID: tree.id, repositoryID: tree.repositoryLocation.id),
        archive: .init(id: tree.id, archivedAt: .distantPast), tree: tree, period: .oneDay,
        created: nil, fetchesPullRequests: true, account: nil)
      var git = GitClientDependency.testValue
      git.githubRemoteInfos = { [remote = Self.remote] _ in [remote] }
      git.archiveRevision = { _ in revision }
      git.removalRisks = { _, head in
        head == revision.head ? [] : [.init(submodulePath: nil, kind: .unpushedCommits(1))]
      }
      let outcome = await check.inspect(git: git, client: client)
      #expect(outcome == .safe(onBranch: true))
    }
  }

  @Test func mergeRequestsMapToPullRequestsOfTheirBranch() async throws {
    let output = response([
      mergeRequest(iid: 9, state: "merged", status: "NOT_OPEN"),
      mergeRequest(
        iid: 7, status: "NOT_APPROVED", pipeline: #"{"id":"gid://gitlab/Ci::Pipeline/5","status":"FAILED"}"#),
      mergeRequest(iid: 8, branch: "other", source: "stranger/app"),
    ])
    let client = client { _ in output }
    try await withHost {
      let result = try await client.batchPullRequestsAcrossRepositories(
        Self.host,
        [CrossRepoPullRequestRequest(owner: "group/sub", repo: "app", branches: ["feat", "other"])],
        // A GitHub pin of the repository must not stop its GitLab remote.
        GithubAccountOverride(host: "github.com", login: "someone")
      )
      let pullRequests = try #require(result.successByRepo[Self.remote.key])
      #expect(Set(pullRequests.keys) == ["feat"])
      let pullRequest = try #require(pullRequests["feat"])
      #expect(pullRequest.number == 7)
      #expect(pullRequest.state == "OPEN")
      #expect(pullRequest.reviewDecision == "REVIEW_REQUIRED")
      #expect(pullRequest.codeHostName == "GitLab")
      #expect(pullRequest.checkBreakdown.failed == 1)
      #expect(PullRequestMergeReadiness(pullRequest: pullRequest).blockingReason == .checksFailed(1))
    }
  }

  @Test(
    arguments: [
      ("MERGEABLE", nil),
      ("CONFLICT", .mergeConflicts),
      ("REQUESTED_CHANGES", .changesRequested),
      ("DISCUSSIONS_NOT_RESOLVED", .blocked),
    ] as [(String, PullRequestMergeBlockingReason?)])
  func mergeStatusDecidesReadiness(status: String, reason: PullRequestMergeBlockingReason?) async throws {
    let output = response([mergeRequest(iid: 1, status: status)])
    let client = client { _ in output }
    try await withHost {
      let pullRequests = try await client.batchPullRequests(Self.host, "group/sub", "app", ["feat"], [], nil)
      let pullRequest = try #require(pullRequests["feat"])
      #expect(PullRequestMergeReadiness(pullRequest: pullRequest).blockingReason == reason)
    }
  }

  @Test func detailedBranchListsJobs() async throws {
    let pipeline = """
      {"id":"gid://gitlab/Ci::Pipeline/5","status":"FAILED","path":"/group/sub/app/-/pipelines/5","jobs":{"nodes":[
      {"name":"build","status":"SUCCESS","allowFailure":false,"webPath":"/group/sub/app/-/jobs/1"},
      {"name":"lint","status":"FAILED","allowFailure":true,"webPath":"/group/sub/app/-/jobs/2"},
      {"name":"deploy","status":"MANUAL","allowFailure":true,"webPath":null},
      {"name":"after deploy","status":"CREATED","allowFailure":false,"webPath":null}]}}
      """
    let output = response([mergeRequest(iid: 1)], detailed: [mergeRequest(iid: 1, pipeline: pipeline)])
    let client = client { _ in output }
    try await withHost {
      let pullRequests = try await client.batchPullRequests(Self.host, "group/sub", "app", ["feat"], ["feat"], nil)
      let checks = try #require(pullRequests["feat"]?.statusCheckRollup?.checks)
      // No listed job explains the failure, so the pipeline itself is listed too.
      #expect(checks.map(\.name) == ["build", "lint", "deploy", "after deploy", "Pipeline"])
      #expect(checks.map(\.checkState) == [.success, .success, .skipped, .skipped, .failure])
      #expect(checks.first?.detailsUrl == "https://\(Self.host)/group/sub/app/-/jobs/1")
    }
  }

  @Test func unknownProjectFailsWithoutFallback() async throws {
    let client = client { _ in #"{"data":{"project":null}}"# }
    try await withHost {
      let result = try await client.batchPullRequestsAcrossRepositories(
        Self.host, [CrossRepoPullRequestRequest(owner: "group/sub", repo: "app", branches: ["feat"])], nil)
      #expect(result.failedRepos[Self.remote.key]?.allowsFallback == false)
    }
  }

  @Test func aProjectThatDoesNotAnswerDoesNotTakeTheOthersWithIt() async throws {
    let output = response([mergeRequest(iid: 7)])
    let clock = TestClock()
    let shell = ShellClient(
      run: { _, arguments, _ in ShellOutput(stdout: "/usr/bin/\(arguments[0])", stderr: "", exitCode: 0) },
      runLoginImpl: { _, arguments, _, _ in
        if arguments.contains(where: { $0.contains("group/slow") }) { try await Task.sleep(for: .seconds(600)) }
        return ShellOutput(stdout: output, stderr: "", exitCode: 0)
      })
    let client = GithubCLIClient.live(shell: shell, fallbackExecutableURLs: [])
      .routingGitlabHosts(to: GitlabCLI(shell: shell, clock: clock, fallbackExecutableURLs: []))
    try await withHost {
      let result = try await whileTimePasses(on: clock, by: .milliseconds(100)) {
        try await client.batchPullRequestsAcrossRepositories(
          Self.host,
          [
            CrossRepoPullRequestRequest(owner: "group", repo: "slow", branches: ["feat"]),
            CrossRepoPullRequestRequest(owner: "group/sub", repo: "app", branches: ["feat"]),
          ], nil)
      }
      #expect(result.successByRepo[Self.remote.key]?["feat"]?.number == 7)
      #expect(Array(result.failedRepos.keys) == [RepoKey(owner: "group", repo: "slow")])
    }
  }

  /// 26 branches are two queries. Each is faster than the limit, but both together are not.
  @Test func theLimitIsForAllQueriesOfAProject() async throws {
    let output = response([mergeRequest(iid: 7)])
    let clock = TestClock()
    let probe = CallProbe()
    let shell = ShellClient(
      run: { _, arguments, _ in ShellOutput(stdout: "/usr/bin/\(arguments[0])", stderr: "", exitCode: 0) },
      runLoginImpl: { _, arguments, _, _ in
        if arguments.contains(where: { $0.contains("group/slow") }) {
          await probe.record(arguments)
          try await clock.sleep(for: GitlabCLI.projectLimit * 0.7)
        }
        return ShellOutput(stdout: output, stderr: "", exitCode: 0)
      })
    let gitlab = GitlabCLI(shell: shell, clock: clock, fallbackExecutableURLs: [])
    let branches = (0..<26).map { "branch-\($0)" }
    let result = try await whileTimePasses(on: clock, by: .milliseconds(100)) {
      try await gitlab.pullRequests(
        host: Self.host,
        requests: [
          CrossRepoPullRequestRequest(owner: "group", repo: "slow", branches: branches),
          CrossRepoPullRequestRequest(owner: "group/sub", repo: "app", branches: ["feat"]),
        ])
    }
    #expect(Array(result.successByRepo.keys) == [Self.remote.key])
    #expect(Array(result.failedRepos.keys) == [RepoKey(owner: "group", repo: "slow")])
    #expect(await probe.calls.count == 2)
  }

  @Test func aMergeRequestHasTheReferenceOfGitlab() async throws {
    let output = response([mergeRequest(iid: 7)])
    let client = client { _ in output }
    try await withHost {
      let result = try await client.batchPullRequests(Self.host, "group/sub", "app", ["feat"], [], nil)
      let mergeRequest = try #require(result["feat"])
      #expect(mergeRequest.isMergeRequest && mergeRequest.reference == "!7")
      let display = WorktreePullRequestDisplay(worktreeName: "feat", pullRequest: mergeRequest)
      #expect(display.pullRequestBadgeStyle?.text == "!7")
      #expect(PullRequestStatusModel(pullRequest: mergeRequest)?.badgeText == "!7")
      let status = try #require(PullRequestStatusModel(pullRequest: mergeRequest)).statusText
      let old = PullRequestStatusModel(pullRequest: mergeRequest, isUnchecked: true)
      #expect(old?.statusText == "Not updated - \(status)")
    }
    let pullRequest = GithubPullRequest(
      number: 1, title: "T", state: "OPEN", additions: 0, deletions: 0, isDraft: false, reviewDecision: nil,
      mergeable: nil, mergeStateStatus: nil, updatedAt: nil, url: "https://github.com/octo/repo/pull/1",
      headRefName: nil, baseRefName: "main", commitsCount: 1, authorLogin: nil, statusCheckRollup: nil)
    #expect(!pullRequest.isMergeRequest && pullRequest.reference == "#1")
  }

  @Test func actionsRunGlabForGitlabAndGhForGithub() async throws {
    let probe = CallProbe()
    let client = client(probe: probe) { _ in "" }
    let github = GithubRemoteInfo(host: "github.com", owner: "octo", repo: "repo")
    try await withHost {
      try await client.mergePullRequest(Self.remote, 1, .merge, nil)
      try await client.mergePullRequest(Self.remote, 2, .squash, nil)
      try await client.closePullRequest(Self.remote, 3, nil)
      try await client.markPullRequestReady(Self.remote, 4, nil)
      try await client.rerunFailedJobs(Self.remote, 5, nil)
      try await client.closePullRequest(github, 6, nil)
    }
    let repo = ["--repo", "https://\(Self.host)/group/sub/app"]
    #expect(
      await probe.calls == [
        ["glab", "mr", "merge", "1", "--yes", "--auto-merge=false"] + repo,
        ["glab", "mr", "merge", "2", "--yes", "--auto-merge=false", "--squash"] + repo,
        ["glab", "mr", "close", "3"] + repo,
        ["glab", "mr", "update", "4", "--ready"] + repo,
        ["glab", "api", "projects/group%2Fsub%2Fapp/pipelines/5/retry", "--method", "POST", "--hostname", Self.host],
        ["gh", "pr", "close", "6", "--repo", "github.com/octo/repo"],
      ])
  }

  @Test func failureLogsComeFromTheFailedJobsOfTheHeadPipeline() async throws {
    let output = response([
      mergeRequest(iid: 1, pipeline: #"{"id":"gid://gitlab/Ci::Pipeline/5","status":"FAILED"}"#)
    ])
    let client = client { call in
      if call.contains("graphql") { return output }
      if call.contains(where: { $0.hasSuffix("/pipelines/5/jobs?scope=failed&per_page=100") }) {
        return #"[{"id":11,"name":"test","allow_failure":false},{"id":12,"name":"lint","allow_failure":true}]"#
      }
      return call.contains(where: { $0.hasSuffix("/jobs/11/trace") }) ? "boom" : "unexpected"
    }
    try await withHost {
      let run = try #require(try await client.latestRun(Self.remote, "feat", nil))
      #expect(run.conclusion == "failure")
      #expect(try await client.failedRunLogs(Self.remote, run.databaseId, nil) == "=== test ===\nboom")
      #expect(try await client.runLogs(Self.remote, run.databaseId, nil).isEmpty)
    }
  }
}
