import ComposableArchitecture
import Foundation

/// A report can precede its PR. Reuse the existing refresh cadence rather than starting another timer.
@MainActor
final class MissionReportLinks {
  private struct Refresh {
    var forced = false
    var merged: GithubPullRequest?
  }

  private weak var store: CoordinationStore?
  private let worktree: (Worktree.ID) -> Worktree?
  private var checking = Set<String>()
  private var queued: [String: Refresh] = [:]
  private let enabled: Bool
  private let client: GithubCLIClient
  private let git: GitClient
  private let now: () -> ContinuousClock.Instant
  private var empty: [String: (report: MissionReportEvidence, until: ContinuousClock.Instant)] = [:]

  init(
    store: CoordinationStore?, enabled: Bool = FeatureFlags.liveValue.missions,
    client: GithubCLIClient = .liveValue, git: GitClient = .local,
    now: @escaping () -> ContinuousClock.Instant = { .now },
    worktree: @escaping (Worktree.ID) -> Worktree?
  ) {
    self.store = store
    self.enabled = enabled
    self.client = client
    self.git = git
    self.now = now
    self.worktree = worktree
  }

  func refresh(
    _ ids: [Worktree.ID], forced: Set<Worktree.ID> = [], requests: [String: GithubPullRequest] = [:]
  ) {
    guard enabled, let store, !ids.isEmpty, let missions = try? store.openMissions() else { return }
    let refreshed = Set(ids.map { PathPolicy.trimmingTrailingSlashes($0) })
    let forcedIDs = Set(forced.map { PathPolicy.trimmingTrailingSlashes($0) })
    let open = Set(missions.map(\.id))
    empty = empty.filter { open.contains($0.key) }
    store.mergeReasons = store.mergeReasons.filter { open.contains($0.key) }
    for mission in missions where refreshed.contains(mission.worktree.id) {
      guard let report = try? store.pendingReport(in: mission.id) else { continue }
      let row = requests[report.branch]
      let merged = row?.state.uppercased() == "MERGED" ? row : nil
      enqueue(report, refresh: Refresh(forced: forcedIDs.contains(mission.worktree.id), merged: merged))
    }
  }

  /// Turning off PR fetching can stop refreshes, so a cached notice alone cannot drive the summary.
  func showsReason(for saved: MissionWorktree) -> Bool {
    guard enabled, let tree = worktree(saved.id) ?? worktree(saved.path),
      tree.isGitCheckout, tree.location.localURL != nil
    else { return false }
    @Shared(.repositorySettings(tree.repositoryLocation)) var settings
    return settings.fetchesPullRequestState
  }

  func submitted(_ id: String) {
    guard enabled, let report = try? store?.pendingReport(in: id) else { return }
    enqueue(report, refresh: Refresh(forced: true))
  }

  private func enqueue(_ report: MissionReportEvidence, refresh: Refresh) {
    let id = report.mission
    guard checking.insert(id).inserted else {
      var pending = queued[id] ?? Refresh()
      pending.forced = pending.forced || refresh.forced
      pending.merged = refresh.merged ?? pending.merged
      queued[id] = pending
      return
    }
    Task {
      defer {
        checking.remove(id)
        if let pending = queued.removeValue(forKey: id), let current = try? store?.pendingReport(in: id) {
          enqueue(current, refresh: current == report ? pending : Refresh(forced: true))
        }
      }
      try? await check(report, forced: refresh.forced, merged: refresh.merged)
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

  private func find(
    _ report: MissionReportEvidence, remotes: [GithubRemoteInfo], account: GithubAccountOverride?
  ) async throws -> MissionPullRequest? {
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
        guard found == nil else { throw MissionMergeReason.ambiguous }
        found = request
      }
    }
    return found
  }

  private func status(
    of link: MissionReportLink, remotes: [GithubRemoteInfo], account: GithubAccountOverride?
  ) async throws -> MissionPullRequest.Status {
    let request = link.request
    guard request.head == link.report.head, request.branch == link.report.branch,
      let target = remotes.first(where: { request.matches($0, path: request.target) }),
      GitlabHosts.contains(target.host) == (request.platform == .gitlab),
      remotes.contains(where: { request.matches($0, path: request.source) })
    else { throw MissionMergeReason.remotes }
    let output = try await client.reportQuery(target.host, request.detailQuery(target), account)
    return try request.status(in: output)
  }

  private struct Display {
    var gitlab: Bool
    var sawMerge: Bool
  }

  func check(_ report: MissionReportEvidence, forced: Bool = false, merged: GithubPullRequest? = nil) async throws {
    let id = report.mission
    guard let store, try store.pendingReport(in: id) == report else { return }
    let saved = try store.mission(id: id)?.reportLink
    let link = saved?.report == report ? saved : nil
    var display = Display(
      gitlab: link.map { $0.request.platform == .gitlab } ?? (merged?.isMergeRequest == true),
      sawMerge: merged != nil && (link == nil || link?.request.url == merged?.url))
    func show(_ reason: MissionMergeReason?) throws {
      try store.showMergeReason(reason?.text(afterMerge: display.sawMerge, gitlab: display.gitlab), for: report)
    }
    guard let tree = checkout(report) else { return try show(.checkout) }
    @Shared(.repositorySettings(tree.repositoryLocation)) var settings
    guard settings.fetchesPullRequestState else { return try show(nil) }
    do {
      try checkInput(for: report, in: store)
      if link == nil, !forced, let last = empty[id], last.report == report, now() < last.until {
        if display.sawMerge { try show(.unverified) }
        return
      }
      empty[id] = nil
      try await verify(report, link: link, tree: tree, store: store, display: &display)
      try show(nil)
    } catch let reason as MissionMergeReason {
      try show(reason)
    } catch MissionPullRequest.Failure.unconfirmed {
      try show(.ambiguous)
    } catch {
      try show(.unavailable)
    }
  }

  private func checkInput(for report: MissionReportEvidence, in store: CoordinationStore) throws {
    // Pending writes can belong to any pane. Only this report’s input version can show an edit.
    guard store.pendingActivity.isEmpty, let activity = try store.storedActivity(of: report.mission) else {
      throw MissionMergeReason.unavailable
    }
    guard activity.humanInput == report.humanInput else { throw MissionMergeReason.human }
  }

  private func verify(
    _ report: MissionReportEvidence, link: MissionReportLink?, tree: Worktree, store: CoordinationStore,
    display: inout Display
  ) async throws {
    let id = report.mission
    guard let url = tree.location.localURL else { throw MissionMergeReason.checkout }
    @Shared(.repositorySettings(tree.repositoryLocation)) var settings
    let account = settings.githubAccountOverride
    let activity = try link.flatMap { _ in try store.missionActivityVersion(of: id) }
    _ = await client.loadGitlabHosts()
    let remotes = try await git.reportRemotes(at: url)
    guard let first = remotes.first else { throw MissionMergeReason.remotes }
    let request: MissionPullRequest
    if let link {
      request = link.request
      switch try await status(of: link, remotes: remotes, account: account) {
      case .open: return
      case .closed: throw MissionMergeReason.closed
      case .changed(let afterMerge):
        display.sawMerge = afterMerge
        throw MissionMergeReason.revision
      case .merged: display.sawMerge = true
      }
    } else {
      display.gitlab = GitlabHosts.contains(first.host)
      guard let candidate = try await find(report, remotes: remotes, account: account) else {
        guard try store.pendingReport(in: id) == report else { return }
        empty[id] = (report, now().advanced(by: PullRequestRefreshCadence.noPullRequestInterval))
        if display.sawMerge { throw MissionMergeReason.unverified }
        return
      }
      request = candidate
    }
    try await validate(report, url: url, remotes: remotes)
    guard settings.fetchesPullRequestState, settings.githubAccountOverride == account,
      try store.pendingReport(in: id) == report
    else { return }
    try checkInput(for: report, in: store)
    if let link {
      guard let activity else { throw MissionMergeReason.busy }
      try mergedResult(link, activity)
    } else {
      try store.bind(request, to: report)
    }
  }

  private func validate(_ report: MissionReportEvidence, url: URL, remotes: [GithubRemoteInfo]) async throws {
    guard try await git.reportRemotes(at: url) == remotes else { throw MissionMergeReason.remotes }
    let status = try await git.taskStatus(at: url)
    guard status.head == report.head, status.branch == report.branch else { throw MissionMergeReason.revision }
    guard status.changedFiles == 0, checkout(report) != nil else { throw MissionMergeReason.checkout }
  }

  var mergedResult: (MissionReportLink, UUID) throws -> Void = { _, _ in }
}
