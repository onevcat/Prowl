import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The person answers a question in the pane of the lead that asked, and the lead passes it on (docs-ai 103.042).
@MainActor
struct PersonAnswerTests {
  private let team: MissionTeamFixture
  private let mission: String
  private let lead: UUID
  private let answer = "Use the second one.\nAnd remove the logs too."

  init() async throws {
    let fixture = try MissionTeamFixture()
    team = fixture
    mission = try await fixture.start(from: fixture.person, brief: "Ship it").mission.id
    lead = try fixture.pane(of: "lead", in: mission)
  }

  private func ask(approval: Bool = false, from pane: UUID? = nil) async throws -> MissionMessagePayload {
    try await team.run(
      .message(.init(kind: .question, approval: approval, text: "Which one?")), from: pane ?? lead
    ).get(MissionMessagePayload.self)
  }

  private func askPerson(approval: Bool = false) async throws -> String {
    try #require(try await ask(approval: approval).question?.id)
  }

  private func reply(
    _ question: String, _ text: String? = nil, fromPerson: Bool? = true, pane: UUID? = nil
  ) async -> CommandResponse {
    await team.run(.reply(.init(id: question, text: text ?? answer, fromPerson: fromPerson)), from: pane ?? lead)
  }

  private func expectOpen(_ question: String, _ response: CommandResponse, _ message: String) throws {
    #expect(response.error?.code == CLIErrorCode.missionNotPermitted)
    #expect(response.error?.message == message)
    #expect(try team.store.question(id: question).state == .open)
    #expect(try team.store.needsYou().contains { $0.id == question })
  }

  /// The answers in the inbox of the lead, also the ones that it read.
  private func replies() throws -> [InboxItem] {
    try team.store.database.run("SELECT header FROM inbox_items WHERE agent_id = 'lead' ORDER BY rowid")
      .map { try JSONDecoder().decode(InboxItem.self, from: Data($0[0].utf8)) }.filter { $0.kind == .reply }
  }

  private func actors(of question: String) throws -> [String] {
    try team.store.database.run(
      "SELECT actor FROM events WHERE record_id = ? AND kind = 'question.answered'", [question]
    ).map { $0[0] }
  }

  @Test func theLeadPassesOnTheAnswer() async throws {
    let asked = try await ask()
    let question = try #require(asked.question?.id)
    #expect(asked.personAnswersIn == .pane)
    #expect(try team.store.needsYou().map(\.id) == [question])
    let lines = team.typed.count
    team.personText[lead] = .now
    #expect(try await reply(question).get(QuestionReceipt.self).state == .answered)
    #expect(try team.store.needsYou().isEmpty)
    #expect(try actors(of: question) == ["person via pane:\(lead.uuidString)"])
    // The lead knows the answer, so nothing wakes it, and its result is not refused for an unread item.
    await team.queue.flushAll()
    #expect(team.typed.count == lines)
    #expect(try team.store.unreadInbox(for: "lead").isEmpty)
    let item = try #require(try replies().first)
    #expect(item.state == .read && !item.wake && item.sender == "person" && item.senderAgentID == nil)
    #expect(try team.store.readInbox(id: item.id, for: "lead")?.body == answer)
    // The receipt can get lost, and then the turn can be over.
    team.personText = [:]
    #expect(try await reply(question).get(QuestionReceipt.self).state == .answered)
    #expect(try replies().count == 1)
    #expect(await reply(question, "Use the first one.").error?.message == PersonAnswerRefusal.closed)
  }

  @Test func textFromBeforeTheQuestionIsNoAnswer() async throws {
    team.personText[lead] = .now
    let question = try await askPerson()
    try expectOpen(question, await reply(question), PersonAnswerRefusal.earlyText)
    team.personText = [UUID(): .now]
    try expectOpen(question, await reply(question), PersonAnswerRefusal.noText)
  }

  @Test func theLeadMustSayThatThePersonAnswered() async throws {
    let question = try await askPerson()
    team.personText[lead] = .now
    let error = await reply(question, fromPerson: nil).error
    #expect(error?.code == CLIErrorCode.missionBoundary && error?.message.contains("--from-person") == true)
    #expect(try team.store.question(id: question).state == .open)
  }

  @Test func onlyTheLeadThatAskedPassesOnTheAnswer() async throws {
    _ = try await team.assignTask("dev", "Write it", from: lead)
    let dev = try team.pane(of: "dev-1", in: mission)
    let outsider = try team.openAgent("outsider")
    let question = try await askPerson()
    let shell = team.openShell(by: lead)
    for pane in [dev, outsider, shell, team.person] {
      team.personText[pane] = .now
      #expect(await reply(question, pane: pane).ok == false)
    }
    #expect(try team.store.question(id: question).state == .open)
    #expect(await reply(question, pane: dev).error?.message == PersonAnswerRefusal.notAsker)
    let child = try await team.start(from: lead, place: .new(.init(repository: "repo")), brief: "Part")
    let otherLead = try team.pane(of: "lead", in: child.mission.id)
    team.personText[otherLead] = .now
    try expectOpen(question, await reply(question, pane: otherLead), PersonAnswerRefusal.notAsker)
    team.personText[lead] = .now
    #expect(await reply("x").error?.code == CLIErrorCode.inboxNotFound)
  }

  @Test func anApprovalComesOnlyFromTheApp() async throws {
    let asked = try await ask(approval: true)
    let question = try #require(asked.question?.id)
    #expect(asked.personAnswersIn == .app)
    team.personText[lead] = .now
    try expectOpen(question, await reply(question, "Approved."), PersonAnswerRefusal.onlyInApp)
  }

  @Test func theReturnLimitIsDecidedOnlyInTheApp() async throws {
    let task = try await team.assignTask("dev", "Write it", from: lead)
    let dev = try team.pane(of: "dev-1", in: mission)
    for number in 1...3 {
      let done = TaskInput(action: .done, id: task, assignment: number, summary: "Try \(number)")
      #expect(await team.run(done, from: dev).ok)
      try await team.decide(.return, task, assignment: number, submission: number, from: lead)
    }
    let question = try #require(try team.store.needsYou().first)
    #expect(question.kind == .question(.returnLimit))
    team.personText[lead] = .now
    try expectOpen(question.id, await reply(question.id, "Once more"), PersonAnswerRefusal.onlyInApp)
  }

  /// The app and the pane can both get the answer. The first one counts.
  @Test func theAnswerInTheAppStays() async throws {
    let question = try await askPerson()
    let list = NeedsYouList(store: team.store)
    #expect(await list.answer(.text(question: question, "Use the first one.")) == nil)
    team.personText[lead] = .now
    let error = await reply(question).error
    #expect(error?.code == CLIErrorCode.missionNotPermitted && error?.message == PersonAnswerRefusal.closed)
    #expect(try actors(of: question) == ["person"])
    let unread = try team.store.unreadInbox(for: "lead").filter { $0.kind == .reply }
    #expect(try unread.map { try team.store.readInbox(id: $0.id, for: "lead")?.body } == ["Use the first one."])
  }

  @Test func aWithdrawnQuestionGetsNoAnswer() async throws {
    let question = try await askPerson()
    #expect(await team.run(.message(.init(question: .withdraw(id: question))), from: lead).ok)
    team.personText[lead] = .now
    #expect(await reply(question).error?.message == PersonAnswerRefusal.closed)
    #expect(try replies().isEmpty)
  }

  /// The person answers in the pane of the parent agent, and that agent answers its lead as always.
  @Test func theReplyOfTheParentEndsTheQuestionThatItPassedUp() async throws {
    let child = try await team.start(from: lead, place: .new(.init(repository: "repo")), brief: "Part")
    let childLead = try team.pane(of: "lead", in: child.mission.id)
    let asked = try await ask(from: childLead)
    let question = try #require(asked.question?.id)
    #expect(asked.personAnswersIn == nil)
    team.personText[childLead] = .now
    let refused = await reply(question, pane: childLead).error
    #expect(refused?.code == CLIErrorCode.missionNotPermitted)
    let name = try #require(try team.store.mission(id: mission)?.name)
    #expect(refused?.message == PersonAnswerRefusal.agentReceiver("The lead of the Mission “\(name)”"))
    #expect(await team.run(.message(.init(question: .forward(id: question))), from: lead).ok)
    #expect(try team.store.needsYou().count == 1)
    #expect(await reply(question, fromPerson: nil).ok)
    #expect(try team.store.needsYou().isEmpty)
  }

  @Test func theCardSaysWhereThePersonAnswers() async throws {
    let text = try await team.run(.card, from: lead).get(MissionCardPayload.self).text
    #expect(text.contains("prowl mission reply <question-id> --text - --from-person"))
    #expect(text.contains("exact words") && text.contains("approves only in the app"))
    let child = try await team.start(from: lead, place: .new(.init(repository: "repo")), brief: "Part")
    let childLead = try team.pane(of: "lead", in: child.mission.id)
    let childText = try await team.run(.card, from: childLead).get(MissionCardPayload.self).text
    #expect(!childText.contains("--from-person") && childText.contains("approves only in the app"))
  }
}
