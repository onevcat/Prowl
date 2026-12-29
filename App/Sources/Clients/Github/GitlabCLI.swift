import Foundation

/// Merge requests and pipelines through the `glab` CLI, in the shape of `GithubCLIClient`.
///
/// shortcut: no rate-limit gate, only the coordinator's pacing; add one if a GitLab host answers 429.
nonisolated struct GitlabCLI: Sendable {
  private static let logger = ProwlLogger("GitlabCLI")
  private static let maxConcurrentQueries = 4

  private let shell: ShellClient
  private let resolver: GithubCLIExecutableResolver

  init(
    shell: ShellClient,
    fallbackExecutableURLs: [URL] = GithubCLIExecutableResolver.defaultFallbackExecutableURLs(executableName: "glab")
  ) {
    self.shell = shell
    resolver = GithubCLIExecutableResolver(
      executableName: "glab", fallbackExecutableURLs: fallbackExecutableURLs)
  }

  // MARK: - Hosts

  private struct AuthStatus: Decodable {
    let hosts: [AuthHost]
  }

  private struct AuthHost: Decodable {
    let host: String
    let tokenSource: String?
  }

  /// Remembers and returns the hosts that have a token. A host that does not answer right now counts
  /// too; `glab` exits 1 for it but still prints the list.
  func refreshHosts() async -> [String] {
    do {
      let output: String
      do {
        output = try await launchGh(
          shell: shell, resolver: resolver, arguments: ["auth", "status", "--all", "--output", "json"], repoRoot: nil)
      } catch let error as ShellClientError {
        output = error.stdout
      }
      let decoder = JSONDecoder()
      decoder.keyDecodingStrategy = .convertFromSnakeCase
      let status = try GithubCLIOutput.decode(AuthStatus.self, from: output, decoder: decoder)
      let hosts = status.hosts.filter { ($0.tokenSource ?? "none") != "none" }.map(\.host).sorted()
      GitlabHosts.replace(with: hosts)
      return hosts
    } catch GithubCLIError.unavailable {
      GitlabHosts.replace(with: [])
      return []
    } catch {
      Self.logger.warning("Failed to list the GitLab hosts of glab", error: error)
      return []
    }
  }

  // MARK: - Merge requests

  func pullRequests(host: String, requests: [CrossRepoPullRequestRequest]) async throws -> CrossRepoPullRequestResult {
    var success: [RepoKey: [String: GithubPullRequest]] = [:]
    var failed: [RepoKey: GithubCLIError] = [:]
    await withTaskGroup(of: (RepoKey, Result<[String: GithubPullRequest], GithubCLIError>).self) { group in
      var remaining = requests[...]
      func addNext() {
        guard let request = remaining.popFirst() else { return }
        group.addTask {
          do {
            return (request.key, .success(try await pullRequests(host: host, request: request)))
          } catch {
            return (request.key, .failure(error as? GithubCLIError ?? .commandFailed(error.localizedDescription)))
          }
        }
      }
      for _ in 0..<Self.maxConcurrentQueries { addNext() }
      for await (key, result) in group {
        switch result {
        case .success(let pullRequests): success[key] = pullRequests
        case .failure(let error): failed[key] = error
        }
        addNext()
      }
    }
    try Task.checkCancellation()
    return CrossRepoPullRequestResult(successByRepo: success, failedRepos: failed)
  }

  func pullRequests(host: String, request: CrossRepoPullRequestRequest) async throws -> [String: GithubPullRequest] {
    var result: [String: GithubPullRequest] = [:]
    for start in stride(from: 0, to: request.branches.count, by: batchPullRequestsChunkSize) {
      let branches = Array(request.branches[start...].prefix(batchPullRequestsChunkSize))
      let mergeRequests = try await mergeRequestsByBranch(
        remote: GithubRemoteInfo(host: host, owner: request.owner, repo: request.repo),
        branches: branches,
        detailBranches: branches.filter(request.detailBranches.contains),
        sourceProjects: request.allowedHeadRepositories
      )
      result.merge(mergeRequests.compactMapValues(\.pullRequest)) { _, new in new }
    }
    return result
  }

  private func mergeRequestsByBranch(
    remote: GithubRemoteInfo,
    branches: [String],
    detailBranches: [String],
    sourceProjects: Set<RepoKey>
  ) async throws -> [String: GitlabMergeRequestResponse.MergeRequest] {
    let output = try await run([
      "api", "graphql", "--hostname", remote.host,
      "-f", "query=\(Self.query(remote: remote, branches: branches, detailBranches: detailBranches))",
    ])
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let response = try GithubCLIOutput.decode(GitlabMergeRequestResponse.self, from: output, decoder: decoder)
    guard response.data?.project != nil else {
      throw GithubCLIError.graphQLError(
        type: "NOT_FOUND",
        message: String(localized: "GitLab project \(remote.owner)/\(remote.repo) was not found for this account.")
      )
    }
    return response.mergeRequestsByBranch(sourceProjects: sourceProjects)
  }

  // shortcut: reads the 100 latest merge requests of up to 25 branches, GitLab's page limit; paginate
  // if long-lived branches push another branch's merge request off the page.
  private static func query(remote: GithubRemoteInfo, branches: [String], detailBranches: [String]) -> String {
    func mergeRequests(_ branches: [String], first: Int, jobs: String) -> String {
      let names = branches.map { "\"\(escapeGraphQLString($0))\"" }.joined(separator: ", ")
      return """
        mergeRequests(sourceBranches: [\(names)], first: \(first), sort: UPDATED_DESC) {
          nodes {
            iid title state draft detailedMergeStatus approved webUrl updatedAt
            sourceBranch targetBranch diffHeadSha commitCount
            sourceProject { fullPath }
            author { username }
            diffStatsSummary { additions deletions }
            headPipeline { id status path \(jobs) }
          }
        }
        """
    }
    let detailed =
      detailBranches.isEmpty
      ? ""
      : "detailed: "
        + mergeRequests(
          detailBranches, first: 5,
          jobs: "jobs(first: 100, retried: false) { nodes { name status allowFailure webPath } }")
    return """
      query {
        project(fullPath: "\(escapeGraphQLString("\(remote.owner)/\(remote.repo)"))") {
          \(mergeRequests(branches, first: 100, jobs: ""))
          \(detailed)
        }
      }
      """
  }

  func merge(_ remote: GithubRemoteInfo, number: Int, strategy: PullRequestMergeStrategy) async throws {
    // `glab` would otherwise only schedule the merge while a pipeline runs.
    var arguments = ["mr", "merge", "\(number)", "--yes", "--auto-merge=false"]
    if strategy != .merge {
      arguments.append("--\(strategy.rawValue)")
    }
    _ = try await run(arguments + Self.repoArgument(remote))
  }

  func close(_ remote: GithubRemoteInfo, number: Int) async throws {
    _ = try await run(["mr", "close", "\(number)"] + Self.repoArgument(remote))
  }

  func markReady(_ remote: GithubRemoteInfo, number: Int) async throws {
    _ = try await run(["mr", "update", "\(number)", "--ready"] + Self.repoArgument(remote))
  }

  // MARK: - Pipelines

  /// The head pipeline of the branch's merge request.
  /// shortcut: only for a source branch in the same project; a fork's pipeline needs the fork's path.
  func latestRun(_ remote: GithubRemoteInfo, branch: String) async throws -> GithubWorkflowRun? {
    let mergeRequests = try await mergeRequestsByBranch(
      remote: remote, branches: [branch], detailBranches: [], sourceProjects: [remote.key])
    guard let pipeline = mergeRequests[branch]?.headPipeline, let id = pipeline.databaseID else {
      return nil
    }
    return GithubWorkflowRun(
      databaseId: id,
      workflowName: nil,
      name: nil,
      displayTitle: nil,
      status: pipeline.status.lowercased(),
      conclusion: pipeline.status == "FAILED" ? "failure" : nil,
      createdAt: nil,
      updatedAt: nil
    )
  }

  func retryPipeline(_ remote: GithubRemoteInfo, id: Int) async throws {
    _ = try await api(remote, "pipelines/\(id)/retry", method: "POST")
  }

  private struct FailedJob: Decodable {
    let id: Int
    let name: String
    let allowFailure: Bool
  }

  func failedJobLogs(_ remote: GithubRemoteInfo, pipelineID: Int) async throws -> String {
    let output = try await api(remote, "pipelines/\(pipelineID)/jobs?scope=failed&per_page=100")
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let jobs = try GithubCLIOutput.decode([FailedJob].self, from: output, decoder: decoder)
    var logs: [String] = []
    for job in jobs where !job.allowFailure {
      let log = try await api(remote, "jobs/\(job.id)/trace")
      logs.append("=== \(job.name) ===\n\(log)")
    }
    return logs.joined(separator: "\n\n")
  }

  // MARK: - Commands

  private func api(_ remote: GithubRemoteInfo, _ path: String, method: String = "GET") async throws -> String {
    let project = "\(remote.owner)/\(remote.repo)".replacing("/", with: "%2F")
    return try await run(["api", "projects/\(project)/\(path)", "--method", method, "--hostname", remote.host])
  }

  private static func repoArgument(_ remote: GithubRemoteInfo) -> [String] {
    ["--repo", "https://\(remote.host)/\(remote.owner)/\(remote.repo)"]
  }

  private func run(_ arguments: [String]) async throws -> String {
    do {
      return try await launchGh(shell: shell, resolver: resolver, arguments: arguments, repoRoot: nil)
    } catch {
      throw githubCLIError(from: error, command: (["glab"] + arguments).joined(separator: " "))
    }
  }
}

extension GithubCLIClient {
  /// Sends the calls for a GitLab host to `glab` and every other call to `gh`. A GitHub account pin
  /// does not apply to a GitLab host.
  func routingGitlabHosts(to gitlab: GitlabCLI) -> GithubCLIClient {
    let github = self
    var client = self
    client.refreshGitlabHosts = { await gitlab.refreshHosts() }
    client.isAvailable = {
      async let isGithubAvailable = github.isAvailable()
      if GitlabHosts.isEmpty {
        _ = await gitlab.refreshHosts()
      }
      return await isGithubAvailable || !GitlabHosts.isEmpty
    }
    client.batchPullRequests = { host, owner, repo, branches, detailBranches, account in
      guard GitlabHosts.contains(host) else {
        return try await github.batchPullRequests(host, owner, repo, branches, detailBranches, account)
      }
      let request = CrossRepoPullRequestRequest(
        owner: owner, repo: repo, branches: branches, detailBranches: detailBranches)
      return try await gitlab.pullRequests(host: host, request: request)
    }
    client.batchPullRequestsAcrossRepositories = { host, requests, account in
      guard GitlabHosts.contains(host) else {
        return try await github.batchPullRequestsAcrossRepositories(host, requests, account)
      }
      return try await gitlab.pullRequests(host: host, requests: requests)
    }
    client.latestRun = { remote, branch, account in
      guard GitlabHosts.contains(remote.host) else {
        return try await github.latestRun(remote, branch, account)
      }
      return try await gitlab.latestRun(remote, branch: branch)
    }
    client.mergePullRequest = { remote, number, strategy, account in
      guard GitlabHosts.contains(remote.host) else {
        return try await github.mergePullRequest(remote, number, strategy, account)
      }
      try await gitlab.merge(remote, number: number, strategy: strategy)
    }
    client.closePullRequest = { remote, number, account in
      guard GitlabHosts.contains(remote.host) else {
        return try await github.closePullRequest(remote, number, account)
      }
      try await gitlab.close(remote, number: number)
    }
    client.markPullRequestReady = { remote, number, account in
      guard GitlabHosts.contains(remote.host) else {
        return try await github.markPullRequestReady(remote, number, account)
      }
      try await gitlab.markReady(remote, number: number)
    }
    client.rerunFailedJobs = { remote, runID, account in
      guard GitlabHosts.contains(remote.host) else {
        return try await github.rerunFailedJobs(remote, runID, account)
      }
      try await gitlab.retryPipeline(remote, id: runID)
    }
    client.failedRunLogs = { remote, runID, account in
      guard GitlabHosts.contains(remote.host) else {
        return try await github.failedRunLogs(remote, runID, account)
      }
      return try await gitlab.failedJobLogs(remote, pipelineID: runID)
    }
    client.runLogs = { remote, runID, account in
      guard GitlabHosts.contains(remote.host) else {
        return try await github.runLogs(remote, runID, account)
      }
      return try await gitlab.failedJobLogs(remote, pipelineID: runID)
    }
    return client
  }
}
