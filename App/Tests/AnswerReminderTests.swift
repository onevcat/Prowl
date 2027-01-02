import Clocks
import ConcurrencyExtras
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The person answers in the pane of the lead, and the lead forgets to pass it on (docs-ai 103.042).
@MainActor
struct AnswerReminderTests {
  private let fixture: RecordFixture
  private let lead: UUID
  private let leadID: String
  private let typed = LockIsolated<[String]>([])

  init() throws {
    fixture = try RecordFixture(clock: TestClock())
    (leadID, lead) = try fixture.launch(process: getpid())
    try AgentRecordTests.makeLead(in: fixture, pane: lead, agentID: leadID)
    setSession("S1")
    // The surface has no screen, so the manager cannot read the composer and takes each end as interrupted. `show`
    // gives the end.
    state.onAgentEntryChanged = { _ in }
    typesLines()
  }

  private var manager: WorktreeTerminalManager { fixture.manager }
  private var queue: HeldMessageQueue { fixture.manager.heldMessages }
  private var store: CoordinationStore { fixture.owner }
  private var state: WorktreeTerminalState { fixture.state }

  // MARK: - The pane

  private func typesLines(_ result: HeldMessageQueue.Attempt = .delivered) {
    queue.attempt = { [typed, queue, state, lead] message in
      guard result == .delivered else { return result }
      let text = message.text
      typed.withValue { $0.append(text) }
      state.noteDelivery(surfaceID: lead)
      queue.paste(for: message).didSubmit()
      return result
    }
  }

  private func setSession(_ id: String) {
    state.surfaceAgentStates[lead]?.session = AgentSession(
      id: id, transcriptPath: nil, source: .processLog, confidence: .exact)
    state.surfaceAgentStates[lead]?.state = .idle
    _ = manager.canReturnTask(
      to: .init(surfaceID: lead, target: TabTarget(from: fixture.target(lead)), evidenceEpoch: UUID()))
  }

  private func show(_ next: AgentRawState, end: AgentTurnEnd = .finished) throws {
    let previous = try #require(state.surfaceAgentStates[lead])
    var new = previous
    new.state = next
    state.commitAgentState(new, previous: previous, surfaceID: lead, tabId: try #require(state.tabID(containing: lead)))
    queue.targetChanged(lead.uuidString, state: next == .working ? .working : next == .blocked ? .blocked : .done) {
      end
    }
  }

  private func type(_ hasText: Bool = true) { state.notePersonSubmit(hadText: hasText, surfaceID: lead) }

  /// The person types, and the lead works and ends its turn.
  private func turn(typing: Bool = true, end: AgentTurnEnd = .finished) async throws {
    if typing { type() }
    try show(.working)
    try show(.idle, end: end)
    await queue.flushAll()
  }

  private var reminders: [String] { typed.value.filter { $0.contains("still open") } }

  // MARK: - The question

  private func ask(_ kind: MissionQuestionKind = .judgment) throws -> String {
    let id = UUID().uuidString
    _ = try store.reportQuestion(id: id, kind: kind, from: (lead, "lead"), taskID: nil, text: "Which one?")
    return id
  }

  private func reply(_ question: String, _ text: String = "Blue", from pane: UUID? = nil) async -> CommandResponse {
    let handler = MissionCommandHandler(
      store: store, flags: FeatureFlags(environment: [:], missionsEnabled: true),
      resolveCaller: { [lead] _ in CallerPane(worktreeID: RecordFixture.worktree.id, surfaceID: pane ?? lead) },
      personText: { [manager] in manager.personTextTime(in: $0) },
      canPassOnAnswer: { [manager] in manager.canPassOnAnswer(to: $0, in: $1) })
    return await handler.handle(
      envelope: .init(
        output: .json, command: .mission(.reply(.init(id: question, text: text, fromPerson: true)))),
      context: .init(callerProcessID: 1))
  }

  private func expectRefused(_ question: String, from pane: UUID? = nil) async throws {
    #expect(await reply(question, from: pane).ok == false)
    #expect(try store.question(id: question).state == .open)
  }

  /// A question whose line was typed just now.
  private func remindedQuestion() async throws -> String {
    let question = try ask()
    try await turn()
    try #require(reminders.count == 1)
    return question
  }

  // MARK: - The reminder

  @Test func theTurnOfTheReminderPassesTheAnswerOn() async throws {
    let question = try ask()
    try await turn()
    #expect(typed.value == [AnswerReminder(questions: [question], textTime: .now).line])
    try show(.working)
    #expect(await reply(question).ok)
    #expect(try store.question(id: question).state == .answered)
    try show(.idle)
    try await turn()
    #expect(reminders.count == 1)
    // The same command again gives its first receipt, and other words do not replace the answer.
    #expect(await reply(question).ok)
    #expect(await reply(question, "Red").error?.message == PersonAnswerRefusal.closed)
  }

  @Test func aTurnWithNoTextOfThePersonMakesNoReminder() async throws {
    _ = try ask()
    try await turn(typing: false)
    type(false)
    try await turn(typing: false)
    #expect(typed.value.isEmpty)
  }

  @Test(arguments: [AgentTurnEnd.interrupted, .failed])
  func onlyANormalEndMakesAReminder(end: AgentTurnEnd) async throws {
    _ = try ask()
    try await turn(end: end)
    // The text does not wait for the end of a later turn.
    try await turn(typing: false)
    #expect(typed.value.isEmpty)
  }

  @Test func textFromBeforeTheQuestionMakesNoReminder() async throws {
    type()
    let question = try ask()
    try await turn(typing: false)
    #expect(typed.value.isEmpty)
    try await expectRefused(question)
  }

  @Test(arguments: [MissionQuestionKind.approval, .returnLimit])
  func aDecisionInTheAppMakesNoReminder(kind: MissionQuestionKind) async throws {
    let question = try ask(kind)
    try await turn()
    #expect(typed.value.isEmpty)
    try await expectRefused(question)
  }

  @Test func aQuestionThatTheLeadPassedUpMakesNoReminder() async throws {
    let question = try ask()
    try store.database.run("UPDATE questions SET parent_id = 'below' WHERE id = ?", [question])
    try await turn()
    #expect(typed.value.isEmpty)
  }

  @Test func oneLineHasAllOpenQuestions() async throws {
    let questions = [try ask(), try ask()]
    try await turn()
    #expect(typed.value == [AnswerReminder(questions: questions, textTime: .now).line])
    try show(.working)
    for question in questions { #expect(await reply(question).ok) }
  }

  @Test func aQuestionGetsThreeRemindersAtMost() async throws {
    let first = try ask()
    for count in [1, 2, 3, 3, 3] {
      try await turn()
      #expect(reminders.count == count)
      // The end of the turn of a reminder makes no next one.
      try await turn(typing: false)
      #expect(reminders.count == count)
    }
    let second = try ask()
    try await turn()
    #expect(reminders.last?.contains(second) == true && reminders.last?.contains(first) == false)
  }

  // MARK: - A line that waits

  @Test func theAnswerInTheAppEndsTheReminder() async throws {
    let question = try ask()
    typesLines(.hold)
    try await turn()
    #expect(await NeedsYouList(store: store).answer(.text(question: question, "Red")) == nil)
    typesLines()
    await queue.flushAll()
    await queue.flushAll()
    #expect(reminders.isEmpty)
  }

  @Test func theAnswerInTheAppAfterTheReminderWins() async throws {
    let question = try await remindedQuestion()
    #expect(await NeedsYouList(store: store).answer(.text(question: question, "Red")) == nil)
    #expect(await reply(question).error?.message == PersonAnswerRefusal.closed)
  }

  @Test(arguments: [false, true])
  func newInputReplacesAReminderThatWaits(hasText: Bool) async throws {
    let question = try ask()
    typesLines(.hold)
    try await turn()
    type(hasText)
    typesLines()
    await queue.flushAll()
    #expect(reminders.isEmpty)
    try await turn(typing: false)
    #expect(reminders.count == (hasText ? 1 : 0))
    if !hasText { try await expectRefused(question) }
  }

  @Test func aReminderWaitsBehindAnOtherLine() async throws {
    let question = try ask()
    typesLines(.hold)
    try store.enqueueInbox(.init(id: "new", kind: .message, sender: "peer", wake: true), for: leadID, body: "new")
    try queue.restoreInbox(leadID, at: lead, moved: [], listsOpenWork: false)
    try await turn()
    typesLines()
    await queue.flush(lead.uuidString)
    #expect(typed.value.count == 2 && typed.value.first == InboxPointer.line(["new"]) && reminders.count == 1)
    #expect(await reply(question).ok)
  }

  @Test func anEnterThatIsNotConfirmedGivesNoChance() async throws {
    let question = try ask()
    typesLines(.discard(cause: HeldMessageQueue.unconfirmedCause))
    try await turn()
    try await expectRefused(question)
    #expect(queue.messages(for: lead.uuidString).isEmpty)
  }

  enum Change: CaseIterable { case session, text, emptyReturn }

  /// Prowl waits for the echo of the line, and then presses Enter.
  @Test(arguments: Change.allCases)
  func aChangeBeforeTheEnterGivesNoChance(change: Change) async throws {
    let question = try ask()
    queue.attempt = { [queue] message in
      let paste = queue.paste(for: message)
      guard queue.isCurrent(message) else { return .hold }
      paste.didInsert()
      switch change {
      case .session: setSession("S2")
      case .text: type()
      case .emptyReturn: type(false)
      }
      #expect(!queue.isCurrent(message))
      state.noteDelivery(surfaceID: lead)
      paste.didSubmit()
      return .delivered
    }
    try await turn()
    #expect(state.answerHandOvers[lead]?.permits(question) != true)
    #expect(!manager.canPassOnAnswer(to: question, in: lead))
  }

  // MARK: - Old input is not for later

  @Test func theChanceEndsWithTheTurnOfTheReminder() async throws {
    let question = try await remindedQuestion()
    try await turn(typing: false)
    try await expectRefused(question)
    try show(.working)
    try await expectRefused(question)
  }

  @Test func theChanceIsOnlyForTheQuestionsOfTheLine() async throws {
    _ = try await remindedQuestion()
    try show(.working)
    try await expectRefused(try ask())
  }

  /// A Return with no text can send an old prompt again. New text has the rules of each text.
  @Test(arguments: [false, true])
  func newInputEndsTheChance(hasText: Bool) async throws {
    let question = try await remindedQuestion()
    type(hasText)
    #expect(!manager.canPassOnAnswer(to: question, in: lead))
    if hasText { #expect(await reply(question).ok) } else { try await expectRefused(question) }
  }

  @Test func anOtherLineEndsTheChance() async throws {
    let question = try await remindedQuestion()
    state.noteDelivery(surfaceID: lead)
    try await expectRefused(question)
  }

  @Test(arguments: [false, true])
  func aNewSessionDoesNotKnowTheAnswer(isReminded: Bool) async throws {
    let question = try ask()
    if isReminded { try await turn() } else { type() }
    setSession("S2")
    if !isReminded { try await turn(typing: false) }
    #expect(reminders.count == (isReminded ? 1 : 0))
    try await expectRefused(question)
  }

  @Test(arguments: [false, true])
  func aClosedPaneLosesTheChanceAlsoAfterAnUndo(isReminded: Bool) async throws {
    let question = try ask()
    if isReminded { try await turn() } else { type() }
    #expect(state.closeSurface(id: lead, confirmation: .skip))
    #expect(manager.undoClose())
    #expect(!manager.canPassOnAnswer(to: question, in: lead) && manager.personTextTime(in: lead) == nil)
    #expect(state.answerHandOvers[lead] == nil && queue.messages(for: lead.uuidString).isEmpty)
  }

  @Test func anOtherPaneHasNoChance() async throws {
    let question = try await remindedQuestion()
    let other = try fixture.launch(process: getpid(), session: "S3")
    try await expectRefused(question, from: other.pane)
    #expect(!manager.canPassOnAnswer(to: question, in: other.pane))
  }

  @Test func anAgentThatEndedLeavesNoChance() async throws {
    let question = try await remindedQuestion()
    fixture.endAgent(in: lead)
    try await expectRefused(question)
  }

  /// Text that came while the lead worked also counts in the next turn. The line must not start that turn for a
  /// decision about a result.
  @Test func theReminderLetsNoOldTextDecideAboutAResult() async throws {
    let question = try ask()
    try show(.working)
    type()
    try show(.idle)
    #expect(manager.personTextTime(in: lead) != nil)
    await queue.flushAll()
    #expect(reminders.count == 1 && manager.personTextTime(in: lead) == nil)
    try show(.working)
    #expect(manager.personTextTime(in: lead) == nil)
    #expect(await reply(question).ok)
  }

  /// The runtime asks if it can run the command.
  @Test func aPromptInTheTurnKeepsTheChance() async throws {
    let question = try await remindedQuestion()
    try show(.working)
    try show(.blocked)
    type(false)
    try show(.working)
    #expect(await reply(question).ok)
  }

  // MARK: - The hook

  private func hook(_ turn: String, _ date: Date, _ end: AgentTurnEnd = .finished) async {
    queue.hookEndedTurn(lead.uuidString, turn: .init(session: "S1", id: turn, hookStartedAt: date), end: end)
    state.noteHookTurnEnd(startedAt: date, surfaceID: lead)
    await queue.flushAll()
  }

  @Test(arguments: [AgentTurnEnd.finished, .failed])
  func theLateHookOfAnEarlierTurnMakesNoReminder(end: AgentTurnEnd) async throws {
    _ = try ask()
    let start = Date.now
    type()
    await hook("1", start - 1, end)
    #expect(reminders.isEmpty)
    await hook("2", .now + 1)
    #expect(reminders.count == 1)
  }

  /// The display did not show the turn that failed, so only its hook can end the text.
  @Test func theTextOfAShortTurnThatFailedIsNotForTheNextOne() async throws {
    let question = try ask()
    type()
    await hook("1", .now + 1, .failed)
    await hook("2", .now + 2)
    #expect(typed.value.isEmpty)
    try await expectRefused(question)
  }

  /// No hook reports a turn that the person stopped. A later one that the display does not show must not take its text.
  @Test(arguments: [false, true])
  func aHookAfterTheEndOnTheDisplayIsForALaterTurn(isSameTurn: Bool) async throws {
    _ = try ask()
    type()
    try show(.working)
    let start = Date.now
    try show(.idle, end: .interrupted)
    await hook("1", isSameTurn ? start : .now + 1)
    #expect(reminders.count == (isSameTurn ? 1 : 0))
  }
}
