import Foundation

/// The person typed in a pane, the turn ended, and a question of its agent to the person is still open. Then Prowl
/// types one line, and only the turn that this line starts can still pass the answer on (docs-ai 103.042).
///
/// It is separate from `PaneTurnAuthor`: it never permits a decision about a result.
nonisolated struct AnswerHandOver: Equatable, Sendable {
  private struct Chance: Equatable {
    let questions: Set<String>
    let givenAt: Date
  }

  /// The last text of the person that no end of a turn took yet.
  private var text: Date?
  /// The display showed the end of the last turn that can answer the text. Only a hook of that turn still counts.
  private var overAt: Date?
  /// The text that a line in the queue is about.
  private var queuedText: Date?
  private var chance: Chance?

  /// Each input of the person ends all that came before it. `textTime` is nil for a Return with no text that Prowl saw.
  mutating func personSubmitted(textTime: Date?) {
    self = .init()
    text = textTime
  }

  /// A different line of Prowl starts a turn. A line that waits is only later then.
  mutating func delivered() { chance = nil }

  /// The display went to work. `isTextOver`: no turn can answer the last text any more.
  mutating func turnStarted(isTextOver: Bool) {
    if isTextOver { text = nil }
  }

  /// The display went to rest.
  mutating func turnEnded(isTextOver: Bool, at date: Date = .now) {
    chance = nil
    if isTextOver, text != nil { overAt = overAt ?? date }
  }

  /// A hook that started before the line is late: it is for an earlier turn. The turn can also have failed, and then
  /// nothing took the text.
  mutating func hookEndedTurn(startedAt: Date, isTextOver: Bool) {
    if let chance, startedAt > chance.givenAt { self.chance = nil }
    if isTextOver { text = nil }
  }

  /// One text makes one line. Nil when the turn of the hook ended before the text, or is a later one.
  mutating func takeText(hookStartedAt: Date? = nil) -> Date? {
    guard let time = text, hookStartedAt.map({ $0 > time && $0 <= overAt ?? .distantFuture }) ?? true else {
      return nil
    }
    text = nil
    queuedText = time
    return time
  }

  /// False when the person typed again, or the session changed, while the line waited.
  func isQueued(_ text: Date) -> Bool { queuedText == text }

  /// Prowl pressed Enter for the line about `text`. A line that is not in the queue any more gives no chance.
  mutating func reminded(of questions: Set<String>, text: Date, at date: Date = .now) {
    guard isQueued(text) else { return }
    self = .init()
    chance = .init(questions: questions, givenAt: date)
  }

  func permits(_ question: String) -> Bool { chance?.questions.contains(question) == true }
}

/// The line about questions that are open after the person typed.
nonisolated struct AnswerReminder: Equatable, Sendable {
  /// The person can also talk about other things. Three lines give a late answer a chance, and then the question only
  /// stays in Needs You.
  static let limit = 3

  var questions: [String]
  let textTime: Date

  var line: String {
    let isOne = questions.count == 1
    let names = questions.joined(separator: ", ")
    return "[Prowl] \(isOne ? "Question \(names) is" : "Questions \(names) are") still open. "
      + "If the person answered \(isOne ? "it" : "one") here, pipe their exact words to "
      + "`prowl mission reply \(isOne ? names : "<question-id>") --text - --from-person`. "
      + "If unrelated, do nothing. If unclear, ask."
  }
}
