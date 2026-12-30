import Foundation
import Testing

@testable import Prowl

struct PaneTurnAuthorTests {
  @Test func aDeliveryStartsNoTurnOfThePerson() {
    var author = PaneTurnAuthor()
    author.delivered(isResting: true)
    #expect(!author.isPerson)
  }

  @Test func theTextOfThePersonCountsAlsoInATurnOfADelivery() {
    for isResting in [true, false] {
      var author = PaneTurnAuthor()
      author.delivered(isResting: true)
      author.personSubmitted(isResting: isResting)
      #expect(author.isPerson)
      author.turnEnded()
      #expect(author.isPerson)
    }
  }

  @Test func aDeliveryInATurnOfThePersonChangesNothing() {
    var author = PaneTurnAuthor()
    author.personSubmitted(isResting: true)
    // Prowl does not see the turn yet, so the pane still looks at rest.
    author.delivered(isResting: true)
    author.delivered(isResting: false)
    #expect(author.isPerson)
    author.turnEnded()
    author.delivered(isResting: true)
    #expect(!author.isPerson)
  }

  @Test func onlyTheTurnThatADeliveryStartedIsItsTurn() {
    var author = PaneTurnAuthor()
    author.delivered(isResting: true)
    #expect(!author.isUnknownInNextTurn)
    author.turnEnded()
    #expect(author.isUnknownInNextTurn)
    author.delivered(isResting: true)
    #expect(!author.isUnknownInNextTurn)
    author.personSubmitted(isResting: true)
    author.turnEnded()
    #expect(!author.isUnknownInNextTurn)
  }

  /// The runtime can keep the text for its next turn, and a delivery can arrive between the two.
  @Test func textInATurnCountsForTheNextTurnToo() {
    var author = PaneTurnAuthor()
    author.personSubmitted(isResting: false)
    author.turnEnded()
    author.delivered(isResting: true)
    #expect(author.isPerson)
    author.turnEnded()
    author.delivered(isResting: true)
    #expect(!author.isPerson)
  }

  // MARK: - The text that a turn can answer

  @Test func theTimeOfTheTextEndsWithItsTurn() {
    let now = Date.now
    var author = PaneTurnAuthor()
    author.personSubmitted(isResting: true, textTime: now)
    author.delivered(isResting: true)
    #expect(author.textTime == now)
    author.turnEnded()
    // The turn is still a turn of the person for a reminder. The agent can start the next one by itself.
    #expect(author.isPerson && author.textTime == nil)
    author.personSubmitted(isResting: true)
    #expect(author.isPerson && author.textTime == nil)
  }

  /// The person answers while the agent still works, and the runtime keeps the text for the next turn.
  @Test func textInATurnIsAlsoTheTextOfTheNextTurn() {
    let now = Date.now
    var author = PaneTurnAuthor()
    author.delivered(isResting: true)
    author.personSubmitted(isResting: false, textTime: now)
    #expect(author.textTime == now)
    author.turnEnded()
    #expect(author.textTime == now)
    author.turnEnded()
    #expect(author.textTime == nil)
  }

  /// The display does not see a very short turn.
  @Test func aHookEndsTheTextOfAShortTurn() {
    let now = Date.now
    var author = PaneTurnAuthor()
    author.personSubmitted(isResting: true, textTime: now)
    // The end of the turn before the text comes late.
    author.hookEndedTurn(startedAt: now - 1)
    #expect(author.textTime == now)
    author.hookEndedTurn(startedAt: now + 1)
    #expect(author.isPerson && author.textTime == nil)
  }

  private enum Signal { case start, rest, hook }

  /// The person types in a turn. The seconds of a hook tell when it started, and it can come late.
  private func hasText(after signals: [(Signal, TimeInterval)]) -> Bool {
    let now = Date.now
    var author = PaneTurnAuthor()
    author.personSubmitted(isResting: false, textTime: now)
    for (signal, seconds) in signals {
      switch signal {
      case .start: author.turnStarted()
      case .rest: author.turnEnded(at: now + seconds)
      case .hook: author.hookEndedTurn(startedAt: now + seconds)
      }
    }
    return author.textTime != nil
  }

  @Test func aTurnThatBothSourcesReportCountsOneTime() {
    #expect(hasText(after: [(.hook, 1), (.rest, 2)]))
    #expect(hasText(after: [(.rest, 2), (.hook, 1)]))
    // The next turn, also from both.
    #expect(!hasText(after: [(.hook, 1), (.rest, 2), (.start, 3), (.hook, 4)]))
    #expect(!hasText(after: [(.rest, 2), (.hook, 1), (.start, 3), (.rest, 5)]))
    // The display does not rest between the two turns.
    #expect(!hasText(after: [(.hook, 1), (.hook, 2)]))
  }

  /// No hook comes for a turn that the person stopped, and the display does not see a short one.
  @Test func eachSourceCanReportADifferentTurn() {
    #expect(!hasText(after: [(.rest, 1), (.hook, 2)]))
    #expect(!hasText(after: [(.hook, 1), (.rest, 2), (.start, 3), (.rest, 4)]))
    #expect(!hasText(after: [(.rest, 1), (.start, 2), (.rest, 3)]))
  }

  @Test func theLastTextCounts() {
    let now = Date.now
    var author = PaneTurnAuthor()
    author.personSubmitted(isResting: true, textTime: now)
    author.personSubmitted(isResting: false, textTime: now + 1)
    #expect(author.textTime == now + 1)
  }
}
