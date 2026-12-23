/// How one turn of an agent ended.
nonisolated enum AgentTurnEnd: Equatable, Sendable {
  case finished
  /// A person stopped the turn, or has a draft in the composer.
  case interrupted
  /// The runtime stopped the turn with an error, for example a usage limit.
  case failed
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
    var hasBackgroundWork = false
  }

  private enum Phase {
    case resting
    case working
    case blocked
  }

  private var phase = Phase.resting
  private var seenTurns: Set<[String]> = []
  /// Turns that the display showed and whose hooks did not arrive.
  private var owedHooks = 0
  /// One more turn can run with no change of the display: the runtime kept an item, or a
  /// background job started the turn.
  private var hidesNextTurn = false
  /// The number of hooks that belong to turns from before each item.
  private var earlierHooks: [String: Int] = [:]

  /// Returns how the turn ended when the display settles.
  mutating func displayed(
    _ state: AgentDisplayState, hookCounts: Bool = false, end: () -> AgentTurnEnd
  ) -> AgentTurnEnd? {
    switch state {
    case .working:
      if phase == .resting {
        owedHooks += 1
        hidesNextTurn = false
      }
      phase = .working
      return nil
    case .blocked:
      if phase != .resting { phase = .blocked }
      return nil
    case .idle, .done:
      let previous = phase
      phase = .resting
      guard previous != .resting else { return nil }
      let end = previous == .blocked ? .interrupted : end()
      guard hookCounts else {
        owedHooks = 0
        earlierHooks = [:]
        return end
      }
      // The runtime sends no hook for a turn that a person stopped.
      if end == .interrupted {
        passHook()
        hidesNextTurn = false
      }
      // Only the last hook can be late. Without this limit, each lost hook would add one.
      owedHooks = min(owedHooks, 1)
      return end
    }
  }

  mutating func delivered(_ item: String) {
    let hooks = max(owedHooks, phase != .resting || hidesNextTurn ? 1 : 0)
    if hooks > 0 { earlierHooks[item] = hooks }
  }

  /// Returns the unread items that this turn cannot count for, or nil for a turn that the
  /// tracker saw before.
  mutating func hookEnded(_ turn: Turn, unread: (Set<String>) -> Set<String>) -> Set<String>? {
    if let id = turn.id, !seenTurns.insert([turn.session, id]).inserted { return nil }
    let kept = earlierHooks.isEmpty ? [] : unread(Set(earlierHooks.keys))
    earlierHooks = earlierHooks.filter { kept.contains($0.key) }
    passHook()
    hidesNextTurn = turn.hasBackgroundWork || !kept.isEmpty
    return kept
  }

  private mutating func passHook() {
    earlierHooks = earlierHooks.filter { $0.value > 1 }.mapValues { $0 - 1 }
    owedHooks = max(owedHooks - 1, 0)
  }
}
