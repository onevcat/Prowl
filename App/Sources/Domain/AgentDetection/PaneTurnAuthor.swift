import Foundation

/// Who gave a pane its present work: the person, or a line that Prowl typed (docs-ai 103.039). It decides if the end of
/// a turn of a Mission member is a reminder for the person.
nonisolated struct PaneTurnAuthor: Equatable, Sendable {
  private(set) var isPerson = false
  /// The ends of turns until which a delivery cannot be the next author. The runtime can keep text that arrives in a
  /// turn for the turn after it, and nothing says which of the two it did.
  private var protectedEnds = 0
  private var isTurnOver = false
  /// The time of the last text of the person that the present turn can answer. `isPerson` stays until the next
  /// delivery, also for a turn that the agent starts by itself. So only this can prove what the person decided.
  private(set) var textTime: Date?

  /// Nobody gave the pane the turn that starts now. The end of the last turn still belongs to its author, because an
  /// agent can report it late.
  var isUnknownInNextTurn: Bool { isTurnOver && !isPerson }

  /// `textTime` is nil for a Return with no text that Prowl saw.
  mutating func personSubmitted(isResting: Bool, textTime: Date? = nil) {
    isPerson = true
    isTurnOver = false
    protectedEnds = isResting ? 1 : 2
    if let textTime { self.textTime = textTime }
  }

  mutating func turnEnded() {
    protectedEnds = max(0, protectedEnds - 1)
    if protectedEnds == 0 { textTime = nil }
    isTurnOver = true
  }

  /// A delivery in a turn of the person changes nothing: the person still waits for the end of that turn.
  mutating func delivered(isResting: Bool) {
    guard isResting, protectedEnds == 0 else { return }
    isPerson = false
    isTurnOver = false
  }
}
