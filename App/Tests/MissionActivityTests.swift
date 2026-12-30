import AppKit
import Foundation
import GhosttyKit
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct MissionActivityTests {
  @Test func workAndTypingHaveSeparateVersions() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await fixture.start(from: fixture.person).mission.id
    let lead = try fixture.pane(of: "lead", in: id)
    let store = fixture.store
    let original = try #require(try store.missionActivityVersion(of: id))
    let person = try #require(try store.missionHumanInputVersion(of: id))
    fixture.queue.targetChanged(lead.uuidString, state: .working)
    let working = try #require(try store.missionActivityVersion(of: id))
    #expect(working != original)
    fixture.queue.targetChanged(lead.uuidString, state: .working)
    #expect(try store.missionActivityVersion(of: id) == working)
    fixture.queue.targetChanged(lead.uuidString, state: .done)
    let done = try #require(try store.missionActivityVersion(of: id))
    #expect(done != working)
    #expect(try store.missionHumanInputVersion(of: id) == person)
    fixture.queue.personEdited(lead)
    let edited = try #require(try store.missionHumanInputVersion(of: id))
    #expect(edited != person)
    #expect(try store.missionActivityVersion(of: id) != done)
    fixture.queue.personEdited(lead)
    #expect(try store.missionHumanInputVersion(of: id) != edited)
  }

  @Test func versionsSurviveRestartAndIgnoreOtherPanes() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await fixture.start(from: fixture.person).mission.id
    let lead = try fixture.pane(of: "lead", in: id)
    fixture.queue.personEdited(lead)
    let initial = try #require(try fixture.store.missionActivityVersion(of: id))
    let person = try #require(try fixture.store.missionHumanInputVersion(of: id))
    fixture.queue.personEdited(fixture.person)
    #expect(try fixture.store.missionActivityVersion(of: id) == initial)
    try fixture.restart()
    fixture.queue.personEdited(lead)
    #expect(try fixture.store.missionHumanInputVersion(of: id) == person)
    #expect(try fixture.store.missionActivityVersion(of: id) == initial)
    #expect(try fixture.store.missionActivityVersion(of: "absent") == nil)
  }

  @Test func assignmentsAndWorkflowChangesAreNotHumanInput() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await fixture.start(from: fixture.openAgent("parent")).mission.id
    let lead = try fixture.pane(of: "lead", in: id)
    let person = try #require(try fixture.store.missionHumanInputVersion(of: id))
    let initial = try #require(try fixture.store.missionActivityVersion(of: id))
    _ = try await fixture.assign("dev", "Write it", from: lead)
    let assigned = try #require(try fixture.store.missionActivityVersion(of: id))
    #expect(initial != assigned)
    let run = WorkflowHistoryIndex(
      id: UUID(), name: "Pair", worktreeID: "wt", root: "/w",
      status: .init(state: "running", step: nil, dependent: nil, attention: nil), startedAt: .now,
      updatedAt: .now,
      finishedAt: nil, directory: "pair", sourcePaneID: lead, participants: [:], sessions: [:])
    try fixture.store.saveWorkflowRun(run)
    let running = try #require(try fixture.store.missionActivityVersion(of: id))
    #expect(running != assigned)
    try fixture.store.saveWorkflowRun(run)
    #expect(try fixture.store.missionActivityVersion(of: id) == running)
    #expect(try fixture.store.missionHumanInputVersion(of: id) == person)
  }

  @Test func onlyInteractiveEditsCountAsThePerson() {
    let view = GhosttySurfaceView(
      runtime: GhosttyRuntime(), workingDirectory: URL(fileURLWithPath: "/tmp"), fontSize: nil,
      context: GHOSTTY_SURFACE_CONTEXT_TAB, skipsSurfaceCreationForTesting: true)
    var count = 0
    view.onPersonInput = { count += 1 }
    view.recordEditingActivity(origin: .automated)
    _ = view.withInputOrigin(.automated) {
      view.recordEditingActivity()
      return false
    }
    #expect(count == 0)
    view.recordEditingActivity()
    #expect(count == 1)
    view.recordPaste()
    #expect(count == 2)
  }

  @Test func readingTheVersionEndsAnInputBatch() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await fixture.start(from: fixture.person).mission.id
    let lead = try fixture.pane(of: "lead", in: id)
    var commits = 0
    fixture.store.database.didCommit.append { commits += 1 }
    for _ in 0..<50 { fixture.queue.personEdited(lead) }
    #expect(commits == 1)
    let first = try #require(try fixture.store.missionHumanInputVersion(of: id))
    fixture.queue.personEdited(lead)
    #expect(try fixture.store.missionHumanInputVersion(of: id) != first)
    #expect(commits == 2)
  }

  @Test func aPendingEditIsNeverProofOfInactivity() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await fixture.start(from: fixture.person).mission.id
    let lead = try fixture.pane(of: "lead", in: id)
    let store = fixture.store
    let initial = try #require(try store.missionHumanInputVersion(of: id))
    try store.database.run(
      "CREATE TEMP TRIGGER refuse BEFORE UPDATE ON missions BEGIN SELECT RAISE(ABORT, 'test'); END")
    fixture.queue.personEdited(lead)
    #expect(try store.missionActivityVersion(of: id) == nil)
    #expect(try store.missionHumanInputVersion(of: id) == nil)
    try store.database.run("DROP TRIGGER refuse")
    await fixture.queue.flushAll()
    let saved = try #require(try store.missionHumanInputVersion(of: id))
    #expect(saved != initial)
  }

  @Test func anOldMissionGetsOneBaseline() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await fixture.start(from: fixture.person).mission.id
    try fixture.store.database.run(
      "UPDATE missions SET body = json_remove(body, '$.activity') WHERE id = ?", [id])
    let baseline = try #require(try fixture.store.missionActivityVersion(of: id))
    let person = try #require(try fixture.store.missionHumanInputVersion(of: id))
    try fixture.restart()
    #expect(try fixture.store.missionActivityVersion(of: id) == baseline)
    #expect(try fixture.store.missionHumanInputVersion(of: id) == person)
  }

  @Test func aShortTurnCountsEvenWhenNoWorkingStateWasObserved() async throws {
    let fixture = try MissionTeamFixture()
    let id = try await fixture.start(from: fixture.person).mission.id
    let lead = try fixture.pane(of: "lead", in: id)
    let store = fixture.store
    let original = try #require(try store.missionActivityVersion(of: id))
    let person = try #require(try store.missionHumanInputVersion(of: id))
    func finish(_ turn: String) throws -> UUID {
      fixture.queue.hookEndedTurn(
        lead.uuidString, turn: .init(session: "test", id: turn, hookStartedAt: .now), end: .finished)
      return try #require(try store.missionActivityVersion(of: id))
    }
    let first = try finish("one")
    #expect(first != original)
    #expect(try finish("one") == first)
    #expect(try finish("two") != first)
    #expect(try store.missionHumanInputVersion(of: id) == person)
  }

  @Test func aModifierAloneIsNotAnEditButReturnAndControlCAreInput() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let view = GhosttySurfaceView(
      runtime: GhosttyRuntime(configSource: .file(path: "/dev/null")), workingDirectory: home,
      context: GHOSTTY_SURFACE_CONTEXT_TAB, environment: ["HOME": home.path, "ZDOTDIR": home.path], command: "/bin/cat")
    defer { view.closeSurface() }
    try #require(view.surface != nil)
    var count = 0
    view.onPersonInput = { count += 1 }
    let command = NSEvent.keyEvent(
      with: .flagsChanged, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0,
      context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55)
    view.flagsChanged(with: try #require(command))
    #expect(count == 0)
    try #require(view.submitLine())
    #expect(count == 1)
    try #require(view.sendCLIKeyToken("ctrl-c"))
    #expect(count == 2)
  }
}
