import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct ClosedMissionTests {
  @Test func historyBelongsToTheProjectAndSurvivesRestart() async throws {
    let team = try MissionTeamFixture()
    let first = try await team.start(from: team.person).mission
    let root = first.worktree.root
    #expect(try team.store.closedMissions(root: root).isEmpty)
    _ = try await team.run(.close(id: first.id), from: team.person).get(MissionClosePayload.self)
    let second = try await team.start(from: team.person).mission
    do {
      let guardClient = try MissionWorktreeGuard.checking(#require(team.closer))
      let confirmation = try #require(try guardClient.protection(for: [second.worktree.id]))
      #expect(try guardClient.close(confirmation) == nil)
    }
    try team.restart()
    #expect(try team.store.closedMissions(root: root + "other").isEmpty)
    let latest = try team.store.closedMissions(root: root, limit: 1)
    let row = try #require(latest.first)
    #expect(latest.count == 1)
    #expect(try team.store.closedMissions().map(\.id) == [second.id, first.id])
    #expect(try team.store.closedMissions().map(\.name) == [row.name, row.name])
    #expect(row.id == second.id)
    #expect(row.reason?.kind == "manual")
    let older = try team.store.closedMissions(root: root, before: row.sequence)
    #expect(older.map(\.id) == [first.id])
    #expect(older.first?.reason?.kind == "command")
  }

  @Test func aReopenInvalidatesThePreviousCloseEvenIfClosedAgain() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission
    let root = mission.worktree.root
    _ = try await team.run(.close(id: mission.id), from: team.person).get(MissionClosePayload.self)
    let old = try #require(try team.store.closedMissions(root: root).first)
    #expect(try team.store.isCurrentClose(old))
    _ = try await team.run(.reopen(id: mission.id), from: team.person).get(MissionReopenPayload.self)
    #expect(try team.store.closedMissions(root: root).isEmpty)
    #expect(try !team.store.isCurrentClose(old))
    _ = try await team.run(.close(id: mission.id), from: team.person).get(MissionClosePayload.self)
    #expect(try !team.store.isCurrentClose(old))
    let first = try #require(try team.store.closedMissionEvents(old, limit: 1).first)
    let rest = try team.store.closedMissionEvents(old, after: first.sequence)
    #expect(rest.last?.sequence == old.sequence)
    #expect(rest.allSatisfy { $0.sequence > first.sequence && $0.sequence <= old.sequence })
    #expect(try team.store.closedMissionEvents(old, after: old.sequence).isEmpty)
    let commands = try #require(team.teamCommands)
    guard case .failed = await commands.reopenInApp(old) else {
      Issue.record("Used a stale close")
      return
    }
    let recent = try team.store.closedMissions(root: root)
    #expect(recent.map(\.id) == [mission.id])
    #expect(try team.store.closedMissions(root: root, before: recent[0].sequence).isEmpty)
  }

  @Test func legacyAndFutureReasonsDoNotHideClosedMissions() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission
    _ = try await team.run(.close(id: mission.id), from: team.person).get(MissionClosePayload.self)
    let root = mission.worktree.root
    let row = try #require(try team.store.closedMissions(root: root).first)
    try team.store.database.run("UPDATE missions SET body = json_remove(body, '$.closeReasons') WHERE id = ?", [row.id])
    let legacy = try #require(try team.store.closedMissions(root: root).first)
    #expect(legacy.reason?.kind == "command")
    #expect(MissionCloseReason(legacyActor: "unknown") == nil)
    let future = MissionCloseReason(kind: "future", reference: "1", url: "https://example.org/1")
    try team.store.saveClose(of: row.id, sequence: row.sequence, members: [], reason: future)
    #expect(try team.store.closedMissions(root: root).first?.reason == future)
  }

  @Test func simultaneousReopensDoNotStartTheTeamTwice() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission
    _ = try await team.run(.close(id: mission.id), from: team.person).get(MissionClosePayload.self)
    let row = try #require(try team.store.closedMissions(root: mission.worktree.root).first)
    let commands = try #require(team.teamCommands)
    async let first = commands.reopenInApp(row)
    async let second = commands.reopenInApp(row)
    let results = await [first, second]
    #expect(results.filter { $0 == .reopened(warnings: []) }.count == 1)
    #expect(team.openPanes.count == 1)
  }

  @Test func aMissingMemberIsNamedWhenTheLeadReturns() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission
    _ = try await team.assign("dev", "Work", from: team.pane(of: "lead", in: mission.id))
    let members = try team.store.missionMembers(of: mission.id)
    team.failingResumes = [try #require(members.first { $0.name == "dev-1" }?.agentID)]
    try #require(team.closer).forceClose([#require(try team.store.mission(id: mission.id))])
    let row = try #require(try team.store.closedMissions(root: mission.worktree.root).first)
    let commands = try #require(team.teamCommands)
    guard case .reopened(let warnings) = await commands.reopenInApp(row) else {
      Issue.record("The lead did not return")
      return
    }
    #expect(warnings.count == 1 && warnings.first?.hasPrefix("dev-1: ") == true)
    // The person reads this in the app, where no command helps.
    #expect(warnings.first?.contains("prowl mission") == false)
    #expect(try team.store.closedMissions(root: mission.worktree.root).isEmpty)
  }

  @Test func aLeadThatDoesNotStartLeavesTheMissionOpenWithTheCause() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission
    team.failingResumes = [try #require(try team.store.missionMembers(of: mission.id).first?.agentID)]
    _ = try await team.run(.close(id: mission.id), from: team.person).get(MissionClosePayload.self)
    let commands = try #require(team.teamCommands)
    let row = try #require(try commands.closedMissions(limit: 1).rows.first)
    guard case .interrupted(let cause) = await commands.reopenInApp(row.mission) else {
      Issue.record("The lead started")
      return
    }
    #expect(!cause.isEmpty && !cause.contains("prowl mission"))
    #expect(try team.store.mission(id: mission.id)?.state == .interrupted)
    #expect(try commands.closedMissions(limit: 1).rows.isEmpty)
  }

  /// The texts of `AgentResumeCommandHandler`, which tell an agent what to run next.
  private static let resumeErrors: [(error: CommandError, text: String)] = {
    func error(_ code: String, _ message: String, _ details: AgentsResumeErrorDetails? = nil) -> CommandError {
      CommandError(code: code, message: message, details: details.flatMap { try? RawJSON(encoding: $0) })
    }
    return [
      (
        error(
          CLIErrorCode.agentResumeUnsupported,
          "The runtime 'x' of the agent has no resume form. Use --new for a new session with its open tasks."),
        "The runtime of this agent cannot continue a session."
      ),
      (
        error(
          CLIErrorCode.agentResumeRefused,
          "Prowl never knew the session of the agent with exact confidence. Use --new for a new session with its open "
            + "tasks.", .init(reason: "session-unknown")),
        "Prowl does not know the session of this agent."
      ),
      (
        error(
          CLIErrorCode.agentResumeRefused,
          "The previous agent process (PID 7) has not exited. End that process, then run prowl mission assign lead "
            + "--resume.", .init(reason: "live", pid: 7)),
        "The last process of this agent (PID 7) did not end. End it first."
      ),
      (
        error(
          CLIErrorCode.agentResumeFailed, "The agent process (PID 7) is suspended.", .init(pid: 7, cause: "suspended")),
        "The last process of this agent (PID 7) did not end. End it first."
      ),
      (
        error(
          CLIErrorCode.agentResumeFailed, "To continue to wait, run prowl mission assign lead --resume again.",
          .init(cause: "timeout")),
        "The agent did not continue in its new pane in time. Look there for a prompt."
      ),
      // A cause without a command stays as it is.
      (
        error(
          CLIErrorCode.agentResumeRefused, "The Profile of the agent no longer exists.",
          .init(reason: "profile-deleted")),
        "The Profile of the agent no longer exists."
      ),
    ]
  }()

  @Test(arguments: 0..<6, ["lead", "dev-1"])
  func theAppSaysWhyAnAgentDidNotComeBackWithoutACommand(index: Int, name: String) async throws {
    let (error, text) = Self.resumeErrors[index]
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission
    _ = try await team.assign("dev", "Work", from: team.pane(of: "lead", in: mission.id))
    let members = try team.store.missionMembers(of: mission.id)
    team.failingResumes = [try #require(members.first { $0.name == name }?.agentID)]
    team.resumeError = error
    try #require(team.closer).forceClose([#require(try team.store.mission(id: mission.id))])
    let commands = try #require(team.teamCommands)
    let row = try #require(try commands.closedMissions(limit: 1).rows.first)
    let expected: MissionReopenResult = name == "lead" ? .interrupted(text) : .reopened(warnings: ["dev-1: \(text)"])
    #expect(await commands.reopenInApp(row.mission) == expected)
  }

  @Test func theAppNamesTheMissionThatUsesTheWorktree() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission
    _ = try await team.run(.close(id: mission.id), from: team.person).get(MissionClosePayload.self)
    let user = try await team.start(from: team.person).mission
    let commands = try #require(team.teamCommands)
    let row = try #require(try commands.closedMissions(limit: 1).rows.first)
    guard case .failed(let cause) = await commands.reopenInApp(row.mission) else {
      Issue.record("Two Missions use one worktree")
      return
    }
    #expect(cause == "This worktree is in use by “\(user.name)”. Close that Mission first.")
  }

  /// The reason of the guard is a word for the CLI.
  @Test func aWorktreeThatGoesAwayNowHasASentence() async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission
    _ = try await team.run(.close(id: mission.id), from: team.person).get(MissionClosePayload.self)
    let commands = try #require(team.teamCommands)
    team.store.worktreeRefusal = { _ in .worktreeBusy("archiving") }
    #expect(
      try commands.closedMissions(limit: 1).rows.first?.blocker == "Prowl archives or removes this worktree now.")
  }

  @Test func aPageSaysIfThereAreMore() async throws {
    let team = try MissionTeamFixture()
    for _ in 0..<3 {
      let mission = try await team.start(from: team.person).mission
      _ = try await team.run(.close(id: mission.id), from: team.person).get(MissionClosePayload.self)
    }
    let commands = try #require(team.teamCommands)
    let first = try commands.closedMissions(limit: 2)
    #expect(first.rows.count == 2 && first.hasMore)
    let all = try commands.closedMissions(limit: 3)
    #expect(all.rows.prefix(2) == first.rows[...] && all.rows.count == 3 && !all.hasMore)
    #expect(all.rows.allSatisfy { $0.blocker == nil })
  }

  @Test(arguments: [true, false])
  func aRowWithoutItsWorktreeSaysWhyItCannotReopen(isReplaced: Bool) async throws {
    let team = try MissionTeamFixture()
    let mission = try await team.start(from: team.person).mission
    _ = try await team.run(.close(id: mission.id), from: team.person).get(MissionClosePayload.self)
    let commands = try #require(team.teamCommands)
    let folder = try #require(team.worktrees.first?.location.localURL)
    try FileManager.default.removeItem(at: folder)
    if isReplaced { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let row = try #require(try commands.closedMissions(limit: 1).rows.first)
    let blocker = try #require(row.blocker)
    #expect(blocker.contains(isReplaced ? "different worktree" : "gone"))
    #expect(await commands.reopenInApp(row.mission) == .failed(blocker))
    #expect(try team.store.mission(id: mission.id)?.state == .closed)
  }
}
