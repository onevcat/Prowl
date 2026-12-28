import Clocks
import Testing

@testable import Prowl

struct MissionOpenWorkTests {
  /// `lead` sends the report, so it works.
  private var quiet: MissionWorkSnapshot {
    .init(
      members: [.init(agentID: "lead", isLead: true, isWorking: true), .init(agentID: "a"), .init(agentID: "b")],
      tasks: [.init(id: "t1", assignment: 1, submission: 1, isSettled: true)])
  }

  @Test func aMissionWithSettledWorkHasNoOpenWork() {
    #expect(MissionOpenWork.list(in: quiet).isEmpty)
    #expect(!MissionOpenWork.endsWithTurns([]))
  }

  @Test func aTaskIsOpenUntilItIsSettled() {
    var mission = quiet
    mission.tasks += [.init(id: "held", assignment: 2), .init(id: "submitted", assignment: 1, submission: 3)]
    #expect(
      MissionOpenWork.list(in: mission) == [
        .task(id: "held", assignment: 2, submission: nil), .task(id: "submitted", assignment: 1, submission: 3),
      ])
  }

  @Test func onlyAQuestionBetweenMembersIsOpenWork() {
    var mission = quiet
    mission.openQuestions = [
      .init(id: "up", asker: "lead", receiver: "parent"), .init(id: "down", asker: "child", receiver: "lead"),
      .init(id: "inside", asker: "a", receiver: "lead"),
    ]
    #expect(MissionOpenWork.list(in: mission) == [.question(id: "inside", receiver: "lead")])
  }

  @Test func anUnreadItemOfEachMemberIsOpenWork() {
    var mission = quiet
    mission.members[0].unreadItemIDs = ["m1"]
    mission.members[2].unreadItemIDs = ["m2", "m3"]
    #expect(
      MissionOpenWork.list(in: mission) == [
        .unread(itemID: "m1", agentID: "lead"), .unread(itemID: "m2", agentID: "b"),
        .unread(itemID: "m3", agentID: "b"),
      ])
  }

  @Test func theTurnOfTheLeadIsNotOpenWorkButItsBackgroundJobIs() {
    var mission = quiet
    mission.members[0].hasBackgroundWork = true
    mission.members[1].isWorking = true
    mission.members[2].hasBackgroundWork = true
    #expect(
      MissionOpenWork.list(in: mission) == [
        .working(agentID: "a"), .background(agentID: "lead"), .background(agentID: "b"),
      ])
  }

  @Test func onlyWorkingMembersAreWorthAWait() {
    var mission = quiet
    mission.members[1].isWorking = true
    mission.members[2].isWorking = true
    #expect(MissionOpenWork.endsWithTurns(MissionOpenWork.list(in: mission)))
    mission.members[2].hasBackgroundWork = true
    #expect(!MissionOpenWork.endsWithTurns(MissionOpenWork.list(in: mission)))
  }

  // MARK: - The wait for the end of a turn

  @MainActor
  @Test func theWaitStopsWhenTheTurnEnds() async throws {
    let clock = TestClock()
    var work = [MissionOpenWork.working(agentID: "dev")]
    let wait = Task { try await MissionOpenWork.afterTurns(clock: clock) { work } }
    await clock.advance(by: .seconds(3))
    work = []
    await clock.advance(by: MissionOpenWork.turnPollInterval)
    #expect(try await wait.value.isEmpty)
  }

  @MainActor
  @Test func theWaitStopsWhenOtherWorkOpens() async throws {
    let clock = TestClock()
    let task = MissionOpenWork.task(id: "t", assignment: 1, submission: nil)
    var work = [MissionOpenWork.working(agentID: "dev")]
    let wait = Task { try await MissionOpenWork.afterTurns(clock: clock) { work } }
    await clock.advance(by: .seconds(3))
    work.append(task)
    await clock.advance(by: MissionOpenWork.turnPollInterval)
    #expect(try await wait.value == [.working(agentID: "dev"), task])
  }

  @MainActor
  @Test func theWaitHasALimit() async throws {
    let clock = TestClock()
    var reads = 0
    let wait = Task {
      try await MissionOpenWork.afterTurns(clock: clock) {
        reads += 1
        return [.working(agentID: "dev")]
      }
    }
    await clock.advance(by: MissionOpenWork.turnTimeout)
    #expect(try await wait.value == [.working(agentID: "dev")])
    #expect(reads == 51)
  }

  @MainActor
  @Test func otherWorkDoesNotWait() async throws {
    for work in [[], [MissionOpenWork.background(agentID: "dev")], [.unread(itemID: "i", agentID: "dev")]] {
      // This clock fails the test when something waits for it.
      #expect(try await MissionOpenWork.afterTurns(clock: UnimplementedClock()) { work } == work)
    }
  }
}
