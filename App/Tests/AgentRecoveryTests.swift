import Clocks
import ConcurrencyExtras
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct AgentRecoveryTests {
  private func assign(_ f: RecordFixture, from giver: UUID, to holder: UUID, notify: Bool = true) throws -> String {
    let book = f.manager.agentRecords
    f.dispatches.liveAgentID = { [weak book] in book?.agentID(surfaceID: $0) }
    return try CoordinationStore.$actor.withValue("pane:" + giver.uuidString) {
      let id = try f.dispatches.issue(taskBody: "review", notify: notify).record.id
      try f.manager.bindAgentDispatch(dispatchID: id, target: f.target(holder))
      return id
    }
  }

  @Test func onlyANewExactSessionChangesTheAssignment() async throws {
    let fixture = try RecordFixture()
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let id = try #require(fixture.manager.agentRecords.agentID(surfaceID: worker))
    let task = try assign(fixture, from: giver, to: worker)
    let book = fixture.manager.agentRecords
    fixture.reportExactSession("S1", in: worker)
    book.hookReported(sessionID: "S1", surfaceID: worker)
    #expect(fixture.dispatches.snapshot(dispatchID: task)?.binding?.task?.assignment == 1)
    book.hookReported(sessionID: "S2", surfaceID: worker)
    fixture.reportExactSession("S1", in: worker)
    book.hookReported(sessionID: "S2", surfaceID: worker)
    #expect(try fixture.owner.agent(id: id)?.sessionID == "S2")
    #expect(try fixture.owner.dispatch(id: task)?.binding?.task?.assignment == 2)
    #expect(fixture.dispatches.snapshot(dispatchID: task)?.binding?.task?.assignment == 2)
    let queue = fixture.manager.heldMessages
    let lines = LockIsolated<[String]>([])
    queue.attempt = { message in
      let text = message.text
      lines.withValue { $0.append(text) }
      return .delivered
    }
    await queue.flushAll()
    #expect(lines.value.count == 1)
    #expect(lines.value.first?.contains("--assignment 2") == true)
  }

  @Test func aFailedRenewalRollsBackTheSessionAndEveryVersion() async throws {
    let fixture = try RecordFixture()
    let giver = try fixture.launch()
    let worker = try fixture.launch()
    let book = fixture.manager.agentRecords
    let id = try #require(book.agentID(surfaceID: worker))
    fixture.reportExactSession("S1", in: worker)
    let task = try assign(fixture, from: giver, to: worker, notify: false)
    try fixture.execute(
      """
      CREATE TRIGGER refuse BEFORE INSERT ON events WHEN NEW.kind = 'dispatch.renewed'
      BEGIN SELECT RAISE(ABORT, 'failed'); END
      """)
    book.hookReported(sessionID: "S2", surfaceID: worker)
    #expect(try fixture.owner.agent(id: id)?.sessionID == "S1")
    #expect(try fixture.owner.dispatch(id: task)?.binding?.task?.assignment == 1)
    #expect(fixture.dispatches.snapshot(dispatchID: task)?.binding?.task?.assignment == 1)
    #expect(!fixture.manager.heldMessages.holds(target: worker.uuidString))
    try fixture.execute("DROP TRIGGER refuse")
    book.hookReported(sessionID: "S2", surfaceID: worker)
    #expect(try fixture.owner.agent(id: id)?.sessionID == "S2")
    #expect(try fixture.owner.dispatch(id: task)?.binding?.task?.assignment == 2)
    #expect(throws: AgentDispatchStoreError.self) {
      try fixture.dispatches.answerTask(id: task, caller: worker, assignment: 1, outcome: .succeeded, summary: "old")
    }
    #expect(fixture.dispatches.awaitsResumedPointer(task, assignment: 2))
    fixture.manager.heldMessages.attempt = { _ in .delivered }
    await fixture.manager.heldMessages.flushAll()
    #expect(!fixture.dispatches.awaitsResumedPointer(task, assignment: 2))
  }
}
