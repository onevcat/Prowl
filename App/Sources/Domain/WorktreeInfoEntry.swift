import Foundation

struct WorktreeInfoEntry: Equatable, Hashable {
  var addedLines: Int?
  var removedLines: Int?
  var pullRequest: GithubPullRequest?
  var skippedUntrackedFileCount: Int
  /// The GitLab host that gave no answer about this branch the last time. `pullRequest` can be old then.
  var uncheckedGitlabHost: String?

  init(
    addedLines: Int? = nil,
    removedLines: Int? = nil,
    pullRequest: GithubPullRequest? = nil,
    skippedUntrackedFileCount: Int = 0,
    uncheckedGitlabHost: String? = nil
  ) {
    self.addedLines = addedLines
    self.removedLines = removedLines
    self.pullRequest = pullRequest
    self.skippedUntrackedFileCount = skippedUntrackedFileCount
    self.uncheckedGitlabHost = uncheckedGitlabHost
  }

  var isEmpty: Bool {
    addedLines == nil && removedLines == nil && pullRequest == nil && skippedUntrackedFileCount == 0
      && uncheckedGitlabHost == nil
  }
}
