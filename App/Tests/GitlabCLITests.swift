import Foundation
import Testing

@testable import Prowl

private actor CallProbe {
  private(set) var calls: [[String]] = []

  func record(_ call: [String]) {
    calls.append(call)
  }
}

// `GitlabHosts` is one set for the process, so these tests run one after another and restore it.
@Suite(.serialized)
struct GitlabCLITests {
  private static let host = "git.gitlab-cli-tests.example"
  private static let remote = GithubRemoteInfo(host: host, owner: "group/sub", repo: "app")

  private func withHost(_ operation: () async throws -> Void) async rethrows {
    GitlabHosts.replace(with: [Self.host])
    defer { GitlabHosts.replace(with: []) }
    try await operation()
  }

  private func client(
    probe: CallProbe = CallProbe(),
    respond: @escaping @Sendable ([String]) throws -> String
  ) -> GithubCLIClient {
    let shell = ShellClient(
      run: { _, arguments, _ in ShellOutput(stdout: "/usr/bin/\(arguments[0])", stderr: "", exitCode: 0) },
      runLoginImpl: { executableURL, arguments, _, _ in
        let call = [executableURL.lastPathComponent] + arguments
        await probe.record(call)
        return ShellOutput(stdout: try respond(call), stderr: "", exitCode: 0)
      }
    )
    return GithubCLIClient.live(shell: shell).routingGitlabHosts(to: GitlabCLI(shell: shell))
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

  @Test func hostsWithATokenAreGitlabEvenWhenGlabReportsAnError() async {
    defer { GitlabHosts.replace(with: []) }
    let client = client { call in
      guard call.first == "glab" else { return "" }
      throw ShellClientError(
        command: "glab",
        stdout: """
          {"hosts":[{"host":"Git.Custom.example","state":"error","token_source":"keyring"},
          {"host":"gitlab.com","state":"error","token_source":"none"}]}
          """,
        stderr: "",
        exitCode: 1
      )
    }

    #expect(CodeHost.from(host: "git.custom.example") == .unknown)
    #expect(await client.isAvailable())
    #expect(CodeHost.from(host: "git.custom.example") == .gitlab)
    #expect(!GitlabHosts.contains("gitlab.com"))
  }

  @Test func remotesAndMergeRequestURLsKeepNestedGroups() async {
    #expect(GitClient.parseGithubRemoteInfo("git@\(Self.host):group/sub/app.git") == nil)
    await withHost {
      #expect(GitClient.parseGithubRemoteInfo("git@\(Self.host):group/sub/app.git") == Self.remote)
      #expect(
        GitClient.parseGithubRemoteInfo("https://\(Self.host)/group/sub/app/-/merge_requests/7") == Self.remote)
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
    }
  }
}
