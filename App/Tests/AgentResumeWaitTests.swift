import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// A resume that timed out keeps its pane (docs-ai 103.025, part 2). The rule numbers are those of the document.
@MainActor
struct AgentResumeWaitTests {
  private func details(_ response: CommandResponse) throws -> AgentsResumeErrorDetails {
    try #require(try response.error?.details?.decode(as: AgentsResumeErrorDetails.self))
  }

  /// A gone record whose first resume timed out in `pane`, and the handler that waits there.
  private struct Waiting {
    let agentID: String
    let pane: UUID
    let handler: AgentResumeCommandHandler
  }

  private func timedOut(_ fixture: RecordFixture) async throws -> Waiting {
    let (agentID, _) = try fixture.goneRecord()
    let handler = fixture.resumeHandler(profile: fixture.profile())
    let response = await CoordinationStore.$actor.withValue("cli:1") {
      await handler.handle(envelope: RecordFixture.resume(agentID, timeout: 1))
    }
    let pane = try #require(fixture.launchedPanes.last)
    let details = try details(response)
    #expect(response.error?.code == CLIErrorCode.agentResumeFailed)
    #expect(details.cause == "timeout" && details.pane?.id == pane.uuidString)
    // Both ways out are in the message.
    let message = try #require(response.error?.message)
    #expect(message.contains("prowl agents resume \(agentID)") && message.contains("close the pane"))
    return Waiting(agentID: agentID, pane: pane, handler: handler)
  }

  /// Rule 2, and the interrupted tasks follow a late agent although no command waits any more.
  @Test func aLateSessionOfTheRecordTakesThePaneAndItsTasks() async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let first = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: first))
    fixture.reportExactSession("S1", in: first)
    let task = try fixture.dispatch("Review the change", to: first)
    fixture.endAgent(in: first)
    await RecordFixture.settle(clock)
    #expect(try fixture.owner.dispatch(id: task)?.record.state == .interrupted)
    let handler = fixture.resumeHandler(profile: fixture.profile())
    let response = await CoordinationStore.$actor.withValue("cli:1") {
      await handler.handle(envelope: RecordFixture.resume(agentID, timeout: 1))
    }
    #expect(try details(response).cause == "timeout")
    let pane = try #require(fixture.launchedPanes.first)

    // An idle screen or another conversation is not the agent of the record.
    fixture.reportExactSession("S2", in: pane)
    fixture.manager.agentRecords.hookReported(sessionID: "S3", surfaceID: pane)
    #expect(fixture.manager.agentRecords.agentID(surfaceID: pane) == nil)
    #expect(try fixture.owner.agent(id: agentID)?.state == .gone)
    #expect(try fixture.owner.dispatch(id: task)?.record.state == .interrupted)

    fixture.reportExactSession("S1", in: pane)
    #expect(fixture.manager.agentRecords.agentID(surfaceID: pane) == agentID)
    await waitUntil { fixture.dispatches.snapshot(dispatchID: task)?.record.state == .pending }
    #expect(fixture.dispatches.snapshot(dispatchID: task)?.binding?.surfaceID == pane)
    #expect(try fixture.events().last == ["agent.resumed", "cli:1", agentID])
    #expect(try fixture.dispatchEvents(task).last == ["dispatch.resumed", "cli:1"])
    await waitUntil { !fixture.manager.agentRecords.isResuming(agentID) }
    // The agent is live, so the next call is refused as for any live agent.
    let again = await fixture.resumeHandler(
      currentProfile: { fixture.profile() }, worktree: { .ready(RecordFixture.worktree) },
      paneHostsAgent: { $0 == pane }, launched: { _ in }, agentProcessRuns: nil
    ).handle(envelope: RecordFixture.resume(agentID, timeout: 1))
    #expect(try details(again).reason == "live")
    #expect(fixture.launchedPanes == [pane])
  }

  /// Rules 1 and 5: the later calls wait for the pane that is open and return it.
  @Test func eachCallWhileAResumeWaitsReturnsTheSamePane() async throws {
    let fixture = try RecordFixture()
    let waiting = try await timedOut(fixture)
    let (agentID, pane) = (waiting.agentID, waiting.pane)

    let again = await waiting.handler.handle(envelope: RecordFixture.resume(agentID, timeout: 1))
    #expect(try details(again).cause == "timeout")
    #expect(try details(again).pane?.id == pane.uuidString)

    let calls = ["cli:2", "cli:3"].map { actor in
      Task {
        await CoordinationStore.$actor.withValue(actor) {
          await waiting.handler.handle(envelope: RecordFixture.resume(agentID, timeout: 300))
        }
      }
    }
    for _ in 0..<20 { await Task.yield() }
    fixture.reportExactSession("S1", in: pane)
    for call in calls {
      let response = await call.value
      #expect(response.ok)
      #expect(try response.data?.decode(as: AgentsResumePayload.self).pane.id == pane.uuidString)
    }
    #expect(fixture.launchedPanes == [pane])
    #expect(try fixture.events().filter { $0[0] == "agent.resumed" } == [["agent.resumed", "cli:1", agentID]])
  }

  /// A cancelled call (the CLI ended) leaves the launch as a timeout does.
  @Test func aCancelledCallLeavesTheResumeWaiting() async throws {
    let fixture = try RecordFixture()
    let (agentID, _) = try fixture.goneRecord()
    let clock = TestClock()
    let handler = fixture.resumeHandler(profile: fixture.profile(), clock: clock)
    let call = Task { await handler.handle(envelope: RecordFixture.resume(agentID)) }
    await waitUntil { fixture.launchedPanes.count == 1 }
    call.cancel()
    #expect(await !call.value.ok)
    let pane = try #require(fixture.launchedPanes.first)
    fixture.reportExactSession("S1", in: pane)
    #expect(fixture.manager.agentRecords.agentID(surfaceID: pane) == agentID)
    await waitUntil { !fixture.manager.agentRecords.isResuming(agentID) }
  }

  /// Rule 1: a closed pane, or an agent that exits, ends the wait. The next resume opens a pane only
  /// when the process of the first one is gone.
  @Test(arguments: [false, true])
  func theNextResumeAfterAnEndedWaitWaitsForTheProcess(paneStays: Bool) async throws {
    let fixture = try RecordFixture()
    let process = try StoppableProcess()
    defer { process.end() }
    let waiting = try await timedOut(fixture)
    let (agentID, pane) = (waiting.agentID, waiting.pane)
    fixture.manager.agentRecords.noteProcesses([.local(process.pid)], surfaceID: pane)
    let book = fixture.manager.agentRecords
    // While it waits, the person can find the agent.
    #expect(try book.goneRecords()?.map(\.id) == [agentID])

    if paneStays {
      fixture.endAgent(in: pane)
    } else {
      #expect(fixture.state.closeSurface(id: pane, confirmation: .skip))
    }
    #expect(!book.isResuming(agentID))
    let early = await waiting.handler.handle(envelope: RecordFixture.resume(agentID, timeout: 1))
    #expect(try details(early).reason == "live")
    #expect(try details(early).pid == process.pid)
    #expect(fixture.launchedPanes == [pane])

    process.end()
    let next = fixture.resumeHandler(profile: fixture.profile()) { fixture.reportExactSession("S1", in: $0) }
    #expect(await next.handle(envelope: RecordFixture.resume(agentID, timeout: 1)).ok)
    #expect(fixture.launchedPanes.count == 2)
  }

  /// Rule 1: the first report of a pane can have both the session and the process. When the store refuses the
  /// resume, the process still owns the session.
  @Test func aRefusedConfirmationKeepsTheProcessOfTheReport() async throws {
    let fixture = try RecordFixture()
    let process = try StoppableProcess()
    defer { process.end() }
    let waiting = try await timedOut(fixture)
    let (agentID, pane) = (waiting.agentID, waiting.pane)
    try fixture.execute(
      """
      CREATE TRIGGER refuse BEFORE INSERT ON events WHEN NEW.kind = 'agent.resumed'
      BEGIN SELECT RAISE(ABORT, 'failed'); END
      """)
    var state = PaneAgentState(detectedAgent: .claude)
    state.agentProcess = .local(process.pid)
    fixture.state.surfaceAgentStates[pane] = state
    fixture.reportExactSession("S1", in: pane)
    #expect(try fixture.owner.agent(id: agentID)?.state == .gone)
    #expect(!fixture.manager.agentRecords.isResuming(agentID))
    try fixture.execute("DROP TRIGGER refuse")

    let refused = await waiting.handler.handle(envelope: RecordFixture.resume(agentID, timeout: 1))
    #expect(try details(refused).reason == "live")
    #expect(try details(refused).pid == process.pid)
    #expect(fixture.launchedPanes == [pane])
  }

  /// The calls that wait together share the attempts to move a dispatch: three calls that wake up at the same
  /// time do not use them up at once, and the end of the first call does not stop the next attempt.
  @Test(arguments: [false, true])
  func callsThatWaitTogetherMoveADispatchOnce(firstCallEnds: Bool) async throws {
    let clock = TestClock()
    let fixture = try RecordFixture(clock: clock)
    let first = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: first))
    fixture.reportExactSession("S1", in: first)
    let task = try fixture.dispatch("review", to: first)
    fixture.endAgent(in: first)
    await RecordFixture.settle(clock)
    let handlerClock = TestClock()
    let handler = fixture.resumeHandler(profile: fixture.profile(), clock: handlerClock)
    let opening = Task { await handler.handle(envelope: RecordFixture.resume(agentID)) }
    await waitUntil { fixture.launchedPanes.count == 1 }
    let joined = (0..<2).map { _ in Task { await handler.handle(envelope: RecordFixture.resume(agentID)) } }
    for _ in 0..<20 { await Task.yield() }
    try fixture.execute(
      """
      CREATE TRIGGER refuse BEFORE INSERT ON events WHEN NEW.kind = 'dispatch.resumed'
      BEGIN SELECT RAISE(ABORT, 'failed'); END
      """)
    let pane = try #require(fixture.launchedPanes.first)
    fixture.reportExactSession("S1", in: pane)
    await handlerClock.advance(by: .milliseconds(200))
    for _ in 0..<20 { await Task.yield() }
    #expect(try fixture.owner.dispatch(id: task)?.record.state == .interrupted)
    try fixture.execute("DROP TRIGGER refuse")
    if firstCallEnds {
      opening.cancel()
      #expect(await !opening.value.ok)
    }

    for call in firstCallEnds ? joined : [opening] + joined {
      let response = try #require(await advance(handlerClock, by: .milliseconds(200), until: call))
      #expect(response.ok)
      #expect(try response.data?.decode(as: AgentsResumePayload.self).dispatchIDs == [task])
    }
    #expect(try fixture.dispatchEvents(task).filter { $0[0] == "dispatch.resumed" }.count == 1)
    #expect(fixture.launchedPanes == [pane])
  }

  enum SuspensionObserver: CaseIterable {
    case detector, deadline, retry
  }

  @Test(arguments: SuspensionObserver.allCases)
  func suspensionDuringTheCallReportsTheOpenPaneAndProcess(firstObserver: SuspensionObserver) async throws {
    let settleClock = TestClock()
    let fixture = try RecordFixture(clock: settleClock)
    let process = try StoppableProcess()
    defer { process.end() }
    let first = try fixture.launch()
    let agentID = try #require(fixture.manager.agentRecords.agentID(surfaceID: first))
    fixture.reportExactSession("S1", in: first)
    let task = try fixture.dispatch("Review the change", to: first)
    fixture.endAgent(in: first)
    await RecordFixture.settle(settleClock)
    #expect(try fixture.owner.dispatch(id: task)?.record.state == .interrupted)
    let clock = TestClock()
    let handler = fixture.resumeHandler(profile: fixture.profile(), clock: clock)
    let call = Task { await handler.handle(envelope: RecordFixture.resume(agentID, timeout: 1)) }
    await waitUntil { fixture.launchedPanes.count == 1 }
    let pane = try #require(fixture.launchedPanes.first)
    fixture.manager.agentRecords.noteProcesses([.local(process.pid)], surfaceID: pane)
    await process.suspend()
    switch firstObserver {
    case .detector:
      fixture.endAgent(in: pane)
    case .deadline:
      break
    case .retry:
      let refused = await handler.handle(envelope: RecordFixture.resume(agentID, timeout: 1))
      #expect(refused.error?.code == CLIErrorCode.agentResumeRefused)
      #expect(try details(refused).pid == process.pid)
    }

    let response = try #require(await advance(clock, by: .milliseconds(200), until: call))
    #expect(response.error?.code == CLIErrorCode.agentResumeFailed)
    let info = try details(response)
    #expect(info.cause == "suspended")
    #expect(info.pane?.id == pane.uuidString)
    #expect(info.pid == process.pid)
    #expect(response.error?.message.contains("PID \(process.pid)") == true)
    #expect(response.error?.message.contains("is suspended") == true)
    #expect(response.error?.message.contains("fg") == true)

    #expect(!fixture.manager.agentRecords.isResuming(agentID))
    let retry = await handler.handle(envelope: RecordFixture.resume(agentID, timeout: 1))
    #expect(retry.error?.code == CLIErrorCode.agentResumeRefused)
    #expect(try details(retry).reason == "live")
    #expect(try details(retry).pid == process.pid)
    #expect(fixture.launchedPanes == [pane])

    // A fast fg can beat the detector. Neither kind of late report can restore the record.
    process.resume()
    fixture.reportExactSession("S1", in: pane)
    fixture.manager.agentRecords.hookReported(sessionID: "S1", surfaceID: pane)
    #expect(fixture.manager.agentRecords.agentID(surfaceID: pane) == nil)
    #expect(try fixture.owner.agent(id: agentID)?.state == .gone)
    #expect(try fixture.owner.dispatch(id: task)?.record.state == .interrupted)
    #expect(try fixture.events().allSatisfy { $0[0] != "agent.resumed" })
    #expect(try fixture.dispatchEvents(task).allSatisfy { $0[0] != "dispatch.resumed" })
  }

  /// Rule 4: a suspended process is refused at once, also while its resume waits.
  @Test func aSuspendedProcessWinsOverTheWait() async throws {
    let fixture = try RecordFixture()
    let process = try StoppableProcess()
    defer { process.end() }
    let waiting = try await timedOut(fixture)
    let (agentID, pane) = (waiting.agentID, waiting.pane)
    let book = fixture.manager.agentRecords
    book.noteProcesses([.local(process.pid)], surfaceID: pane)
    #expect(try book.suspendedRecords().isEmpty)
    #expect(try book.goneRecords()?.map(\.id) == [agentID])
    await process.suspend()
    // Before the detector sees that the agent left the foreground, and after it.
    for ended in [false, true] {
      if ended { fixture.endAgent(in: pane) }
      let suspended = try book.suspendedRecords()
      #expect(suspended.map { $0.record.id } == [agentID])
      #expect(suspended.map { $0.pid } == [process.pid])
      #expect(try book.goneRecords()?.isEmpty == true)
      let refused = await waiting.handler.handle(envelope: RecordFixture.resume(agentID, timeout: 1))
      #expect(refused.error?.code == CLIErrorCode.agentResumeRefused)
      #expect(try details(refused).reason == "live")
      #expect(try details(refused).pid == process.pid)
      #expect(refused.error?.message.contains("is suspended") == true)
      #expect(!book.isResuming(agentID))
    }
    // `fg` does not give the identity back.
    process.resume()
    fixture.reportExactSession("S1", in: pane)
    #expect(fixture.manager.agentRecords.agentID(surfaceID: pane) == nil)
    #expect(fixture.launchedPanes == [pane])
  }

  /// Rule 3: the store has no trace of the wait, so another instance of the book resumes the record as usual.
  @Test func aWaitIsNotInTheStore() async throws {
    let fixture = try RecordFixture()
    let agentID = try await timedOut(fixture).agentID
    #expect(try fixture.owner.agent(id: agentID)?.state == .gone)
    #expect(try fixture.events().filter { $0[0] == "agent.resumed" }.isEmpty)
    let reopened = AgentRecordBook(store: fixture.owner)
    #expect(try reopened.goneRecords()?.map(\.id) == [agentID])
    #expect(!reopened.isResuming(agentID))
  }

  /// Rule 5: before the first call has a pane, there is nothing to wait for together.
  @Test func aCallBeforeThePaneIsOpenIsRefused() async throws {
    let fixture = try RecordFixture()
    let (agentID, _) = try fixture.goneRecord()
    let clock = TestClock()
    let handler = fixture.resumeHandler(profile: fixture.profile(), clock: clock, agentProcessRuns: { _ in true })
    let call = Task { await handler.handle(envelope: RecordFixture.resume(agentID)) }
    await waitUntil { fixture.manager.agentRecords.isResuming(agentID) }
    let second = await handler.handle(envelope: RecordFixture.resume(agentID))
    #expect(try details(second).reason == "resuming")
    call.cancel()
    _ = await call.value
    #expect(fixture.launchedPanes.isEmpty && !fixture.manager.agentRecords.isResuming(agentID))
  }
}

/// A real child process that stands in for an agent.
private final class StoppableProcess {
  private let process = Process()
  private let input = Pipe()
  var pid: pid_t { process.processIdentifier }

  init() throws {
    process.executableURL = URL(fileURLWithPath: "/bin/cat")
    process.standardInput = input
    process.standardOutput = FileHandle.nullDevice
    try process.run()
  }

  func suspend() async {
    kill(pid, SIGSTOP)
    let generation = ProcessDetection.processStartDate(pid: pid).map { LocalProcessGeneration(pid: pid, startedAt: $0) }
    await waitUntil { generation?.isStopped == true }
  }

  func resume() { kill(pid, SIGCONT) }

  func end() {
    guard process.isRunning else { return }
    kill(pid, SIGKILL)
    process.waitUntilExit()
  }
}
