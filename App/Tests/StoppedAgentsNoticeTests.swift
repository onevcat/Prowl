import Clocks
import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The notice about agents that stopped when Prowl last quit (docs-ai 103.028).
@MainActor
struct StoppedAgentsNoticeTests {
  /// One agent that can resume, one without a session, and one whose pane the person closed.
  private static func quitWithThreeAgents(root: URL, profileID: UUID) throws {
    let book = AgentRecordBook(store: try CoordinationStore(baseDirectory: root))
    let panes = [UUID(), UUID(), UUID()]
    for pane in panes {
      book.launched(RecordFixture.plan(profileID), surfaceID: pane, in: RecordFixture.worktree)
    }
    book.hookReported(sessionID: "S1", surfaceID: panes[0])
    book.hookReported(sessionID: "S2", surfaceID: panes[2])
    book.surfaceClosed(panes[2])
  }

  private static func agent(_ id: String) -> StoppedAgent {
    StoppedAgent(
      id: id, profileID: "P1", runtime: "claude", worktreePath: "/tmp/repo", branch: "main",
      started: Date(timeIntervalSinceReferenceDate: 0))
  }

  private func nextCount(in stream: AsyncStream<TerminalClient.Event>) async -> Int? {
    for await event in stream {
      if case .stoppedAgentsChanged(let agents) = event { return agents.count }
    }
    return nil
  }

  @Test func onlyAgentsOfTheLastQuitThatCanResumeCount() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try Self.quitWithThreeAgents(root: root, profileID: UUID())
    #expect(AgentRecordBook(store: try CoordinationStore(baseDirectory: root)).stoppedAgents.count == 1)
    // The next launch does not count them again, although the records are still gone.
    let next = try CoordinationStore(baseDirectory: root)
    #expect(AgentRecordBook(store: next).stoppedAgents.isEmpty)
    let gone = try next.agents(state: .gone)
    #expect(gone.count == 3)
    // An agent with no Mission: a read that fails would also leave it in the list.
    #expect(try gone.allSatisfy { try !next.isReleased(agentID: $0.id) })
    // A second instance reads no records.
    #expect(AgentRecordBook(store: nil).stoppedAgents.isEmpty)
  }

  @Test(.timeLimit(.minutes(1))) func aResumedAgentLeavesTheCount() async throws {
    let fixture = try RecordFixture(previousLaunch: Self.quitWithThreeAgents)
    let stream = fixture.manager.eventStream()
    #expect(await nextCount(in: stream) == 1)
    let agentID = try #require(try fixture.owner.agents(state: .gone).first { $0.sessionID == "S1" }?.id)
    let handler = fixture.resumeHandler(profile: fixture.profile()) { fixture.reportExactSession("S1", in: $0) }
    #expect(await handler.handle(envelope: RecordFixture.resume(agentID)).ok)
    #expect(await nextCount(in: stream) == 0)
  }

  @Test func theNoticeShowsUntilItIsDismissedOrTheCountIsZero() async {
    let store = TestStore(initialState: ActiveAgentsFeature.State()) { ActiveAgentsFeature() }
    let (first, both) = (Self.agent("A1"), [Self.agent("A1"), Self.agent("A2")])
    #expect(!store.state.showsStoppedAgentsNotice)
    await store.send(.stoppedAgentsChanged(both)) { $0.stoppedAgents = both }
    #expect(store.state.showsStoppedAgentsNotice)
    await store.send(.stoppedAgentsChanged([])) { $0.stoppedAgents = [] }
    #expect(!store.state.showsStoppedAgentsNotice)
    await store.send(.stoppedAgentsChanged(both)) { $0.stoppedAgents = both }
    await store.send(.stoppedAgentsNoticeDismissed) { $0.isStoppedAgentsNoticeDismissed = true }
    await store.send(.stoppedAgentsChanged([first])) { $0.stoppedAgents = [first] }
    #expect(!store.state.showsStoppedAgentsNotice)
  }

  /// Resume All starts each agent once. One that fails stays in the list with the reason and can be tried again.
  @Test func resumeAllStartsEachAgentOnce() async {
    let agents = ["A1", "A2", "A3"].map(Self.agent)
    let calls = LockIsolated<[String]>([])
    let (gate, open) = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: ActiveAgentsFeature.State()) {
      ActiveAgentsFeature()
    } withDependencies: {
      $0.terminalClient.resumeAgent = { id in
        calls.withValue { $0.append(id) }
        for await _ in gate { break }
        return id == "A2" ? .worktreeMissing : nil
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.stoppedAgentsChanged(agents))
    await store.send(.resumeStoppedAgentsTapped(["A1"]))
    #expect(store.state.agentResumes == ["A1": .running])
    await store.send(.resumeStoppedAgentsTapped(["A1", "A2", "unknown"]))
    #expect(store.state.agentResumes == ["A1": .running, "A2": .running])

    // The agent leaves the list when its pane hosts it, before or after the call returns.
    await store.send(.stoppedAgentsChanged([agents[1], agents[2]]))
    open.finish()
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(calls.value.sorted() == ["A1", "A2"])
    #expect(store.state.agentResumes == ["A2": .failed(.worktreeMissing)])

    await store.send(.resumeStoppedAgentsTapped(["A2"]))
    #expect(store.state.agentResumes == ["A2": .running])
    await store.finish()
    await store.skipReceivedActions(strict: false)
  }

  /// The app gets the reason, not the text that the CLI prints.
  @Test func aResumeFromTheAppReportsWhyItFailed() async throws {
    let fixture = try RecordFixture()
    let (agentID, _) = try fixture.goneRecord()
    #expect(await fixture.resumeHandler(profile: nil).resume(agentID) == .profileDeleted)
    #expect(await fixture.resumeHandler(profile: fixture.profile(), clock: YieldingClock()).resume(agentID) == .waiting)
    #expect(await fixture.resumeHandler(profile: fixture.profile()).resume("unknown") == .other)
    let (second, _) = try fixture.goneRecord()
    let handler = fixture.resumeHandler(profile: fixture.profile()) { fixture.reportExactSession("S1", in: $0) }
    #expect(await handler.resume(second) == nil)
  }

  /// A hidden panel stays hidden: the toolbar tells it one time.
  @Test(.dependencies, arguments: [false, true])
  func aHiddenPanelGetsOneToast(isPanelHidden: Bool) async {
    let state = AppFeature.State(repositories: RepositoriesFeature.State(), settings: SettingsFeature.State())
    state.repositories.activeAgents.$isPanelHidden.withLock { $0 = isPanelHidden }
    let clock = TestClock()
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.continuousClock = clock
    }
    store.exhaustivity = .off

    await store.send(.terminalEvent(.stoppedAgentsChanged([Self.agent("A1"), Self.agent("A2")])))
    await store.receive(\.repositories.activeAgents.stoppedAgentsChanged)
    if isPanelHidden { await store.receive(\.repositories.showToast) }
    #expect((store.state.repositories.statusToast != nil) == isPanelHidden)
    #expect(store.state.repositories.activeAgents.isPanelHidden == isPanelHidden)

    await clock.advance(by: .seconds(3))
    if isPanelHidden { await store.receive(\.repositories.dismissToast) }
    await store.send(.terminalEvent(.stoppedAgentsChanged([Self.agent("A1")])))
    await store.receive(\.repositories.activeAgents.stoppedAgentsChanged)
    // A second toast would wait here: `finish` alone leaves it out of the state.
    await store.skipReceivedActions(strict: false)
    #expect(store.state.repositories.statusToast == nil)
    await store.finish()
  }
}
