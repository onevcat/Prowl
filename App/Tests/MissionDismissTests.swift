import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// `mission dismiss` and `task move --to <seat or member>` (docs-ai 103.034).
@MainActor
struct MissionDismissTests {
  let team: MissionTeamFixture
  let parent: UUID

  init() throws {
    team = try MissionTeamFixture()
    parent = try team.openAgent("root")
  }

  private struct Setup {
    let mission: String
    let lead: UUID
    let dev: UUID
    let task: String
  }

  /// A team whose seat `dev` has one member with one task.
  private func start() async throws -> Setup {
    let mission = try await team.start(from: parent).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    let task = try await team.assignTask("dev", "One", from: lead)
    return Setup(mission: mission, lead: lead, dev: try team.pane(of: "dev-1", in: mission), task: task)
  }

  private func dismiss(_ member: String, force: Bool = false, from pane: UUID) async throws -> MissionDismissPayload {
    try await team.run(.dismiss(.init(member: member, force: force)), from: pane).get(MissionDismissPayload.self)
  }

  private func refusal(_ member: String, from pane: UUID) async -> CommandError? {
    await team.run(.dismiss(.init(member: member)), from: pane).error
  }

  private func openWork(_ error: CommandError?) throws -> [MissionOpenWorkItem] {
    try #require(error?.code == CLIErrorCode.missionOpenWork, "\(error?.code ?? "no error")")
    return try #require(try error?.details?.decode(as: [String: [MissionOpenWorkItem]].self)["open_work"])
  }

  private func state(of member: String, in mission: String) throws -> MissionMemberState? {
    try team.store.missionMembers(of: mission).first { $0.name == member }?.state
  }

  private func submit(_ task: String, from pane: UUID, assignment: Int = 1) async {
    let input = TaskInput(action: .done, id: task, assignment: assignment, summary: "ok")
    #expect(await team.run(input, from: pane).error == nil)
  }

  private func move(_ task: String, to destination: String, submission: Int? = nil, from pane: UUID) async
    -> CommandError?
  {
    let input = TaskInput(action: .move, id: task, assignment: 1, submission: submission, destination: destination)
    return await team.run(input, from: pane).error
  }

  // MARK: - Dismiss

  @Test func aPauseAllowsDismissalButNotAReplacementOrLateDelivery() async throws {
    let setup = try await start()
    try team.store.setPaused(true, missionID: setup.mission)
    let held = try await team.assign("dev-1", "Two", from: setup.lead)
    #expect(held.status == .queued)
    let next = MissionAssignInput(target: "dev-1", prompt: "Replace", session: .new)
    #expect(await team.run(.assign(next), from: setup.lead).error?.code == CLIErrorCode.missionStateConflict)
    #expect(team.openPanes.contains(setup.dev))
    let dismissed = try await dismiss("dev-1", force: true, from: setup.lead)
    let task = try #require(held.task)
    #expect(Set(dismissed.cancelled) == [setup.task, task])
    #expect(try state(of: "dev-1", in: setup.mission) == .dismissed)
    try team.store.setPaused(false, missionID: setup.mission)
    await team.queue.flushAll()
    #expect(!team.typed.contains { $0.pane == setup.dev })
  }

  @Test func aMemberWithOpenWorkStays() async throws {
    let setup = try await start()
    let (mission, lead) = (setup.mission, setup.lead)
    let (dev, task) = (setup.dev, setup.task)
    let question = UUID().uuidString
    _ = try team.store.ask(id: question, from: (lead, "lead"), to: try owner(dev), taskID: nil, text: "Why?")
    team.working = [dev]
    let error = await refusal("dev-1", from: lead)
    #expect(
      try openWork(error) == [
        .init(kind: .task, id: task, assignment: 1), .init(kind: .question, member: "dev-1", id: question),
        .init(kind: .working, member: "dev-1"),
      ])
    #expect(error?.message.contains("--force") == true)
    #expect(try state(of: "dev-1", in: mission) == .live && team.openPanes.contains(dev))
    #expect(try team.store.question(id: question).state == .open)
  }

  @Test(arguments: [true, false])
  func forceEndsAllWork(isLive: Bool) async throws {
    let setup = try await start()
    let (mission, lead) = (setup.mission, setup.lead)
    let (dev, task) = (setup.dev, setup.task)
    let agent = try owner(dev)
    let (asked, own) = (UUID().uuidString, UUID().uuidString)
    _ = try team.store.ask(id: asked, from: (lead, "lead"), to: agent, taskID: task, text: "Why?")
    _ = try team.store.ask(id: own, from: (dev, "dev-1"), to: try owner(lead), taskID: nil, text: "How?")
    team.working = [dev]
    if !isLive { team.close(dev) }
    let result = try await dismiss("dev-1", force: true, from: lead)
    #expect(result.cancelled == [task] && result.unanswered == [asked] && !result.replayed && result.warnings.isEmpty)
    #expect(try state(of: "dev-1", in: mission) == .dismissed && !team.openPanes.contains(dev))
    #expect(try team.tasks(mission).last?.decision == .cancelled)
    #expect(try team.store.question(id: asked).state == .noAnswer)
    #expect(try team.store.question(id: own).state == .withdrawn)
    #expect(try team.store.unreadInbox(for: try owner(lead)).contains { $0.kind == .noAnswer })
    #expect(try team.log(mission).last == "member.dismissed")
    // No command opens the task again.
    #expect(await move(task, to: lead.uuidString, from: lead) != nil)
    let back = try await team.reopen("dev-1", .resume, "Two", from: lead)
    #expect(back.continued.isEmpty && back.task != nil)
  }

  @Test func aSubmissionDoesNotKeepTheMember() async throws {
    let setup = try await start()
    let (mission, lead) = (setup.mission, setup.lead)
    let (dev, task) = (setup.dev, setup.task)
    await submit(task, from: dev)
    #expect(try await dismiss("dev-1", from: lead).cancelled.isEmpty)
    #expect(try !team.store.unreadInbox(for: "lead").contains { $0.kind == .memberGone })
    #expect(try await dismiss("dev-1", from: lead).replayed)
    let before = try team.tasks(mission)
    let back = TaskInput(action: .return, id: task, assignment: 1, submission: 1, reason: "Add a test")
    let error = await team.run(back, from: lead).error
    #expect(
      error?.code == CLIErrorCode.taskHolderGone
        && error?.message.contains(
          "prowl task move \(task) --assignment 1 --submission 1 --to <member>") == true
    )
    #expect(error?.message.hasSuffix("prowl task cancel \(task) --assignment 1 --submission 1") == true)
    #expect(try team.tasks(mission) == before)
    // One more member of the seat takes the submission.
    #expect(try await team.assign("dev", "Two", from: lead).member == "dev-2")
    #expect(await move(task, to: "dev", submission: 1, from: lead) == nil)
    #expect(try team.tasks(mission).first { $0.id == task }?.member == "dev-2")
  }

  /// The refused return names the command that brings the member back, and then it works.
  @Test(arguments: [MissionAssignInput.Session.resume, .new], [true, false])
  func aReturnGoesToTheNewPaneOfTheMember(session: MissionAssignInput.Session, isDismissed: Bool) async throws {
    let setup = try await start()
    let (mission, lead, task) = (setup.mission, setup.lead, setup.task)
    await submit(task, from: setup.dev)
    if isDismissed { _ = try await dismiss("dev-1", from: lead) } else { team.close(setup.dev) }
    let submitted = try team.tasks(mission)
    #expect(try await team.reopen("dev-1", session, from: lead).continued.isEmpty)
    let pane = try team.pane(of: "dev-1", in: mission)
    // The session alone changes nothing: the lead can still accept.
    #expect(pane != setup.dev)
    #expect(try team.tasks(mission) == submitted)
    let change = TaskInput(action: .done, id: task, assignment: 1, summary: "Different")
    #expect(await team.run(change, from: pane).error?.code == CLIErrorCode.dispatchSourceMismatch)

    let back = TaskInput(action: .return, id: task, assignment: 1, submission: 1, reason: "Add a test")
    let returned = try await team.run(back, from: lead).get(TaskReadPayload.self)
    #expect(returned.assignment == 2 && returned.target.pane.id == pane.uuidString)
    #expect(try await team.run(back, from: lead).get(TaskReadPayload.self).replayed == true)
    await team.queue.flushAll()
    #expect(team.typed.filter { $0.pane == pane && $0.line.contains("\(task) --assignment 2") }.count == 1)
    let read = try await team.run(TaskInput(action: .read, id: task), from: pane).get(TaskReadPayload.self)
    #expect(read.reason == "Add a test")
    await submit(task, from: pane, assignment: 2)
    try await team.decide(.accept, task, assignment: 2, submission: 2, from: lead)
    #expect(try team.tasks(mission).first { $0.id == task }?.decision == .accepted)
  }

  @Test func theLeadAcceptsASubmissionOfAMemberThatCameBack() async throws {
    let setup = try await start()
    await submit(setup.task, from: setup.dev)
    _ = try await dismiss("dev-1", from: setup.lead)
    _ = try await team.reopen("dev-1", .resume, from: setup.lead)
    try await team.decide(.accept, setup.task, assignment: 1, submission: 1, from: setup.lead)
  }

  @Test func aTaskOutsideMissionsStaysWithItsPane() async throws {
    let giver = try team.openAgent("giver")
    let pane = try team.openAgent("holder")
    let task = try team.holdTask(in: pane, from: giver)
    await submit(task, from: pane)
    team.close(pane)
    try team.restart("holder", in: UUID())
    let before = team.dispatches.snapshot(dispatchID: task)
    let back = TaskInput(action: .return, id: task, assignment: 1, submission: 1, reason: "Add a test")
    #expect(await team.run(back, from: giver).error?.code == CLIErrorCode.taskHolderGone)
    #expect(before != nil && team.dispatches.snapshot(dispatchID: task) == before)
  }

  @Test(arguments: [true, false])
  func aRefusedReturnKeepsTheSubmission(isFull: Bool) async throws {
    let setup = try await start()
    let (mission, lead, task) = (setup.mission, setup.lead, setup.task)
    await submit(task, from: setup.dev)
    _ = try await dismiss("dev-1", from: lead)
    team.isWaitingForAgent = !isFull
    _ = await team.run(.assign(.init(target: "dev-1", session: .resume)), from: lead)
    let pane = try team.pane(of: "dev-1", in: mission)
    if isFull {
      for index in 0..<HeldMessageQueue.capacityPerTarget {
        try team.queue.enqueue(.init(id: "\(index)", sender: "x", target: pane.uuidString, text: "x"))
      }
    }
    let before = try team.tasks(mission)
    let back = TaskInput(action: .return, id: task, assignment: 1, submission: 1, reason: "Add a test")
    let error = await team.run(back, from: lead).error
    #expect(error?.code == (isFull ? CLIErrorCode.messageQueueFull : CLIErrorCode.taskHolderGone))
    #expect(isFull || error?.message.contains("no confirmed session") == true)
    #expect(try team.tasks(mission) == before)
  }

  /// After its submission a member can wait for a permission in the same turn, or have a background job.
  @Test(arguments: [MissionOpenWorkItem.Kind.working, .background], [true, false])
  func workAfterTheSubmissionKeepsTheMember(kind: MissionOpenWorkItem.Kind, force: Bool) async throws {
    let setup = try await start()
    let (lead, dev) = (setup.lead, setup.dev)
    await submit(setup.task, from: dev)
    if kind == .working { team.working = [dev] } else { team.background = [dev] }
    #expect(try openWork(await refusal("dev-1", from: lead)) == [.init(kind: kind, member: "dev-1")])
    let new = await team.run(.assign(.init(target: "dev-1", prompt: "Two", session: .new)), from: lead)
    #expect(new.error?.code == CLIErrorCode.missionMemberUnavailable && team.openPanes.contains(dev))
    if !force { (team.working, team.background) = ([], []) }
    _ = try await dismiss("dev-1", force: force, from: lead)
    #expect(try state(of: "dev-1", in: setup.mission) == .dismissed && !team.openPanes.contains(dev))
  }

  @Test func aDismissedMemberComesBackOnlyByItsName() async throws {
    let setup = try await start()
    let (mission, lead) = (setup.mission, setup.lead)
    let (dev, task) = (setup.dev, setup.task)
    await submit(task, from: dev)
    try await team.decide(.accept, task, assignment: 1, submission: 1, from: lead)
    _ = try await dismiss("dev-1", from: lead)
    let input = MissionAssignInput(target: "dev-1", prompt: "Two")
    let error = await team.run(.assign(input), from: lead).error
    #expect(error?.code == CLIErrorCode.missionMemberUnavailable && error?.message.contains("dismissed") == true)
    let seat = MissionAssignInput(target: "dev", prompt: "Two", session: .resume)
    #expect(await team.run(.assign(seat), from: lead).error?.code == CLIErrorCode.missionMemberUnavailable)
    // It does not count for the limit, and a failed start does not bring it back.
    for _ in 1..<MissionLimits.members { _ = try await team.reopen("dev", .new, "More", from: lead) }
    let back = MissionAssignInput(target: "dev-1", prompt: "Two", session: .new)
    #expect(await team.run(.assign(back), from: lead).error?.code == CLIErrorCode.missionLimit)
    _ = try await dismiss("dev-2", force: true, from: lead)
    team.fault = .launch
    #expect(await team.run(.assign(back), from: lead).error != nil)
    #expect(try state(of: "dev-1", in: mission) == .dismissed)
    team.fault = nil
    #expect(try await team.reopen("dev-1", .new, "Two", from: lead).session == .new)
    #expect(try state(of: "dev-1", in: mission) == .live)
    team.close(try team.pane(of: "dev-1", in: mission))
    #expect(try state(of: "dev-1", in: mission) == .gone)
    try team.restart()
    #expect(try state(of: "dev-2", in: mission) == .dismissed)
  }

  @Test func onlyTheLeadDismisses() async throws {
    let setup = try await start()
    let (lead, dev) = (setup.lead, setup.dev)
    #expect(await refusal("dev-1", from: dev)?.code == CLIErrorCode.missionNotPermitted)
    #expect(await refusal("dev-1", from: parent)?.code == CLIErrorCode.missionContextRequired)
    #expect(await refusal("dev-1", from: team.person)?.code == CLIErrorCode.missionContextRequired)
    #expect(await refusal("lead", from: lead)?.code == CLIErrorCode.missionNotPermitted)
    let seat = await refusal("dev", from: lead)
    #expect(seat?.code == CLIErrorCode.missionSeatNotFound && seat?.message.contains("dev-1") == true)
  }

  @Test func aParentOfAMissionStaysToDecide() async throws {
    let setup = try await start()
    let (lead, dev) = (setup.lead, setup.dev)
    let task = setup.task
    let child = try await team.start(from: dev, place: .new(.init(repository: "repo")))
    await submit(task, from: dev)
    let brief = try #require(child.brief)
    #expect(
      try openWork(await refusal("dev-1", from: lead)) == [.init(kind: .task, id: brief, assignment: 1)])
    let result = try await dismiss("dev-1", force: true, from: lead)
    #expect(result.cancelled.isEmpty && result.warnings.map(\.code) == ["TASK_WITHOUT_GIVER"])
    #expect(try team.tasks(child.mission.id).first?.decision == nil)
  }

  // MARK: - Move

  @Test func aMoveNamesASeatOrAMember() async throws {
    let setup = try await start()
    let (mission, lead) = (setup.mission, setup.lead)
    let task = setup.task
    #expect(await move(task, to: "dev", from: lead)?.code == CLIErrorCode.missionMemberUnavailable)
    #expect(await move(task, to: "qa", from: lead)?.code == CLIErrorCode.missionSeatNotFound)
    #expect(await move(task, to: "dev-1", from: lead)?.code == CLIErrorCode.invalidArgument)
    for _ in 0..<2 { _ = try await team.reopen("dev", .new, "More", from: lead) }
    let error = await move(task, to: "dev", from: lead)
    #expect(error?.code == CLIErrorCode.targetNotUnique && error?.message.contains("dev-2, dev-3") == true)
    team.close(try team.pane(of: "dev-3", in: mission))
    #expect(await move(task, to: "dev-3", from: lead)?.code == CLIErrorCode.missionMemberUnavailable)
    #expect(await move(task, to: "dev-2", from: lead) == nil)
    #expect(try team.tasks(mission).first { $0.id == task }?.member == "dev-2")
  }

  @Test func aSeatDoesNotMeanAMemberWhoseSessionIsNotConfirmed() async throws {
    let setup = try await start()
    let (mission, lead, task) = (setup.mission, setup.lead, setup.task)
    for _ in 0..<2 { _ = try await team.reopen("dev", .new, "More", from: lead) }
    team.close(try team.pane(of: "dev-3", in: mission))
    team.isWaitingForAgent = true
    _ = await team.run(.assign(.init(target: "dev-3", session: .resume)), from: lead)
    #expect(try state(of: "dev-3", in: mission) == .live)
    #expect(await move(task, to: "dev-3", from: lead)?.code == CLIErrorCode.missionMemberUnavailable)
    #expect(await move(task, to: "dev", from: lead) == nil)
    #expect(try team.tasks(mission).first { $0.id == task }?.member == "dev-2")
  }

  @Test func theSameMoveAgainChangesNothing() async throws {
    let setup = try await start()
    let (mission, lead) = (setup.mission, setup.lead)
    let task = setup.task
    _ = try await team.reopen("dev", .new, "More", from: lead)
    #expect(await move(task, to: "dev", from: lead) == nil)
    let before = try team.tasks(mission)
    // The name means nobody now, but the first command is done.
    team.close(try team.pane(of: "dev-1", in: mission))
    #expect(await move(task, to: "dev", from: lead) == nil)
    #expect(try team.tasks(mission) == before)
  }

  @Test func aNameNeedsAMission() async throws {
    let giver = try team.openAgent("giver")
    let target = TaskAdjudicationTests.binding("holder", surfaceID: try team.openAgent("holder"))
    let task = try CoordinationStore.$actor.withValue("pane:" + giver.uuidString) {
      let id = try team.dispatches.issue(taskBody: "Plain").record.id
      try team.dispatches.bind(dispatchID: id, binding: target)
      return id
    }
    let error = await move(task, to: "dev", from: giver)
    #expect(error?.code == CLIErrorCode.invalidArgument && error?.message.contains("no Mission") == true)
  }

  private func owner(_ pane: UUID) throws -> String { try #require(team.store.inboxOwner(at: pane)) }
}
