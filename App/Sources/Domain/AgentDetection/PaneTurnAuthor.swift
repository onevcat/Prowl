import Foundation

/// Who gave a pane its present work: the person, or a line that Prowl typed (docs-ai 103.039). It decides if the end of
/// a turn of a Mission member is a reminder for the person.
nonisolated struct PaneTurnAuthor: Equatable, Sendable {
  private(set) var isPerson = false
  /// The ends of turns until which a delivery cannot be the next author. The runtime can keep text that arrives in a
  /// turn for the turn after it, and nothing says which of the two it did.
  private var protectedEnds = 0

  mutating func personSubmitted(isResting: Bool) {
    isPerson = true
    protectedEnds = isResting ? 1 : 2
  }

  mutating func turnEnded() {
    protectedEnds = max(0, protectedEnds - 1)
  }

  /// A delivery in a turn of the person changes nothing: the person still waits for the end of that turn.
  mutating func delivered(isResting: Bool) {
    guard isResting, protectedEnds == 0 else { return }
    isPerson = false
  }
}
