import Testing

@testable import Prowl

struct AgentTurnTrackerTests {
  private enum Step {
    case display(AgentDisplayState, AgentTurnEnd = .finished)
    /// `job` is a background job that still runs when the turn ends.
    case hook(String?, AgentTurnEnd = .finished, job: Bool = false, session: String = "s")
  }

  /// The end that each step counts.
  private func ends(_ steps: Step...) -> [AgentTurnEnd?] {
    var tracker = AgentTurnTracker()
    return steps.map {
      switch $0 {
      case .display(let state, let end): return tracker.displayed(state) { end }
      case .hook(let id, let end, let job, let session):
        guard
          case .counted(let end) = tracker.hookEnded(
            .init(session: session, id: id, hasBackgroundWork: job), end: end)
        else { return nil }
        return end
      }
    }
  }

  @Test(arguments: ["1", nil], [false, true]) func aTurnCountsOnceInBothOrders(id: String?, job: Bool) {
    #expect(ends(.display(.working), .hook(id), .display(.done), .display(.idle)) == [nil, nil, .finished, nil])
    #expect(
      ends(.display(.working), .display(.done), .hook(id, job: job), .display(.idle)) == [nil, .finished, nil, nil])
    // The hook of the first turn arrives after the second one started.
    #expect(
      ends(.display(.working), .display(.done), .display(.working), .hook(id), .display(.done))
        == [nil, .finished, nil, nil, .finished])
  }

  /// Claude Code shows `working` until its background shell ends, usually with one more turn.
  @Test func aTurnBehindABackgroundJobCountsAtItsHook() {
    #expect(
      ends(.display(.working), .hook("1", job: true), .hook("2"), .display(.done))
        == [nil, .finished, nil, .finished])
    #expect(
      ends(.display(.working), .hook("1", job: true), .display(.done), .hook("2"), .hook("2"))
        == [nil, .finished, nil, .finished, nil])
    #expect(
      ends(.display(.working), .hook("1", job: true), .hook("2", job: true), .hook("3"), .display(.done))
        == [nil, .finished, .finished, nil, .finished])
  }

  /// A person stops the job, and no turn follows.
  @Test func theEndOfABackgroundJobIsNotATurn() {
    #expect(ends(.display(.working), .hook("1", job: true), .display(.done)) == [nil, .finished, nil])
    #expect(
      ends(
        .display(.working), .hook("1", job: true), .display(.done), .display(.working), .hook("2", job: true),
        .display(.done), .display(.working), .display(.done))
        == [nil, .finished, nil, nil, .finished, nil, nil, .finished])
  }

  @Test func aRepeatedHookCountsOnceForEachSessionAndTurn() {
    #expect(
      ends(
        .display(.working), .hook("1", job: true), .hook("1", job: true), .hook("2", job: true),
        .hook("1", job: true), .hook("1", job: true, session: "t"))
        == [nil, .finished, nil, .finished, nil, .finished])
  }

  /// A prompt that arrives during a turn can start the next one with no pause on the display.
  @Test func theHookBeforeAQueuedPromptDoesNotCount() {
    #expect(ends(.display(.working), .hook("1"), .display(.done), .hook("2")) == [nil, nil, .finished, nil])
  }

  @Test func onlyRenewedWorkStartsAnotherTurn() {
    #expect(ends(.display(.idle), .display(.done), .hook("1")) == [nil, nil, nil])
    #expect(ends(.display(.blocked), .display(.idle)) == [nil, nil])
  }

  @Test func aPromptLeftWithoutWorkInterruptsTheTurn() {
    #expect(ends(.display(.working), .display(.blocked), .display(.idle)) == [nil, nil, .interrupted])
    #expect(
      ends(.display(.working), .display(.blocked), .display(.working), .display(.done))
        == [nil, nil, nil, .finished])
  }

  @Test func aHookBehindADraftLeavesTheTurnToTheDisplay() {
    #expect(
      ends(.display(.working), .hook("1", .interrupted, job: true), .display(.done)) == [nil, nil, .finished])
    #expect(
      ends(.display(.working), .hook("1", .interrupted, job: true), .display(.done, .interrupted))
        == [nil, nil, .interrupted])
  }

  @Test func aFailedTurnCountsOnceAsFailed() {
    #expect(ends(.display(.working), .hook("1", .failed), .display(.idle, .failed)) == [nil, nil, .failed])
    #expect(ends(.display(.working), .display(.idle, .failed), .hook("1", .failed)) == [nil, .failed, nil])
    #expect(ends(.display(.working), .hook("1", .failed, job: true)) == [nil, .failed])
  }

  @Test func aPaneRestsBehindABackgroundJob() {
    var tracker = AgentTurnTracker()
    #expect(!tracker.isRunning)
    _ = tracker.displayed(.working) { .finished }
    #expect(tracker.isRunning)
    _ = tracker.hookEnded(.init(session: "s", id: "1", hasBackgroundWork: true), end: .finished)
    #expect(!tracker.isRunning)
  }
}
