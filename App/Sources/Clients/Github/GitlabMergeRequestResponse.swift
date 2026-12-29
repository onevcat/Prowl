import Foundation

/// The answer to `GitlabCLI`'s merge request query, and its translation to the GitHub values that the
/// rest of the app reads.
nonisolated struct GitlabMergeRequestResponse: Decodable {
  let data: Payload?

  struct Payload: Decodable {
    let project: Project?
  }

  struct Project: Decodable {
    let mergeRequests: Connection
    let detailed: Connection?
  }

  struct Connection: Decodable {
    let nodes: [MergeRequest]
  }

  struct MergeRequest: Decodable {
    let iid: String
    let title: String
    let state: String
    let draft: Bool
    let detailedMergeStatus: String?
    let approved: Bool?
    let webUrl: String
    let updatedAt: Date?
    let sourceBranch: String
    let targetBranch: String
    let diffHeadSha: String?
    let commitCount: Int?
    let sourceProject: SourceProject?
    let author: Author?
    let diffStatsSummary: DiffStats?
    let headPipeline: Pipeline?
  }

  struct SourceProject: Decodable {
    let fullPath: String
  }

  struct Author: Decodable {
    let username: String
  }

  struct DiffStats: Decodable {
    let additions: Int
    let deletions: Int
  }

  struct Pipeline: Decodable {
    let id: String
    let status: String
    let path: String?
    let jobs: Jobs?
  }

  struct Jobs: Decodable {
    let nodes: [Job]
  }

  struct Job: Decodable {
    let name: String?
    let status: String?
    let allowFailure: Bool
    let webPath: String?
  }

  /// The best merge request of each branch: open before merged before closed, then the latest update.
  /// A fork can use the same branch name, so the source project must be one of `sourceProjects`.
  func mergeRequestsByBranch(sourceProjects: Set<RepoKey>) -> [String: MergeRequest] {
    let allowedPaths = Set(sourceProjects.map(\.normalizedHeadRepositoryKey))
    // The detailed answers come last and win a tie, because they also list the jobs.
    let nodes = (data?.project?.mergeRequests.nodes ?? []) + (data?.project?.detailed?.nodes ?? [])
    var best: [String: MergeRequest] = [:]
    for node in nodes {
      guard let path = node.sourceProject?.fullPath.lowercased(), allowedPaths.contains(path) else {
        continue
      }
      if let current = best[node.sourceBranch], node.rank < current.rank {
        continue
      }
      best[node.sourceBranch] = node
    }
    return best
  }
}

extension GitlabMergeRequestResponse.MergeRequest {
  nonisolated fileprivate var rank: (Int, Date) {
    let stateRank =
      switch githubState {
      case "OPEN": 2
      case "MERGED": 1
      default: 0
      }
    return (stateRank, updatedAt ?? .distantPast)
  }

  nonisolated private var githubState: String {
    switch state {
    // GitLab locks a merge request while it merges.
    case "opened", "locked": "OPEN"
    default: state.uppercased()
    }
  }

  nonisolated private var mergeable: String {
    switch detailedMergeStatus {
    case "MERGEABLE": "MERGEABLE"
    case "CONFLICT": "CONFLICTING"
    case "UNCHECKED", "CHECKING", "PREPARING", "APPROVALS_SYNCING", nil: "UNKNOWN"
    default: "BLOCKED"
    }
  }

  nonisolated private var reviewDecision: String? {
    switch detailedMergeStatus {
    case "REQUESTED_CHANGES": "CHANGES_REQUESTED"
    case "NOT_APPROVED": "REVIEW_REQUIRED"
    default: approved == true ? "APPROVED" : nil
    }
  }

  nonisolated var pullRequest: GithubPullRequest? {
    guard let number = Int(iid) else {
      return nil
    }
    return GithubPullRequest(
      number: number,
      title: title,
      state: githubState,
      additions: diffStatsSummary?.additions ?? 0,
      deletions: diffStatsSummary?.deletions ?? 0,
      isDraft: draft,
      reviewDecision: reviewDecision,
      mergeable: mergeable,
      updatedAt: updatedAt,
      url: webUrl,
      headRefName: sourceBranch,
      baseRefName: targetBranch,
      commitsCount: commitCount,
      authorLogin: author?.username,
      statusCheckRollup: headPipeline?.rollup(webURL: URL(string: webUrl)),
      headRefOid: diffHeadSha
    )
  }
}

extension GitlabMergeRequestResponse.Pipeline {
  nonisolated var databaseID: Int? {
    id.split(separator: "/").last.flatMap { Int($0) }
  }

  nonisolated func rollup(webURL: URL?) -> GithubPullRequestStatusCheckRollup {
    func url(_ path: String?) -> String? {
      path.flatMap { URL(string: $0, relativeTo: webURL)?.absoluteString }
    }
    let pipelineCheck = Self.check(name: "Pipeline", detailsUrl: url(path), status: status)
    guard let jobs, !jobs.nodes.isEmpty else {
      return GithubPullRequestStatusCheckRollup(
        checks: [], counts: PullRequestCheckBreakdown(checks: [pipelineCheck]))
    }
    let isRunning = pipelineCheck.checkState == .inProgress
    var checks = jobs.nodes.map { job in
      let check = Self.check(
        name: job.name, detailsUrl: url(job.webPath), status: job.status, allowFailure: job.allowFailure)
      // Jobs behind a manual job never start by themselves once the pipeline has settled.
      guard !isRunning, check.checkState == .inProgress else {
        return check
      }
      return Self.check(name: job.name, detailsUrl: check.detailsUrl, status: "SKIPPED")
    }
    // A child pipeline can decide the status of the pipeline while no listed job shows it.
    if [.failure, .inProgress].contains(pipelineCheck.checkState),
      !checks.contains(where: { $0.checkState == pipelineCheck.checkState })
    {
      checks.append(pipelineCheck)
    }
    return GithubPullRequestStatusCheckRollup(checks: checks)
  }

  nonisolated private static func check(
    name: String?,
    detailsUrl: String?,
    status: String?,
    allowFailure: Bool = false
  ) -> GithubPullRequestStatusCheck {
    let conclusion: String? =
      switch status {
      case "SUCCESS": "SUCCESS"
      case "FAILED": allowFailure ? "NEUTRAL" : "FAILURE"
      case "CANCELED": "CANCELLED"
      case "SKIPPED", "MANUAL": "SKIPPED"
      default: nil
      }
    return GithubPullRequestStatusCheck(
      name: name,
      detailsUrl: detailsUrl,
      status: conclusion == nil ? "IN_PROGRESS" : "COMPLETED",
      conclusion: conclusion
    )
  }
}
