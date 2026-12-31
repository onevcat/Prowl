import ConcurrencyExtras
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct MissionMergeCloseTests {
  private func linked() async throws -> (MissionTeamFixture, MissionReportLink) {
    let team = try MissionTeamFixture()
    let head = String(repeating: "a", count: 40)
    team.currentFacts = .init(head: head, changedFiles: 0)
    let id = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: id)
    _ = try await team.report("Done", from: lead)
    let report = try #require(try team.store.unlinkedReport(in: id))
    let request = MissionPullRequest(
      platform: .github, host: "github.com", target: "org/app", source: "org/app",
      branch: report.branch, head: head, number: 72, url: "https://github.com/org/app/pull/72")
    try team.store.bind(request, to: report)
    return (team, .init(report: report, request: request))
  }

  @Test(arguments: [false, true])
  func theDecisionAndCloseAreOneEventEach(restart: Bool) async throws {
    let (team, link) = try await linked()
    let lead = try team.pane(of: "lead", in: link.report.mission)
    let id = link.report.mission
    let merge = BlockedMerge(tree: link.report.worktree, number: 72, url: link.request.url, head: link.report.head)
    try team.store.rememberBlockedMerge(merge)
    if restart { try team.restart() }
    var released: [ReleasedMerge] = []
    team.store.reconsiderMerge = { [weak team] item in
      #expect(team?.ended == (restart ? [] : [lead]))
      released.append(item)
    }
    let closer = try #require(team.closer)
    let version = try #require(try team.store.missionActivityVersion(of: id))
    try closer.closeAfterMerge(link, activity: version)
    let row = try #require(try team.store.closedMissions().first)
    #expect(row.reason == MissionCloseReason(kind: "merged", reference: "PR #72", url: link.request.url))
    #expect(try team.store.missions(using: link.report.worktree.id).isEmpty)
    #expect(try team.store.dispatch(id: link.report.task)?.binding?.task?.decision == .merged)
    #expect(team.ended == (restart ? [] : [lead]))
    #expect(throws: (any Error).self) { try closer.closeAfterMerge(link, activity: version) }
    #expect(try team.store.database.run("SELECT count(*) FROM events WHERE kind = 'dispatch.merged'") == [["1"]])
    #expect(try team.store.closedMissions().count == 1)
    #expect(released.map(\.evidence) == [merge])
  }

  @Test(arguments: [false, true], [false, true])
  func aLiveLeadLeavesTheRosterBeforeTheMergeCheck(timer: Bool, survives: Bool) async throws {
    let (team, link) = try await linked()
    let id = link.report.mission
    let lead = try team.pane(of: "lead", in: id)
    try await team.decide(.accept, link.report.task, assignment: 1, submission: 1, from: team.person)
    let merge = BlockedMerge(tree: link.report.worktree, number: 72, url: link.request.url, head: link.report.head)
    try team.store.rememberBlockedMerge(merge)
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(), agentDispatchStore: AgentDispatchStore(coordination: team.store),
      skipsSurfaceCreationForTesting: true)
    let terminal = manager.state(for: team.worktrees[0])
    let events = manager.eventStream()
    var closer = try #require(team.closer)
    let close = closer.closePane
    closer.closePane = { pane in
      guard !survives else { return }
      close(pane)
      terminal.onAgentEntryRemoved?(pane)
    }
    if timer {
      let version = try #require(try team.store.missionActivityVersion(of: id))
      try closer.closeIfIdle(id, activity: version, reason: .init(kind: "inactive")) { true }
    } else {
      _ = try await closer.close(id, by: .person)
    }
    _ = manager.eventStream()
    var removed: [UUID] = []
    var checked: [BlockedMerge] = []
    for await event in events {
      switch event {
      case .agentEntryRemoved(let pane): removed.append(pane)
      case .reconsiderMerge(let release):
        #expect(removed == [lead])
        checked.append(release.evidence)
      default: break
      }
    }
    #expect(checked == (survives ? [] : [merge]))
    #expect(try team.store.mission(id: id)?.state == .closed)
  }

  @Test func reopeningDoesNotReplayTheOriginalMerge() async throws {
    let (team, link) = try await linked()
    let id = link.report.mission
    let closer = try #require(team.closer)
    let before = try #require(try team.store.missionActivityVersion(of: id))
    try closer.closeAfterMerge(link, activity: before)
    _ = try await team.run(.reopen(id: id), from: team.person).get(MissionReopenPayload.self)
    let after = try #require(try team.store.missionActivityVersion(of: id))
    #expect(try team.store.pendingReport(in: id) == nil)
    #expect(throws: (any Error).self) { try closer.closeAfterMerge(link, activity: after) }
    #expect(try team.store.mission(id: id)?.state == .running)
    #expect(try team.store.database.run("SELECT count(*) FROM events WHERE kind = 'dispatch.merged'") == [["1"]])
  }

  @Test func aChildMissionIsNotPartOfTheExemption() async throws {
    let (team, link) = try await linked()
    let id = link.report.mission
    let lead = try team.pane(of: "lead", in: id)
    let child = try await team.start(from: lead, place: .new(.init(repository: "repo"))).mission.id
    let closer = try #require(team.closer)
    let version = try #require(try team.store.missionActivityVersion(of: id))
    #expect(throws: MissionMergeReason.work) { try closer.closeAfterMerge(link, activity: version) }
    #expect(try team.store.pendingReport(in: id) == link.report)
    #expect(try team.store.mission(id: child)?.state == .running)
    #expect(team.ended.isEmpty)
  }

  @Test func aLateMergeCannotOverrideAReturnOrManualAcceptance() async throws {
    for action in [TaskInput.Action.return, .accept] {
      let (team, link) = try await linked()
      let id = link.report.mission
      let closer = try #require(team.closer)
      try team.store.showMergeReason("Check", for: link.report)
      try await team.decide(action, link.report.task, assignment: 1, submission: 1, from: team.person)
      let version = try #require(try team.store.missionActivityVersion(of: id))
      #expect(throws: (any Error).self) { try closer.closeAfterMerge(link, activity: version) }
      let mission = try #require(try team.store.mission(id: id))
      #expect(try team.store.mergeCloseReason(for: mission) == nil)
      #expect(mission.state != .closed)
      #expect(team.ended.isEmpty)
    }
  }

  @Test func noWaitForActivityAndNoOverrideOfPausedOrProtectedPanes() async throws {
    let (team, link) = try await linked()
    let lead = try team.pane(of: "lead", in: link.report.mission)
    let id = link.report.mission
    let closer = try #require(team.closer)
    func version() throws -> UUID { try #require(try team.store.missionActivityVersion(of: id)) }
    let original = try version()
    try team.store.recordMissionActivity(in: id)
    #expect(throws: MissionMergeReason.busy) { try closer.closeAfterMerge(link, activity: original) }
    team.store.worktreeRefusal = { _ in .worktreeBusy("archiving") }
    #expect(throws: MissionMergeReason.checkout) { try closer.closeAfterMerge(link, activity: version()) }
    team.store.worktreeRefusal = { _ in nil }
    team.working.insert(lead)
    #expect(throws: MissionMergeReason.busy) { try closer.closeAfterMerge(link, activity: version()) }
    team.working.remove(lead)
    for target in [nil, Optional(id)] {
      try team.store.setPaused(true, missionID: target)
      #expect(throws: MissionMergeReason.paused) { try closer.closeAfterMerge(link, activity: version()) }
      try team.store.setPaused(false, missionID: target)
    }
    for reason in [WorktreeProtectedPane.Reason.recentInput, .agentActive, .longRunningCommand] {
      team.protected[lead] = [reason]
      #expect(throws: MissionMergeReason.protectedPane) { try closer.closeAfterMerge(link, activity: version()) }
    }
    team.protected = [:]
    try team.store.recordMissionActivity(in: id, person: true)
    #expect(throws: (any Error).self) { try closer.closeAfterMerge(link, activity: version()) }
    #expect(try team.store.currentBrief(of: id)?.record.id == link.report.task)
    #expect(team.ended.isEmpty)
  }

  @Test func anUnconfirmedOrReplacedSessionCannotBeClosed() async throws {
    let (team, link) = try await linked()
    let id = link.report.mission
    let closer = try #require(team.closer)
    let version = try #require(try team.store.missionActivityVersion(of: id))
    for agent in [nil, "another"] {
      team.dispatches.liveAgentID = { _ in agent }
      #expect(throws: MissionMergeReason.busy) { try closer.closeAfterMerge(link, activity: version) }
    }
    #expect(team.ended.isEmpty)
    #expect(try team.store.pendingReport(in: id) == link.report)
  }

  @Test func aFailedCloseRollsBackTheDecisionAndKeepsThePane() async throws {
    let (team, link) = try await linked()
    let id = link.report.mission
    let closer = try #require(team.closer)
    let version = try #require(try team.store.missionActivityVersion(of: id))
    try team.store.database.run(
      """
      CREATE TEMP TRIGGER stop_close BEFORE UPDATE OF state ON missions
      WHEN NEW.state = 'closed' BEGIN SELECT RAISE(ABORT, 'test fault'); END
      """)
    #expect(throws: SQLiteFailure.self) { try closer.closeAfterMerge(link, activity: version) }
    #expect(try team.store.pendingReport(in: id) == link.report)
    #expect(try team.store.closedMissions().isEmpty)
    #expect(team.ended.isEmpty)
  }

  @Test func aPostponedTimerCannotCloseEvenIfTheActivityIsUnchanged() async throws {
    let (team, link) = try await linked()
    let lead = try team.pane(of: "lead", in: link.report.mission)
    let id = link.report.mission
    let closer = try #require(team.closer)
    try await team.decide(.accept, link.report.task, assignment: 1, submission: 1, from: team.person)
    let version = try #require(try team.store.missionActivityVersion(of: id))
    let reason = MissionCloseReason(kind: "inactive")
    let merge = BlockedMerge(tree: link.report.worktree, number: 72, url: link.request.url, head: link.report.head)
    try team.store.rememberBlockedMerge(merge)
    var released: [ReleasedMerge] = []
    team.store.reconsiderMerge = { released.append($0) }
    var checked = false
    #expect(throws: MissionMergeReason.busy) {
      try closer.closeIfIdle(id, activity: version, reason: reason) {
        checked = true
        return false
      }
    }
    #expect(checked)
    #expect(try team.store.closedMissions().isEmpty)
    #expect(team.ended.isEmpty)
    #expect(released.isEmpty)
    try closer.closeIfIdle(id, activity: version, reason: reason) { true }
    #expect(released.map(\.evidence) == [merge])
    #expect(try team.store.closedMissions().first?.reason == reason)
    #expect(team.ended == [lead])
  }

  @Test func anUnfinishedWorkflowBlocksTheCloseWithoutALiveSession() async throws {
    let (team, link) = try await linked()
    let id = link.report.mission
    let lead = try team.pane(of: "lead", in: id)
    let owner = try #require(team.agentID(lead))
    let run = UUID()
    try team.store.saveWorkflowRun(
      .init(
        id: run, name: "Pair", worktreeID: "wt", root: "/w",
        status: .init(state: "running", step: nil, dependent: nil, attention: nil), startedAt: .now, updatedAt: .now,
        finishedAt: nil, directory: "pair", sourcePaneID: lead, participants: [:], sessions: [:]))
    let launch = try #require(
      try team.store.reserve(
        MissionWorkflowPane(runID: run, role: "reviewer"), startedBy: .init(surfaceID: lead, agentID: owner)))
    let closer = try #require(team.closer)
    func version() throws -> UUID { try #require(try team.store.missionActivityVersion(of: id)) }
    #expect(throws: MissionMergeReason.busy) { try closer.closeAfterMerge(link, activity: version()) }
    try team.store.bind(launch, to: UUID(), agentID: nil)
    #expect(throws: MissionMergeReason.work) { try closer.closeAfterMerge(link, activity: version()) }
    #expect(try team.store.pendingReport(in: id) == link.report)
    #expect(team.ended.isEmpty)
  }

  @Test func aQuestionStillNeedsThePersonEvenWhenTheChangeMerged() async throws {
    let (team, link) = try await linked()
    let id = link.report.mission
    let lead = try team.pane(of: "lead", in: id)
    _ = try team.store.reportQuestion(
      id: "other", kind: .approval, from: (lead, "Lead"), taskID: nil, text: "Ship?")
    let closer = try #require(team.closer)
    let version = try #require(try team.store.missionActivityVersion(of: id))
    #expect(throws: (any Error).self) { try closer.closeAfterMerge(link, activity: version) }
    #expect(try team.store.question(id: "other").state == .open)
    #expect(try team.store.closedMissions().isEmpty)
    #expect(team.ended.isEmpty)
  }

  @Test func aChangedCheckoutOrAnotherCommitKeepsTheReportForThePerson() async throws {
    let (team, link) = try await linked()
    let report = link.report
    let id = report.mission
    let original = report.head
    let status = LockIsolated("# branch.oid \(original)\n# branch.head one\n? draft\n")
    let remoteHead = LockIsolated(original)
    let git = GitClient(
      shell: ShellClient(
        run: { _, arguments, _ in
          let remote = "origin\tgit@github.com:org/app.git (fetch)\n"
          return ShellOutput(stdout: arguments.contains("remote") ? remote : status.value, stderr: "", exitCode: 0)
        },
        runLoginImpl: { _, _, _, _ in ShellOutput(stdout: "", stderr: "", exitCode: 0) }),
      resolveGit: { _ in .testExecutable })
    var client = GithubCLIClient.testValue
    client.reportQuery = { _, query, _ in
      #expect(query.contains("pullRequest(number: 72)"))
      return """
        {"data":{"target":{"path":"org/app","request":{"number":72,"state":"MERGED",
        "url":"https://github.com/org/app/pull/72","branch":"one","head":"\(remoteHead.value)",
        "source":{"path":"org/app"}}}}}
        """
    }
    let closer = try #require(team.closer)
    let links = MissionReportLinks(store: team.store, enabled: true, client: client, git: git) { _ in
      team.worktrees[0]
    }
    links.mergedResult = { try closer.closeAfterMerge($0, activity: $1) }
    let mission = try #require(try team.store.mission(id: id))
    try await links.check(report)
    #expect(try team.store.mergeCloseReason(for: mission)?.contains("worktree") == true)
    status.setValue("# branch.oid \(original)\n# branch.head one\n")
    remoteHead.setValue(String(repeating: "b", count: 40))
    try await links.check(report)
    #expect(try team.store.mergeCloseReason(for: mission)?.contains("revision") == true)
    #expect(try team.store.pendingReport(in: id) == report)
    remoteHead.setValue(original)
    try await links.check(report)
    #expect(try team.store.mission(id: id)?.state == .closed)
    #expect(try team.store.dispatch(id: report.task)?.binding?.task?.decision == .merged)
  }
}
