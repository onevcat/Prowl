import Foundation

/// How one turn of an agent ended.
nonisolated enum AgentTurnEnd: Equatable, Sendable {
  case finished
  /// A person stopped the turn, or has a draft in the composer.
  case interrupted
  /// The runtime stopped the turn with an error, for example a usage limit.
  case failed
  /// No turn ended, but the agent rests after its last turn left a job or an unread item behind.
  case settled
}

/// Counts the end of each turn of one pane once. A pane has one source. If the runtime names its
/// turns in a hook, only the hook counts. In other cases, only the display state counts.
///
/// With hooks, the display state has one use: it shows if an item arrived during a turn. The end
/// of that turn does not count for the item, because the runtime can keep it for the next turn.
nonisolated struct AgentTurnTracker: Sendable {
  struct Turn: Equatable, Sendable {
    let session: String
    /// Nil when the hook of the runtime does not name the turn.
    let id: String?
    /// The runtime starts the hook after this turn, and starts the next turn after the hook.
    let hookStartedAt: Date
    var hasBackgroundWork = false
  }

  private enum Phase {
    case resting
    case working
    case blocked
  }

  private struct Arrival {
    /// A hook that started before this time says nothing about the item.
    var date: Date
    /// The next hook ends the turn in which the item arrived.
    var isDuringTurn: Bool
  }

  private var phase = Phase.resting
  private var seenTurns: Set<[String]> = []
  /// The items that arrived after the last turn that counted.
  private var arrivals: [String: Arrival] = [:]
  /// The last turn left a job or an unread item, and one more turn usually follows.
  private var expectsTurn = false
  private var recoveredAt: Date?

  /// A recovered line starts a new opportunity to act, including for already-read questions.
  /// Neither an old hook nor the display settling after the previous turn can count for it.
  mutating func recovered(at date: Date) {
    recoveredAt = date
    expectsTurn = false
    phase = .resting
    arrivals.removeAll()
  }

  /// Returns how a turn ended when the display counts it, or `settled` for a pane with a hook.
  mutating func displayed(
    _ state: AgentDisplayState, at date: Date = .now, hookCounts: Bool = false, end: () -> AgentTurnEnd
  ) -> AgentTurnEnd? {
    switch state {
    case .working:
      phase = .working
      return nil
    case .blocked:
      if phase != .resting { phase = .blocked }
      return nil
    case .idle, .done:
      let previous = phase
      phase = .resting
      guard previous != .resting else { return nil }
      let result = end()
      let end = previous == .blocked && result != .failed ? .interrupted : result
      guard hookCounts else {
        arrivals = [:]
        return end
      }
      defer { expectsTurn = false }
      if end == .interrupted {
        // The runtime sends no hook for a turn that a person stopped. The next hook can count.
        arrivals = arrivals.mapValues { $0.isDuringTurn ? Arrival(date: date, isDuringTurn: false) : $0 }
      }
      return expectsTurn && end == .finished && arrivals.isEmpty ? .settled : nil
    }
  }

  mutating func delivered(_ item: String, at date: Date) {
    arrivals[item] = Arrival(date: date, isDuringTurn: phase != .resting)
  }

  /// Returns the items that this turn cannot count for, or nil for a turn that the tracker saw
  /// before.
  mutating func hookEnded(_ turn: Turn, unread: (Set<String>) -> Set<String>) -> Set<String>? {
    if let id = turn.id, !seenTurns.insert([turn.session, id]).inserted { return nil }
    if let recoveredAt, turn.hookStartedAt <= recoveredAt { return nil }
    let later = arrivals.filter { $0.value.date >= turn.hookStartedAt }
    let kept = arrivals.filter { $0.value.isDuringTurn && later[$0.key] == nil }
    arrivals = later
    let waiting = Set(later.keys).union(kept.isEmpty ? [] : unread(Set(kept.keys)))
    expectsTurn = turn.hasBackgroundWork || !waiting.isEmpty
    return waiting
  }
}
