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
}
