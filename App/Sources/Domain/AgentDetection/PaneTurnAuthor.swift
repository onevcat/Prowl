import Foundation

/// Who gave a pane its present work: the person, or a line that Prowl typed (docs-ai 103.039). It decides if the end of
/// a turn of a Mission member is a reminder for the person.
nonisolated struct PaneTurnAuthor: Equatable, Sendable {
  private(set) var isPerson = false
  /// The ends of turns until which a delivery cannot be the next author. The runtime can keep text that arrives in a
  /// turn for the turn after it, and nothing says which of the two it did.
  private var protectedEnds = 0
  private var isTurnOver = false
  private var text: Text?

  /// The display can miss a short turn, and no hook reports a turn that the person stopped. So both count, and a turn
  /// that both report counts one time.
  private struct Text: Equatable {
    let time: Date
    /// The ends of turns until this text is over.
    var ends: Int
    /// A hook counted since the display went to work, so the display goes to rest for the same turn.
    var hasHook = false
    /// An end that only the display reported until now. A hook that started before it is for the same turn.
    var displayEnd: Date?
  }

  /// The time of the last text of the person that the present turn can answer. `isPerson` stays until the next
  /// delivery, also for a turn that the agent starts by itself. So only this can prove what the person decided.
  var textTime: Date? { text?.time }

  /// Nobody gave the pane the turn that starts now. The end of the last turn still belongs to its author, because an
  /// agent can report it late.
  var isUnknownInNextTurn: Bool { isTurnOver && !isPerson }

  /// `textTime` is nil for a Return with no text that Prowl saw.
  mutating func personSubmitted(isResting: Bool, textTime: Date? = nil) {
    isPerson = true
    isTurnOver = false
    protectedEnds = isResting ? 1 : 2
    if let textTime { text = Text(time: textTime, ends: protectedEnds) }
  }

  /// The line about an open question starts a turn that must not decide about a result with this text.
  mutating func endText() { text = nil }

  /// The display went to work.
  mutating func turnStarted() { text?.hasHook = false }

  /// The display went to rest.
  mutating func turnEnded(at date: Date = .now) {
    protectedEnds = max(0, protectedEnds - 1)
    isTurnOver = true
    guard text?.hasHook == false else { return }
    text?.displayEnd = date
    countEnd()
  }

  /// The runtime reported the end of a turn, one time for each turn. A hook that started before the text is late.
  mutating func hookEndedTurn(startedAt: Date) {
    guard let known = text, startedAt > known.time else { return }
    if let end = known.displayEnd, startedAt <= end {
      text?.displayEnd = nil
      return
    }
    text?.hasHook = true
    countEnd()
  }

  private mutating func countEnd() {
    text?.ends -= 1
    if text?.ends == 0 { text = nil }
  }

  /// A delivery in a turn of the person changes nothing: the person still waits for the end of that turn.
  mutating func delivered(isResting: Bool) {
    guard isResting, protectedEnds == 0 else { return }
    isPerson = false
    isTurnOver = false
  }
}
