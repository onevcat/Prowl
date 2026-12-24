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

  private func nextCount(in stream: AsyncStream<TerminalClient.Event>) async -> Int? {
    for await event in stream {
      if case .stoppedAgentCountChanged(let count) = event { return count }
    }
    return nil
  }

  @Test func onlyAgentsOfTheLastQuitThatCanResumeCount() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try Self.quitWithThreeAgents(root: root, profileID: UUID())
    #expect(AgentRecordBook(store: try CoordinationStore(baseDirectory: root)).stoppedAgentCount == 1)
    // The next launch does not count them again, although the records are still gone.
    let next = try CoordinationStore(baseDirectory: root)
    #expect(AgentRecordBook(store: next).stoppedAgentCount == 0)
    #expect(try next.agents(state: .gone).count == 3)
    // A second instance reads no records.
    #expect(AgentRecordBook(store: nil).stoppedAgentCount == 0)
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
    #expect(!store.state.showsStoppedAgentsNotice)
    await store.send(.stoppedAgentCountChanged(2)) { $0.stoppedAgentCount = 2 }
    #expect(store.state.showsStoppedAgentsNotice)
    await store.send(.stoppedAgentCountChanged(0)) { $0.stoppedAgentCount = 0 }
    #expect(!store.state.showsStoppedAgentsNotice)
    await store.send(.stoppedAgentCountChanged(2)) { $0.stoppedAgentCount = 2 }
    await store.send(.stoppedAgentsNoticeDismissed) { $0.isStoppedAgentsNoticeDismissed = true }
    await store.send(.stoppedAgentCountChanged(1)) { $0.stoppedAgentCount = 1 }
    #expect(!store.state.showsStoppedAgentsNotice)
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

    await store.send(.terminalEvent(.stoppedAgentCountChanged(2)))
    await store.receive(\.repositories.activeAgents.stoppedAgentCountChanged)
    if isPanelHidden { await store.receive(\.repositories.showToast) }
    #expect((store.state.repositories.statusToast != nil) == isPanelHidden)
    #expect(store.state.repositories.activeAgents.isPanelHidden == isPanelHidden)

    await clock.advance(by: .seconds(3))
    if isPanelHidden { await store.receive(\.repositories.dismissToast) }
    await store.send(.terminalEvent(.stoppedAgentCountChanged(1)))
    await store.receive(\.repositories.activeAgents.stoppedAgentCountChanged)
    // A second toast would wait here: `finish` alone leaves it out of the state.
    await store.skipReceivedActions(strict: false)
    #expect(store.state.repositories.statusToast == nil)
    await store.finish()
  }
}
