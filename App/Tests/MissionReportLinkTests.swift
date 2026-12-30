import ConcurrencyExtras
import Dependencies
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import Sharing
import Testing

@testable import Prowl

@MainActor
struct MissionReportLinkTests {
  private let head = String(repeating: "a", count: 40)
  private let remote = GithubRemoteInfo(host: "github.com", owner: "org", repo: "app")

  @Test func onlyOneCompleteOpenRequestCanMatch() throws {
    for platform in [MissionPullRequest.Platform.github, .gitlab] {
      let number = platform == .github ? "12" : "\"12\""
      let state = platform == .github ? "OPEN" : "opened"
      let path = platform == .github ? "pull" : "-/merge_requests"
      let node = """
        {"number":\(number),"state":"\(state)","url":"https://github.com/org/app/\(path)/12",
         "branch":"work","head":"\(head)","source":{"path":"org/app"}}
        """
      let page = """
        {"data":{"target":{"path":"org/app","requests":{"nodes":[\(node)],"pageInfo":{"hasNextPage":false}}}}}
        """
      func match(_ output: String, forks: [GithubRemoteInfo] = []) -> MissionPullRequest? {
        try? MissionPullRequest.match(
          output, platform: platform, target: remote, sources: [remote] + forks,
          version: (branch: "work", head: head))
      }
      #expect(match(page)?.number == 12)
      let forkPage = page.replacingOccurrences(
        of: #""source":{"path":"org/app"}"#, with: #""source":{"path":"fork/app"}"#)
      let fork = GithubRemoteInfo(host: remote.host, owner: "fork", repo: "app")
      let otherHost = GithubRemoteInfo(host: "example.com", owner: "fork", repo: "app")
      #expect(match(forkPage) == nil)
      #expect(match(forkPage, forks: [otherHost]) == nil)
      let linked = try #require(match(forkPage, forks: [fork]))
      #expect(linked.target == "org/app" && linked.source == "fork/app")
      for (original, replacement) in [
        ("false", "true"), (node, node + "," + node), (head, "abc"), ("work", "other"),
        (state, "CLOSED"), ("\"data\":", "\"errors\":[{}],\"data\":"),
        ("\"source\":", "\"unknown\":"), ("https://github.com", "https://example.com"),
      ] {
        #expect(match(page.replacingOccurrences(of: original, with: replacement)) == nil)
      }
    }
  }

  @Test func onlyThePendingVersionCanAcquireALinkAndItSurvivesRestart() async throws {
    let team = try MissionTeamFixture()
    team.currentFacts = .init(head: head, changedFiles: 0)
    let id = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: id)
    var signals = [String]()
    team.store.reportSubmitted = { signals.append($0) }
    let first = try await team.report("First", from: lead)
    _ = try await team.report("First", from: lead)
    #expect(signals == [id])
    let old = try #require(try team.store.unlinkedReport(in: id))
    try await team.decide(.return, first.task, assignment: 1, submission: 1, from: team.person)
    let next = try await team.report("Second", from: lead)
    let current = try #require(try team.store.unlinkedReport(in: id))
    #expect(current.assignment == 2 && current.submission == 2)
    let request = MissionPullRequest(
      platform: .github, host: remote.host, target: "org/app",
      source: "org/app", branch: "one", head: head, number: 12,
      url: "https://github.com/org/app/pull/12")
    try team.store.bind(request, to: old)
    #expect(try team.store.unlinkedReport(in: id) == current)
    try team.store.bind(request, to: current)
    #expect(try team.store.unlinkedReport(in: id) == nil)
    #expect(try team.store.currentBrief(of: id)?.binding?.task?.decision == nil)
    #expect(next.submission == 2)
    try team.restart()
    #expect(try team.store.mission(id: id)?.reportLink?.request == request)
  }

  @Test func onlyFailedDeliveryChecksExplainMissingEvidence() async throws {
    let team = try MissionTeamFixture()
    let id = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: id)
    let first = try await team.report("No version", from: lead)
    let mission = try #require(try team.store.mission(id: id))
    let missing = MissionMergeReason.missing.text(afterMerge: false, gitlab: false)
    #expect(try team.store.mergeCloseReason(for: mission) == missing)
    try await team.decide(.return, first.task, assignment: 1, submission: 1, from: team.person)
    team.currentFacts = .init(head: head, changedFiles: 1)
    _ = try await team.report("Dirty", from: lead)
    let dirty = MissionMergeReason.dirtyAtDelivery.text(afterMerge: false, gitlab: false)
    #expect(try team.store.mergeCloseReason(for: mission) == dirty)
    #expect(dirty != missing)
    try team.restart()
    #expect(try team.store.mergeCloseReason(for: mission) == dirty)
    // A submission from an older app has facts but no record of a failed delivery check.
    try team.store.database.run(
      "UPDATE dispatches SET binding = json_remove(binding, '$.task.submissions[1].reportIssue') WHERE id = ?",
      [first.task])
    #expect(try team.store.mergeCloseReason(for: mission) == nil)
  }

  @Test(.dependencies) func turningOffPullRequestFetchingHidesDeliveryAndLookupFailures() async throws {
    let storage = SettingsTestStorage()
    try await withDependencies {
      $0.settingsFileStorage = storage.storage
    } operation: {
      let team = try MissionTeamFixture()
      let tree = team.worktrees[0]
      @Shared(.repositorySettings(tree.repositoryLocation)) var settings
      let links = MissionReportLinks(store: team.store, enabled: true, client: .testValue) { _ in tree }
      team.store.showsMergeReason = links.showsReason
      let id = try await team.start(from: team.person).mission.id
      let mission = try #require(try team.store.mission(id: id))
      let lead = try team.pane(of: "lead", in: id)
      let first = try await team.report("Unknown", from: lead)
      #expect(try team.store.mergeCloseReason(for: mission) != nil)
      $settings.withLock { $0.fetchPullRequestState = false }
      #expect(try team.store.mergeCloseReason(for: mission) == nil)
      try await team.decide(.return, first.task, assignment: 1, submission: 1, from: team.person)
      team.currentFacts = .init(head: head, changedFiles: 0)
      _ = try await team.report("Clean", from: lead)
      let report = try #require(try team.store.pendingReport(in: id))
      $settings.withLock { $0.fetchPullRequestState = true }
      try team.store.showMergeReason("Offline", for: report)
      #expect(try team.store.mergeCloseReason(for: mission) == "Offline")
      $settings.withLock { $0.fetchPullRequestState = false }
      #expect(try team.store.mergeCloseReason(for: mission) == nil)
    }
  }

  @Test func aFolderDoesNotNeedMergeEvidence() async throws {
    let team = try MissionTeamFixture()
    team.samplesGit = false
    let id = try await team.start(from: team.person).mission.id
    _ = try await team.report("Done", from: team.pane(of: "lead", in: id))
    let status = try await team.run(.status(id: id), from: team.person).get(MissionStatusPayload.self)
    let summary = try #require(status.missions.first?.summary)
    #expect(summary.mergeCloseReason == nil)
  }

  @Test func unreliableEvidenceCannotBeRecoveredFromALaterCheckout() async throws {
    for facts in [
      TaskFacts(), .init(head: head, changedFiles: 1), .init(head: "abc", changedFiles: 0),
    ] {
      let team = try MissionTeamFixture()
      team.currentFacts = facts
      let id = try await team.start(from: team.person).mission.id
      _ = try await team.report("Done", from: team.pane(of: "lead", in: id))
      #expect(try team.store.unlinkedReport(in: id) == nil)
    }
  }

  @Test func aForcedReportWithAnOpenTaskCarriesNoEvidence() async throws {
    let team = try MissionTeamFixture()
    team.currentFacts = .init(head: head, changedFiles: 0)
    let id = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: id)
    _ = try await team.assignTask("dev", "Write it", from: lead)
    let input = MissionReportInput(kind: .result, outcome: .succeeded, summary: "Done", force: true)
    let result = try await team.run(.report(input), from: lead).get(MissionReportPayload.self)
    #expect(result.openWork?.isEmpty == false)
    let mission = try #require(try team.store.mission(id: id))
    #expect(try team.store.mergeCloseReason(for: mission) == nil)
    #expect(try team.store.unlinkedReport(in: id) == nil)
  }

  @Test(arguments: [false, true])
  func aDirectResultChecksForLossAtTheFirstDeadline(agentExit: Bool) async throws {
    let team = try MissionTeamFixture()
    let id = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: id)
    var checks: [Bool?] = []
    team.duringSample = { [unowned team] canExtend in
      checks.append(await canExtend?())
      if agentExit { team.endAgent(in: lead) } else { team.close(lead) }
      checks.append(await canExtend?())
    }
    _ = try await team.report("Done", from: lead)
    #expect(checks == [true, false])
  }

  @Test func aFailedReportKeepsTheStandardDeadline() async throws {
    let team = try MissionTeamFixture()
    let id = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: id)
    team.duringSample = { #expect($0 == nil) }
    let input = MissionReportInput(kind: .result, outcome: .failed, summary: "Failed")
    _ = try await team.run(.report(input), from: lead).get(MissionReportPayload.self)
  }

  @Test func anAgentParentRetainsTheDecision() async throws {
    let team = try MissionTeamFixture()
    team.currentFacts = .init(head: head, changedFiles: 0)
    team.duringSample = { #expect($0 == nil) }
    let mission = try await team.start(from: team.openAgent("root")).mission
    _ = try await team.report("Done", from: team.pane(of: "lead", in: mission.id))
    #expect(try team.store.unlinkedReport(in: mission.id) == nil)
  }

  @Test func aLaterRefreshCanLinkAReportButCannotChangeADecision() async throws {
    let team = try MissionTeamFixture()
    let head = self.head
    team.currentFacts = .init(head: head, changedFiles: 0)
    let id = try await team.start(from: team.person).mission.id
    let first = try await team.report("Done", from: team.pane(of: "lead", in: id))
    let report = try #require(try team.store.unlinkedReport(in: id))
    let status = LockIsolated("# branch.oid \(head)\n# branch.head one\n")
    let remotes = LockIsolated(
      "origin\tgit@github.com:org/app.git (fetch)\norigin\tgit@github.com:org/app.git (push)\n")
    let shell = ShellClient(
      run: { _, arguments, _ in
        let output = arguments.contains("remote") ? remotes.value : status.value
        return ShellOutput(stdout: output, stderr: "", exitCode: 0)
      },
      runLoginImpl: { _, _, _, _ in ShellOutput(stdout: "", stderr: "", exitCode: 0) })
    let git = GitClient(shell: shell, resolveGit: { _ in .testExecutable })
    var client = GithubCLIClient.testValue
    let available = LockIsolated(false)
    let queries = LockIsolated(0)
    client.reportQuery = { host, query, _ in
      #expect(host == "github.com")
      #expect(query.contains("headRefOid") && query.contains("hasNextPage"))
      queries.withValue { $0 += 1 }
      let target = query.contains("other") ? "other" : "org"
      let node = """
        {"number":12,"state":"OPEN","url":"https://github.com/\(target)/app/pull/12",
         "branch":"one","head":"\(head)","source":{"path":"org/app"}}
        """
      return """
        {"data":{"target":{"path":"\(target)/app","requests":{"nodes":[\(available.value ? node : "")],
        "pageInfo":{"hasNextPage":false}}}}}
        """
    }
    var now = ContinuousClock.now
    let links = MissionReportLinks(
      store: team.store, enabled: true, client: client, git: git, now: { now }, worktree: { _ in team.worktrees[0] })
    try await links.check(report)
    #expect(queries.value == 1)
    #expect(try team.store.mission(id: id)?.reportLink == nil)
    now = now.advanced(by: .seconds(299))
    try await links.check(report)
    #expect(queries.value == 1)
    now = now.advanced(by: .seconds(1))
    try await links.check(report)
    #expect(queries.value == 2)
    try await links.check(report, forced: true)
    #expect(queries.value == 3)
    now = now.advanced(by: .seconds(300))
    available.setValue(true)
    let original = remotes.value
    remotes.setValue(original + "upstream\tgit@github.com:other/app.git (fetch)\n")
    try await links.check(report)
    #expect(try team.store.mission(id: id)?.reportLink == nil)
    for unknown in ["/tmp/app", "git@gitea.example.org:org/app.git"] {
      remotes.setValue(original + "other\t\(unknown) (fetch)\n")
      try await links.check(report)
      let pending = try await team.run(.status(id: id), from: team.person).get(MissionStatusPayload.self)
      #expect(pending.missions.first?.summary?.mergeCloseReason?.contains("remotes") == true)
    }
    remotes.setValue(original)
    let clean = status.value
    for changed in [
      clean + "? new.txt\n", clean.replacingOccurrences(of: "one", with: "two"),
      clean.replacingOccurrences(of: head, with: String(repeating: "b", count: 40)),
    ] {
      status.setValue(changed)
      try await links.check(report)
      #expect(try team.store.mission(id: id)?.reportLink == nil)
    }
    status.setValue(clean)
    try await links.check(report)
    #expect(try team.store.mission(id: id)?.reportLink?.request.number == 12)
    try await team.decide(.accept, first.task, assignment: 1, submission: 1, from: team.person)
    try await links.check(report)
    #expect(try team.store.mission(id: id)?.state == .completed)
    let decided = try await team.run(.status(id: id), from: team.person).get(MissionStatusPayload.self)
    #expect(decided.missions.first?.summary?.mergeCloseReason == nil)
  }

  @Test func refreshingAnInvalidatedReportDoesNotEndTheTypingBatch() async throws {
    let team = try MissionTeamFixture()
    team.currentFacts = .init(head: head, changedFiles: 0)
    let id = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: id)
    _ = try await team.report("Done", from: lead)
    #expect(try team.store.unlinkedReport(in: id) != nil)
    let links = MissionReportLinks(store: team.store, enabled: true, client: .testValue) { _ in nil
    }
    var commits = 0
    team.store.database.didCommit.append { commits += 1 }
    for _ in 0..<5 {
      team.queue.personEdited(lead)
      links.refresh([team.worktrees[0].id])
    }
    #expect(commits == 1)
    #expect(try team.store.unlinkedReport(in: id) == nil)
  }

  @Test func aHumanEditWhileLookingUpTheRequestPreventsBinding() async throws {
    let team = try MissionTeamFixture()
    team.currentFacts = .init(head: head, changedFiles: 0)
    let id = try await team.start(from: team.person).mission.id
    _ = try await team.report("Done", from: team.pane(of: "lead", in: id))
    let report = try #require(try team.store.unlinkedReport(in: id))
    try team.store.recordMissionActivity(in: id, person: true)
    let request = MissionPullRequest(
      platform: .github, host: remote.host, target: "org/app", source: "org/app",
      branch: "one", head: head, number: 12, url: "https://github.com/org/app/pull/12")
    try team.store.bind(request, to: report)
    #expect(try team.store.mission(id: id)?.reportLink == nil)
  }
}
