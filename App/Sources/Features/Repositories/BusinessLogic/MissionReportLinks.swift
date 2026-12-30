import ComposableArchitecture
import Foundation

/// A report can precede its PR. Reuse the existing refresh cadence rather than starting another timer.
@MainActor
final class MissionReportLinks {
  private weak var store: CoordinationStore?
  private let worktree: (Worktree.ID) -> Worktree?
  private var checking = Set<String>()
  private var queued = Set<String>()
  private let enabled: Bool
  private let client: GithubCLIClient
  private let git: GitClient

  init(
    store: CoordinationStore?, enabled: Bool = FeatureFlags.liveValue.missions,
    client: GithubCLIClient = .liveValue, git: GitClient = .local,
    worktree: @escaping (Worktree.ID) -> Worktree?
  ) {
    self.store = store
    self.enabled = enabled
    self.client = client
    self.git = git
    self.worktree = worktree
  }

  func refresh(_ ids: [Worktree.ID]) {
    guard enabled, let store, !ids.isEmpty, let missions = try? store.openMissions() else { return }
    let refreshed = Set(ids.map { PathPolicy.trimmingTrailingSlashes($0) })
    for mission in missions where refreshed.contains(mission.worktree.id) {
      submitted(mission.id)
    }
  }

  func submitted(_ id: String) {
    guard enabled, let report = try? store?.unlinkedReport(in: id) else { return }
    guard checking.insert(id).inserted else {
      queued.insert(id)
      return
    }
    Task {
      defer {
        checking.remove(id)
        if queued.remove(id) != nil { submitted(id) }
      }
      try? await check(report)
    }
  }

  private func checkout(_ report: MissionReportEvidence) -> Worktree? {
    guard let tree = worktree(report.worktree.id) ?? worktree(report.worktree.path),
      tree.isGitCheckout, tree.location.localURL != nil,
      let current = try? CoordinationStore.currentWorktree(tree),
      report.worktree.isSame(as: current) == true
    else { return nil }
    return tree
  }

  func check(_ report: MissionReportEvidence) async throws {
    guard let tree = checkout(report), let url = tree.location.localURL,
      try store?.unlinkedReport(in: report.mission) == report
    else { return }
    @Shared(.repositorySettings(tree.repositoryLocation)) var settings
    guard settings.fetchesPullRequestState else { return }
    let account = settings.githubAccountOverride
    _ = await client.loadGitlabHosts()
    let remotes = try await git.reportRemotes(at: url)
    var found: MissionPullRequest?
    for remote in remotes {
      let platform: MissionPullRequest.Platform =
        GitlabHosts.contains(remote.host) ? .gitlab : .github
      let query = MissionPullRequest.query(remote, branch: report.branch, platform: platform)
      let output = try await client.reportQuery(remote.host, query, account)
      if let request = try MissionPullRequest.match(
        output, platform: platform, target: remote, sources: remotes,
        version: (branch: report.branch, head: report.head))
      {
        guard found == nil else { return }
        found = request
      }
    }
    guard let found, try await git.reportRemotes(at: url) == remotes else { return }
    let status = try await git.taskStatus(at: url)
    guard status.head == report.head, status.branch == report.branch, status.changedFiles == 0,
      settings.fetchesPullRequestState, settings.githubAccountOverride == account,
      checkout(report) != nil
    else { return }
    try store?.bind(found, to: report)
  }
}
