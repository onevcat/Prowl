import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The person decides about a result in the pane of the lead, and the lead passes it on (docs-ai 103.042).
@MainActor
struct PersonDecisionTests {
  private let team: MissionTeamFixture
  private let mission: String
  private let brief: String
  private let lead: UUID

  init() async throws {
    let fixture = try MissionTeamFixture()
    let started = try await fixture.start(from: fixture.person, brief: "Ship it")
    team = fixture
    mission = started.mission.id
    brief = try #require(started.brief)
    lead = try fixture.pane(of: "lead", in: started.mission.id)
  }

  private func decide(
    _ action: TaskInput.Action, _ version: Int = 1, task: String? = nil, fromPerson: Bool? = true,
    pane: UUID? = nil
  ) async -> CommandResponse {
    await team.run(
      TaskInput(
        action: action, id: task ?? brief, assignment: version, submission: version,
        reason: action == .return ? "Add a test" : nil, fromPerson: fromPerson),
      from: pane ?? lead)
  }

  private func actors(of kind: String) throws -> [String] {
    try team.store.missionEvents(of: mission, after: 0, limit: 1_000).filter { $0.kind == kind }.map(\.actor)
  }

  private func expectOpen(_ response: CommandResponse, _ message: String) throws {
    #expect(response.error?.code == CLIErrorCode.missionNotPermitted)
    #expect(response.error?.message == message)
    #expect(try team.store.dispatch(id: brief)?.binding?.task?.decision == nil)
    #expect(try team.store.mission(id: mission)?.state == .running)
  }

  @Test func theLeadAcceptsForThePerson() async throws {
    #expect(try await team.report("Shipped", from: lead).personDecides == true)
    #expect(try team.store.needsYou().map(\.kind) == [.result(.succeeded)])
    team.personText[lead] = .now
    let accepted = try await decide(.accept).get(TaskReadPayload.self)
    #expect(accepted.decision == .accepted && accepted.viewer == .holder)
    #expect(try team.store.mission(id: mission)?.state == .completed)
    // The person that decided knows the end.
    #expect(try team.store.mission(id: mission)?.isSeen == true)
    #expect(try team.store.needsYou().isEmpty)
    #expect(try actors(of: "dispatch.accepted") == ["person via pane:\(lead.uuidString)"])
    #expect(try actors(of: "mission.completed") == ["person via pane:\(lead.uuidString)"])
    // The answer can get lost, and then the turn can be over.
    team.personText = [:]
    #expect(try await decide(.accept).get(TaskReadPayload.self).replayed == true)
    #expect(try await team.report("Shipped", from: lead).personDecides == nil)
  }

  @Test func theLeadReturnsForThePersonAndSubmitsAgain() async throws {
    _ = try await team.report("Shipped", from: lead)
    team.personText[lead] = .now
    let returned = try await decide(.return).get(TaskReadPayload.self)
    #expect(returned.state == .pending && returned.assignment == 2 && returned.reason == "Add a test")
    #expect(returned.viewer == .holder)
    #expect(try actors(of: "dispatch.returned") == ["person via pane:\(lead.uuidString)"])
    // The next result in the same turn needs a new message.
    _ = try await team.report("Shipped with a test", from: lead)
    try expectOpen(await decide(.accept, 2), PersonDecisionRefusal.earlyText)
    team.personText[lead] = .now
    #expect(await decide(.accept, 2).ok)
  }

  /// The lead does what the person asks for, but it did not return the result.
  @Test func aNewResultNeedsTheReturnOfTheLastOne() async throws {
    _ = try await team.report("Shipped", from: lead)
    let report = MissionInput.report(.init(kind: .result, outcome: .succeeded, summary: "Shipped with a test"))
    let error = await team.run(report, from: lead).error
    #expect(error?.code == CLIErrorCode.dispatchAlreadyCompleted)
    let command = "prowl task return \(brief) --assignment 1 --submission 1 --reason - --from-person"
    #expect(error?.message.contains(command) == true)
    // A decided result has nothing to return.
    #expect(await decide(.accept, fromPerson: nil, pane: team.person).ok)
    let late = MissionInput.report(
      .init(kind: .result, outcome: .succeeded, summary: "Shipped with a test", task: brief, assignment: 1))
    let lateError = await team.run(late, from: lead).error
    #expect(lateError != nil && lateError?.message.contains("prowl task return") == false)
  }

  /// The person asks for the work, and the lead does it, submits it and accepts it in that turn.
  @Test func aRequestForTheWorkIsNoDecision() async throws {
    team.personText[lead] = .now
    _ = try await team.report("Shipped", from: lead)
    for action in [TaskInput.Action.accept, .return] {
      try expectOpen(await decide(action), PersonDecisionRefusal.earlyText)
    }
  }

  /// A delivery or the agent itself started the turn, or Prowl started again.
  @Test func aTurnWithNoTextOfThePersonIsNoDecision() async throws {
    _ = try await team.report("Shipped", from: lead)
    team.personText[UUID()] = .now
    try expectOpen(await decide(.accept), PersonDecisionRefusal.noText)
  }

  @Test func theLeadMustSayThatThePersonDecided() async throws {
    _ = try await team.report("Shipped", from: lead)
    team.personText[lead] = .now
    let refused = await decide(.accept, fromPerson: nil).error
    #expect(refused?.code == CLIErrorCode.dispatchSourceMismatch)
    #expect(refused?.message == PersonDecisionRefusal.flag)
    // It is not in a shell of the lead either, and the person needs no flag.
    let shell = team.openShell(by: lead)
    #expect(await decide(.accept, pane: shell).ok == false)
    #expect(try actors(of: "dispatch.accepted").isEmpty)
    #expect(await decide(.accept, pane: team.person).ok)
    #expect(try actors(of: "dispatch.accepted") == ["person"])
  }

  @Test func onlyTheLeadPassesOnADecisionAboutItsBrief() async throws {
    let task = try await team.assignTask("dev", "Write it", from: lead)
    let dev = try team.pane(of: "dev-1", in: mission)
    #expect(await team.run(TaskInput(action: .done, id: task, assignment: 1, summary: "Done"), from: dev).ok)
    team.personText = [lead: .now, dev: .now]
    for (id, pane) in [(task, dev), (task, lead), (brief, dev)] {
      try expectOpen(await decide(.accept, task: id, pane: pane), PersonDecisionRefusal.notLead)
    }
  }

  @Test func theResultForAnAgentStaysWithTheAgent() async throws {
    let child = try await team.start(from: lead, place: .new(.init(repository: "repo")), brief: "Part")
    let childLead = try team.pane(of: "lead", in: child.mission.id)
    let task = try #require(child.brief)
    #expect(try await team.report("Part done", from: childLead).personDecides == nil)
    team.personText[childLead] = .now
    let name = try #require(try team.store.mission(id: mission)?.name)
    let message = PersonDecisionRefusal.agentGiver("The lead of the Mission “\(name)”")
    try expectOpen(await decide(.accept, task: task, pane: childLead), message)
    let noFlag = await decide(.accept, task: task, fromPerson: nil, pane: childLead).error
    #expect(noFlag?.code == CLIErrorCode.dispatchSourceMismatch && noFlag?.message == message)
    #expect(await decide(.accept, task: task, fromPerson: nil, pane: lead).ok)
  }

  @Test func theOtherRulesOfAnAcceptStay() async throws {
    let task = try await team.assignTask("dev", "Write it", from: lead)
    _ = try await team.run(
      .report(.init(kind: .result, outcome: .succeeded, summary: "Shipped", force: true)), from: lead
    ).get(MissionReportPayload.self)
    team.personText[lead] = .now
    let open = await decide(.accept).error
    #expect(open?.code == CLIErrorCode.missionOpenWork && open?.message.contains(task) == true)
    #expect(await decide(.accept, 2).error?.code == CLIErrorCode.taskStaleAssignment)
  }

  /// The submission still names the pane before the quit.
  @Test func aLeadWithANewPanePassesOnTheDecision() async throws {
    _ = try await team.report("Shipped", from: lead)
    try team.restart()
    _ = try await team.reopen("lead", .resume, mission: mission, from: team.person)
    let pane = try team.pane(of: "lead", in: mission)
    #expect(pane != lead)
    team.personText[pane] = .now
    #expect(try await decide(.return, pane: pane).get(TaskReadPayload.self).viewer == .holder)
    #expect(try team.store.dispatch(id: brief)?.binding?.surfaceID == pane)
    _ = try await team.report("Shipped again", from: pane)
    team.personText[pane] = .now
    #expect(await decide(.accept, 2, pane: pane).ok)
  }

  @Test func theCardNamesWhoDecides() async throws {
    let text = try await team.run(.card, from: lead).get(MissionCardPayload.self).text
    #expect(text.contains("prowl task accept <id> --assignment <n> --submission <n> --from-person"))
    #expect(text.contains("Never decide for them."))
    let child = try await team.start(from: lead, place: .new(.init(repository: "repo")), brief: "Part")
    let childLead = try team.pane(of: "lead", in: child.mission.id)
    let childText = try await team.run(.card, from: childLead).get(MissionCardPayload.self).text
    #expect(childText.contains("tell them that your parent decides") && !childText.contains("--from-person"))
  }
}
