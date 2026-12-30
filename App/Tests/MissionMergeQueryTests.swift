import ConcurrencyExtras
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct MissionMergeQueryTests {
  @Test(arguments: [MissionPullRequest.Platform.github, .gitlab])
  func theOriginalRequestMustMergeTheReportedHead(_ platform: MissionPullRequest.Platform) throws {
    let host = platform == .github ? "github.com" : "gitlab.com"
    let project = GithubRemoteInfo(host: host, owner: "org", repo: "app")
    let head = String(repeating: "a", count: 40)
    let route = platform == .github ? "pull" : "-/merge_requests"
    let link = MissionPullRequest(
      platform: platform, host: host, target: "org/app", source: "fork/app", branch: "work",
      head: head, number: 72, url: "https://\(host)/org/app/\(route)/72")
    let query = link.detailQuery(project)
    #expect(query.contains(platform == .github ? "headRefOid" : "diffHeadSha"))
    #expect(query.contains(platform == .github ? "pullRequest(number: 72)" : #"mergeRequest(iid: "72")"#))
    let state = platform == .github ? "MERGED" : "merged"
    let number = platform == .github ? "72" : #""72""#
    let detail = """
      {"data":{"target":{"path":"org/app","request":{"number":\(number),"state":"\(state)",
        "url":"\(link.url)","branch":"work","head":"\(head)","mergeCommit":"squash",
        "source":{"path":"fork/app"}}}}}
      """
    #expect(try link.status(in: detail) == .merged)
    let opened = platform == .github ? "OPEN" : "opened"
    #expect(try link.status(in: detail.replacingOccurrences(of: state, with: opened)) == .open)
    #expect(try link.status(in: detail.replacingOccurrences(of: state, with: "closed")) == .closed)
    #expect(try link.status(in: detail.replacingOccurrences(of: head, with: "another")) == .changed(afterMerge: true))
    for (from, replacement) in [
      ("fork/app", "other/app"), ("org/app", "other/app"), ("72", "73"),
      ("head", "missing"), (#""data":"#, #""errors":[{}],"data":"#),
    ] {
      #expect(throws: (any Error).self) {
        try link.status(in: detail.replacingOccurrences(of: from, with: replacement))
      }
    }
  }

  @Test func pendingActivityIsNotEvidenceOfHumanInput() async throws {
    let team = try MissionTeamFixture()
    let head = String(repeating: "a", count: 40)
    team.currentFacts = .init(head: head, changedFiles: 0)
    let id = try await team.start(from: team.person).mission.id
    _ = try await team.report("Done", from: team.pane(of: "lead", in: id))
    let report = try #require(try team.store.unlinkedReport(in: id))
    let mission = try #require(try team.store.mission(id: id))
    let pending = "mission-activity:\(UUID()):false"
    let requests = LockIsolated(0)
    let git = GitClient(
      shell: ShellClient(
        run: { _, arguments, _ in
          let remote = "origin\tgit@github.com:org/app.git (fetch)\n"
          let status = "# branch.oid \(head)\n# branch.head one\n"
          return ShellOutput(stdout: arguments.contains("remote") ? remote : status, stderr: "", exitCode: 0)
        },
        runLoginImpl: { _, _, _, _ in ShellOutput(stdout: "", stderr: "", exitCode: 0) }),
      resolveGit: { _ in .testExecutable })
    var client = GithubCLIClient.testValue
    client.reportQuery = { _, _, _ in
      requests.withValue { $0 += 1 }
      await MainActor.run { _ = team.store.pendingActivity.insert(pending) }
      return """
        {"data":{"target":{"path":"org/app","requests":{"pageInfo":{"hasNextPage":false},"nodes":[
          {"number":1,"state":"OPEN","url":"https://github.com/org/app/pull/1",
           "branch":"one","head":"\(head)","source":{"path":"org/app"}}]}}}}
        """
    }
    let links = MissionReportLinks(store: team.store, enabled: true, client: client, git: git) { _ in team.worktrees[0]
    }
    let unavailable = MissionMergeReason.unavailable.text(afterMerge: false, gitlab: false)
    team.store.pendingActivity.insert(pending)
    try await links.check(report)
    #expect(requests.value == 0)
    #expect(try team.store.mergeCloseReason(for: mission) == unavailable)
    team.store.pendingActivity.remove(pending)
    try team.store.showMergeReason(nil, for: report)
    try await links.check(report)
    #expect(requests.value == 1)
    #expect(try team.store.mergeCloseReason(for: mission) == unavailable)
    #expect(try team.store.mission(id: id)?.reportLink == nil)
    team.store.pendingActivity.remove(pending)
    try team.store.recordMissionActivity(in: id, person: true)
    try await links.check(report)
    let human = MissionMergeReason.human.text(afterMerge: false, gitlab: false)
    #expect(try team.store.mergeCloseReason(for: mission) == human)
    #expect(requests.value == 1)
  }

  @Test(arguments: [false, true])
  func aNewSubmissionDoesNotInheritAnEmptySearch(gitlab: Bool) async throws {
    let host = gitlab ? "gitlab.com" : "github.com"
    let path = gitlab ? "-/merge_requests" : "pull"
    let merged = GithubPullRequest(
      number: 8, title: "Work", state: "MERGED", additions: 1, deletions: 0, isDraft: false,
      reviewDecision: nil, mergeable: nil, mergeStateStatus: nil, updatedAt: nil,
      url: "https://\(host)/org/app/\(path)/8", headRefName: "one", baseRefName: "main",
      commitsCount: 1, authorLogin: nil, statusCheckRollup: nil)
    try await GitlabHosts.$current.withValue(GitlabHosts([.init(host: "gitlab.com")])) {
      let team = try MissionTeamFixture()
      team.currentFacts = .init(head: String(repeating: "a", count: 40), changedFiles: 0)
      let id = try await team.start(from: team.person).mission.id
      let lead = try team.pane(of: "lead", in: id)
      let first = try await team.report("One", from: lead)
      let report = try #require(try team.store.unlinkedReport(in: id))
      let requests = LockIsolated(0)
      let shell = ShellClient(
        run: { _, _, _ in
          ShellOutput(stdout: "origin\tgit@\(host):org/app.git (fetch)\n", stderr: "", exitCode: 0)
        },
        runLoginImpl: { _, _, _, _ in ShellOutput(stdout: "", stderr: "", exitCode: 0) })
      let git = GitClient(shell: shell, resolveGit: { _ in .testExecutable })
      var client = GithubCLIClient.testValue
      client.reportQuery = { _, query, _ in
        #expect(query.contains(gitlab ? "mergeRequests(" : "pullRequests("))
        requests.withValue { $0 += 1 }
        return """
          {"data":{"target":{"path":"org/app","requests":{"nodes":[],"pageInfo":{"hasNextPage":false}}}}}
          """
      }
      let links = MissionReportLinks(store: team.store, enabled: true, client: client, git: git) {
        _ in team.worktrees[0]
      }
      let mission = try #require(try team.store.mission(id: id))
      try await links.check(report)
      #expect(try team.store.mergeCloseReason(for: mission) == nil)
      try await links.check(report, merged: merged)
      #expect(requests.value == 1)
      let message = try #require(try team.store.mergeCloseReason(for: mission))
      #expect(message.contains(gitlab ? "open merge request" : "open pull request"))
      #expect(try team.store.mission(id: id)?.reportLink == nil)
      // Local directory URLs can retain a trailing slash that the stored Mission ID omits.
      let directory = mission.worktree.id + "/"
      links.refresh([directory], forced: [directory])
      for _ in 0..<1_000 where team.store.mergeReasons[id] != nil { await Task.yield() }
      try #require(requests.value == 2)
      #expect(try team.store.mergeCloseReason(for: mission) == nil)
      try await team.decide(.return, first.task, assignment: 1, submission: 1, from: team.person)
      _ = try await team.report("Two", from: lead)
      let second = try #require(try team.store.unlinkedReport(in: id))
      try await links.check(second)
      #expect(requests.value == 3)
      try team.store.showMergeReason("Late", for: report)
      #expect(try team.store.mergeCloseReason(for: mission) == nil)
    }
  }
}
