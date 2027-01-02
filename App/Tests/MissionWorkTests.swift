import Clocks
import ConcurrencyExtras
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The commits that a result names (docs-ai 103.051).
@MainActor
struct MissionWorkTests {
  // MARK: - Git

  @Test func aRangeListsTheCommitsAndTheFilesFromTheOldestOne() async throws {
    let repository = try Repo()
    defer { repository.remove() }
    let start = try repository.commit("Start", ["kept.txt": "1\n", "old.txt": "1\n2\n3\n"])
    let first = try repository.commit("Add the parser", ["parser.txt": "1\n2\n"])
    let end = try repository.commit("Edit \u{1b}[31mit", ["parser.txt": "1\n3\n4\n", "é.txt": "1\n"])
    try "open".write(to: repository.root.appending(path: "untracked"), atomically: true, encoding: .utf8)

    let range = try await repository.git.commitRange(from: start, to: end, at: repository.root)
    let content = try #require(range.content)
    #expect(content.commits == [.init(id: first, subject: "Add the parser"), .init(id: end, subject: "Edit [31mit")])
    #expect(
      content.files == [
        .init(path: "parser.txt", added: 3, removed: 0), .init(path: "é.txt", added: 1, removed: 0),
      ])
    #expect((content.commitCount, content.fileCount, content.added, content.removed) == (2, 2, 4, 0))
    #expect(content.mergeCount == 0)
    let empty = try await repository.git.commitRange(from: end, to: end, at: repository.root)
    #expect(empty.content == .init(commits: [], mergeCount: 0, files: []))
  }

  @Test func aCarriageReturnDoesNotJoinTwoCommits() {
    let content = GitClient.rangeContent(log: "a\u{1f}\u{1f}One\r\nb\u{1f}a\u{1f}Two\n", stat: "")
    #expect(content.commits == [.init(id: "a", subject: "One"), .init(id: "b", subject: "Two")])
  }

  @Test func aMergeOfADifferentBranchIsCounted() async throws {
    let repository = try Repo()
    defer { repository.remove() }
    let start = try repository.commit("Start", ["a": "1\n"])
    try repository.run(["switch", "-qc", "work"])
    _ = try repository.commit("Work", ["work": "1\n"])
    try repository.run(["switch", "-q", "main"])
    _ = try repository.commit("Other work", ["main": "1\n"])
    try repository.run(["switch", "-q", "work"])
    try repository.run(["merge", "-q", "--no-edit", "main"])
    let end = try repository.head()
    let content = try #require(
      try await repository.git.commitRange(from: start, to: end, at: repository.root).content)
    #expect(content.commitCount == 3 && content.mergeCount == 1)
  }

  /// `git log -p` shows no patch for a merge commit, so the notice must also have the command for the full change.
  @Test func theNoticeHasACommandThatShowsAChangeInAMergeCommit() async throws {
    let repository = try Repo()
    defer { repository.remove() }
    let start = try repository.commit("Start", ["a": "start\n"])
    try repository.run(["switch", "-qc", "work"])
    _ = try repository.commit("Work", ["a": "work\n"])
    try repository.run(["switch", "-q", "main"])
    _ = try repository.commit("Other work", ["a": "other\n"])
    try repository.run(["switch", "-q", "work"])
    #expect(throws: (any Error).self) { try repository.run(["merge", "-q", "main"]) }
    let end = try repository.commit("Merge main", ["a": "resolution\n"])
    let range = try await repository.git.commitRange(from: start, to: end, at: repository.root)
    #expect(range.content?.mergeCount == 1)

    var facts = TaskFacts(head: end, changedFiles: 0)
    facts.sinceStart = range
    let lines = facts.committedWork(worktree: "/work")
    func output(_ title: String) throws -> String {
      let prefix = "\(title): git -C /work "
      let line = try #require(lines.first { $0.hasPrefix(prefix) })
      return try runFixtureGit(line.dropFirst(prefix.count).split(separator: " ").map(String.init), in: repository.root)
    }
    #expect(try output("To see the full change since the Mission started").contains("+resolution"))
    #expect(try !output("To see each commit since the Mission started").contains("+resolution"))
  }

  @Test func aStartThatLeftTheHistoryGivesNoList() async throws {
    let repository = try Repo()
    defer { repository.remove() }
    _ = try repository.commit("Root", ["a": "1\n"])
    let start = try repository.commit("Start", ["a": "2\n"])
    try repository.run(["reset", "-q", "--hard", "HEAD~1"])
    let end = try repository.commit("New", ["a": "3\n"])
    let range = try await repository.git.commitRange(from: start, to: end, at: repository.root)
    #expect(range == .init(start: start, end: end, problem: .notAncestor))
    await #expect(throws: (any Error).self) {
      try await repository.git.commitRange(
        from: String(repeating: "1", count: 40), to: end, at: repository.root)
    }
  }

  // MARK: - Time

  @Test func aSlowRangeCostsOnlyItsList() async {
    let clock = TestClock()
    var reader = MissionWorkReader()
    reader.measure = { _, start, end in
      if start == "slow" { try? await Task.never() }
      return .init(start: start, end: end, content: .init(commits: [], mergeCount: 0, files: []))
    }
    let request = MissionWorkReader.Request(folder: URL(filePath: "/"), head: "h", start: "slow", last: "fast")
    let reading = Task { [reader] in await reader.read(request, clock: clock) }
    await clock.advance(by: .seconds(1))
    let work = await reading.value
    #expect(work.sinceStart == .init(start: "slow", end: "h", problem: .unread))
    #expect(work.sinceLastResult?.content != nil)
  }

  @Test func aCloseOfThePaneEndsTheWait() async {
    let clock = TestClock()
    var reader = MissionWorkReader()
    reader.measure = { _, _, _ in
      try? await Task.never()
      return nil
    }
    let pane = Pane()
    let request = MissionWorkReader.Request(folder: URL(filePath: "/"), head: "h", start: "s", last: nil)
    let reading = Task { [reader] in await reader.read(request, clock: clock) { pane.isOpen } }
    await clock.advance(by: .milliseconds(100))
    pane.isOpen = false
    await clock.advance(by: .milliseconds(50))
    #expect(await reading.value == .init(sinceStart: .init(start: "s", end: "h", problem: .unread)))
  }

  // MARK: - Mission

  @Test func aResultHasTheWorkSinceTheStartAndSinceTheLastResult() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("coordinator")
    team.startCommit = "start"
    team.work = { request in
      func range(_ start: String) -> TaskCommitRange {
        .init(
          start: start, end: request.head,
          content: .init(
            commits: [.init(id: request.head, subject: "Work from \(start)")], mergeCount: 0,
            files: [.init(path: "a.txt", added: 2, removed: 1)]))
      }
      return .init(sinceStart: request.start.map(range), sinceLastResult: request.last.map(range))
    }
    let started = try await team.start(from: parent)
    #expect(started.mission.worktree.startCommit == "start")
    let lead = try team.pane(of: "lead", in: started.mission.id)

    team.currentFacts = .init(head: "one", changedFiles: 0)
    let first = try await team.report("First", from: lead)
    var facts = try #require(try await team.read(first.task, from: parent).facts)
    #expect(facts.sinceStart?.content?.commits.first?.subject == "Work from start")
    #expect(facts.sinceLastResult == nil)
    let notice = try notice(of: "coordinator", in: team)
    let folder = started.mission.worktree.path
    #expect(
      notice.contains(
        """
        Git at submission: HEAD one. Uncommitted files in the whole checkout: 0.
        Decide yourself. Ask the user only if you still cannot verify the changes or required checks.
        Committed since the Mission started (start..one): 1 commit, 1 file, +2 -1.
          one Work from start
          a.txt +2 -1
        To see the full change since the Mission started: git -C \(folder) diff start one
        To see each commit since the Mission started: git -C \(folder) log -p start..one
        """), "\(notice)")
    #expect(!notice.contains("since the last result"))

    // The answer after a return.
    try await team.decide(.return, first.task, assignment: 1, submission: 1, from: parent)
    team.currentFacts = .init(head: "two", changedFiles: 0)
    _ = try await team.report("Second", from: lead)
    facts = try #require(try await team.read(first.task, from: parent).facts)
    #expect(facts.sinceStart?.start == "start" && facts.sinceLastResult?.start == "one")
    let second = try self.notice(of: "coordinator", in: team)
    #expect(second.contains("Committed since the last result (one..two): 1 commit"))
    #expect(
      second.contains(
        """
        To see the full change since the Mission started: git -C \(folder) diff start two
        To see the full change since the last result: git -C \(folder) diff one two
        To see each commit since the Mission started: git -C \(folder) log -p start..two
        """), "\(second)")

    // The next brief of the same Mission, also after a restart.
    try await team.decide(.accept, first.task, assignment: 2, submission: 2, from: parent)
    let next = try await team.run(
      .assign(.init(target: "lead", mission: started.mission.id, prompt: "More")), from: parent
    ).get(MissionAssignPayload.self)
    await team.queue.flushAll()
    let nextTask = try #require(next.task)
    team.currentFacts = .init(head: "three", changedFiles: 0)
    _ = try await team.report("Third", from: lead)
    facts = try #require(try await team.read(nextTask, from: parent).facts)
    #expect(facts.sinceStart?.start == "start" && facts.sinceLastResult?.start == "two")
    #expect(team.workRequests.map(\.last) == [nil, "one", "two"])
    try team.restart()
    #expect(try team.store.mission(id: started.mission.id)?.startCommit == "start")
  }

  @Test func anOlderMissionSaysThatItHasNoStart() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("coordinator")
    let id = try await team.start(from: parent).mission.id
    let lead = try team.pane(of: "lead", in: id)
    team.currentFacts = .init(head: "one", changedFiles: 0)
    let result = try await team.report("First", from: lead)
    #expect(team.workRequests.isEmpty)
    #expect(try await team.read(result.task, from: parent).facts == TaskFactsCheck.plain(head: "one"))
    #expect(try notice(of: "coordinator", in: team).contains("Prowl has no start commit for this Mission"))
  }

  @Test func theTaskOfAMemberHasNoRange() async throws {
    let team = try MissionTeamFixture()
    team.startCommit = "start"
    let id = try await team.start(from: team.person).mission.id
    let lead = try team.pane(of: "lead", in: id)
    let task = try await team.assignTask("dev", "Part", from: lead)
    let member = try team.pane(of: "dev-1", in: id)
    team.currentFacts = .init(head: "one", changedFiles: 0)
    _ = await team.run(
      TaskInput(action: .done, id: task, assignment: 1, summary: "Done"), from: member)
    #expect(team.workRequests.isEmpty)
    #expect(try !notice(of: #require(team.agentID(lead)), in: team).contains("Mission started"))
  }

  // MARK: - Text

  @Test func longListsEndWithTheNumberThatIsLeft() throws {
    var facts = TaskFacts(head: "h", changedFiles: 0)
    facts.sinceStart = .init(
      start: "s", end: "h",
      content: .init(
        commits: (1...150).map { .init(id: "\($0)", subject: "c") }, mergeCount: 2,
        files: (1...31).map { .init(path: "\($0)", added: $0 == 1 ? nil : 1, removed: $0 == 1 ? nil : 0) }))
    let lines = facts.committedWork(worktree: "/it's")
    #expect(lines.first == "Committed since the Mission started (s..h): 150 commits, 31 files, +30 -0.")
    #expect(lines.contains("  The range has 2 merge commits, so it can include changes of other branches."))
    #expect(lines.contains("  and 130 more commits") && lines.contains("  and 1 more file"))
    #expect(lines.contains("  1 (binary)"))
    #expect(facts.sinceStart?.content?.commits.count == TaskCommitRange.listLimit)
    let copy = try JSONDecoder().decode(TaskFacts.self, from: JSONEncoder().encode(facts))
    #expect(copy == facts)

    facts.sinceStart = .init(start: "s", end: "h", problem: .notAncestor)
    let text = facts.committedWork(worktree: "/w").joined(separator: "\n")
    #expect(text.contains("The commit s is not in the history of HEAD"))
    #expect(text.hasSuffix("To find the commits of this Mission yourself: git -C /w log --stat -n 20 h"))
    #expect(!text.contains(" diff ") && !text.contains("log -p"))
  }

  @Test func anEmptyRangeIsASentenceAndHasNoCommand() {
    let empty = TaskCommitContent(commits: [], mergeCount: 0, files: [])
    var facts = TaskFacts(head: "h", changedFiles: 1)
    facts.sinceStart = .init(start: "h", end: "h", content: empty)
    #expect(facts.committedWork(worktree: "/w") == ["Nothing was committed since the Mission started."])

    facts.sinceStart = .init(start: "s", end: "h", problem: .unread)
    facts.sinceLastResult = .init(start: "h", end: "h", content: empty)
    #expect(
      facts.committedWork(worktree: "/w") == [
        "Committed since the Mission started: Prowl could not read the commits in time.",
        "Nothing was committed since the last result.",
        "To see the full change since the Mission started: git -C /w diff s h",
        "To see each commit since the Mission started: git -C /w log -p s..h",
      ])
  }

  @Test func withoutAStartTheCommandsSayThatTheyAreSinceTheLastResult() {
    var facts = TaskFacts(head: "h", changedFiles: 0)
    facts.sinceLastResult = .init(start: "l", end: "h", problem: .unread)
    #expect(
      facts.committedWork(worktree: "/w").suffix(2) == [
        "To see the full change since the last result: git -C /w diff l h",
        "To see each commit since the last result: git -C /w log -p l..h",
      ])
  }

  private func notice(of agent: String, in team: MissionTeamFixture) throws -> String {
    let item = try #require(try team.store.unreadInbox(for: agent).last { $0.kind == .submission })
    return try #require(try team.store.readInbox(id: item.id, for: agent)).body
  }

  private final class Pane { var isOpen = true }

  private enum TaskFactsCheck {
    static func plain(head: String) -> TaskFacts {
      var facts = TaskFacts(head: head, changedFiles: 0)
      facts.working = []
      return facts
    }
  }

  private struct Repo {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let git = GitClient(shell: .live, resolveGit: { _ in GitExecutable.xcodeGit ?? .testExecutable })

    init() throws { try runFixtureGit(["init", "-q", "-b", "main", root.path(percentEncoded: false)]) }

    func run(_ arguments: [String]) throws {
      try runFixtureGit(["-c", "user.name=Test", "-c", "user.email=test@example.invalid"] + arguments, in: root)
    }

    func head() throws -> String {
      try runFixtureGit(["rev-parse", "HEAD"], in: root).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func commit(_ subject: String, _ files: [String: String]) throws -> String {
      for (name, text) in files {
        try text.write(to: root.appending(path: name), atomically: true, encoding: .utf8)
      }
      try run(["add", "."])
      try run(["commit", "-qm", subject])
      return try head()
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
  }
}
