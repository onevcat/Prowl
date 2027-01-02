import Foundation
import Testing

@testable import Prowl

/// The one turn that can still pass on an answer of the person (docs-ai 103.042).
struct AnswerHandOverTests {
  private let now = Date.now

  private func reminded() -> AnswerHandOver {
    var state = AnswerHandOver()
    state.personSubmitted(textTime: now)
    _ = state.takeText()
    state.delivered()
    state.reminded(of: ["q"], text: now, at: now)
    return state
  }

  @Test func oneTextMakesOneLine() {
    var state = AnswerHandOver()
    #expect(state.takeText() == nil)
    state.personSubmitted(textTime: now)
    state.turnStarted(isTextOver: false)
    state.turnEnded(isTextOver: true)
    #expect(state.takeText() == now && state.takeText() == nil)
    #expect(state.isQueued(now) && !state.permits("q"))
  }

  /// The turn of the text got no end that counts, for example because the person stopped it.
  @Test func theNextTurnForgetsTheTextOfAnEarlierOne() {
    var state = AnswerHandOver()
    state.personSubmitted(textTime: now)
    state.turnStarted(isTextOver: true)
    #expect(state.takeText() == nil)
  }

  @Test func aLateHookTakesNoTextAndEndsNoChance() {
    var state = AnswerHandOver()
    state.personSubmitted(textTime: now)
    #expect(state.takeText(hookStartedAt: now - 1) == nil && state.takeText(hookStartedAt: now) == nil)
    #expect(state.takeText(hookStartedAt: now + 1) == now)
    state = reminded()
    state.hookEndedTurn(startedAt: now - 1, isTextOver: true)
    #expect(state.permits("q"))
    state.hookEndedTurn(startedAt: now + 1, isTextOver: true)
    #expect(!state.permits("q"))
  }

  @Test func onlyTheTurnOfTheLineHasTheChance() {
    #expect(reminded().permits("q") && !reminded().permits("other"))
    let ends: [(inout AnswerHandOver) -> Void] = [
      { $0.turnEnded(isTextOver: true) }, { $0.delivered() }, { $0.personSubmitted(textTime: nil) },
      { $0.personSubmitted(textTime: .now) },
    ]
    for end in ends {
      var state = reminded()
      state.turnStarted(isTextOver: true)
      #expect(state.permits("q"))
      end(&state)
      #expect(!state.permits("q"))
    }
  }

  @Test func newInputEndsAQueuedLineAndADeliveryDoesNot() {
    var state = AnswerHandOver()
    state.personSubmitted(textTime: now)
    _ = state.takeText()
    state.delivered()
    state.turnStarted(isTextOver: true)
    state.turnEnded(isTextOver: true)
    #expect(state.isQueued(now))
    state.personSubmitted(textTime: nil)
    #expect(!state.isQueued(now))
  }

  /// A session that did not see the text, or new input, ended the line between its text and its Enter.
  @Test func aLineThatIsNotQueuedGivesNoChance() {
    var state = AnswerHandOver()
    state.reminded(of: ["q"], text: now)
    #expect(!state.permits("q"))
    state.personSubmitted(textTime: now)
    _ = state.takeText()
    state.personSubmitted(textTime: now + 1)
    state.reminded(of: ["q"], text: now)
    #expect(!state.permits("q") && state.takeText() == now + 1)
  }

  @Test func theLineNamesTheQuestions() {
    let one = AnswerReminder(questions: ["a"], textTime: now).line
    #expect(
      one
        == "[Prowl] Question a is still open. If the person answered it here, pipe their exact words to "
        + "`prowl mission reply a --text - --from-person`. If unrelated, do nothing. If unclear, ask.")
    let two = AnswerReminder(questions: ["a", "b"], textTime: now).line
    #expect(two.contains("Questions a, b are still open") && two.contains("reply <question-id> --text"))
  }
}
