import Foundation

nonisolated struct GithubPullRequest: Decodable, Equatable, Hashable {
  let number: Int
  let title: String
  let state: String
  let additions: Int
  let deletions: Int
  let isDraft: Bool
  let reviewDecision: String?
  var mergeable: String?
  var mergeStateStatus: String?
  let updatedAt: Date?
  let url: String
  let headRefName: String?
  let baseRefName: String?
  let commitsCount: Int?
  let authorLogin: String?
  let statusCheckRollup: GithubPullRequestStatusCheckRollup?
  // `var` (rather than `let`) keeps it decodable and gives the memberwise init an
  // implicit `nil` default, so existing construction sites (tests, caches) compile
  // unchanged; only the GraphQL decode path populates it.
  var mergeQueueEntry: GithubMergeQueueEntry?
  /// The commit at the head of the pull request. `var` for the same reason as `mergeQueueEntry`.
  var headRefOid: String?
}

extension GithubPullRequest {
  /// GitLab writes `!12` for a merge request, because `#12` is an issue there.
  nonisolated var reference: String { isMergeRequest ? "!\(number)" : "#\(number)" }

  nonisolated var isMergeRequest: Bool { url.contains("/-/merge_requests/") }

  nonisolated var codeHostName: String {
    CodeHost.from(host: URL(string: url)?.host).displayName
  }
}
