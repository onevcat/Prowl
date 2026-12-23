/// How one turn of an agent ended.
nonisolated enum AgentTurnEnd: Equatable, Sendable {
  case finished
  /// A person stopped the turn, or has a draft in the composer.
  case interrupted
  /// The runtime stopped the turn with an error, for example a usage limit.
  case failed
}

/// Counts the end of each turn of one pane once. The display state decides, because it also
/// waits for a prompt that the runtime queued behind the turn. It cannot decide while a
/// background job runs: Claude Code then shows `working` between its turns. Then the hook counts.
nonisolated struct AgentTurnTracker: Sendable {
  struct Turn: Equatable, Sendable {
    let session: String
    /// Nil when the hook of the runtime does not name the turn.
    let id: String?
    var hasBackgroundWork = false
  }

  enum HookResult: Equatable, Sendable {
    /// The hook belongs to a turn that ended before.
    case old
    /// The turn ended, and the display counts it when it settles.
    case deferred
    case counted(AgentTurnEnd)
  }

  private enum Phase {
    case resting
    case working
    case blocked
  }

  private var phase = Phase.resting
  /// A hook counted the last turn. The display then settles when the job ends. Only one more
  /// hook shows that a turn ran after the counted one.
  private var isCounted = false
  private var sawHook = false
  /// The display settled before the hook of the turn arrived.
  private var owesHook = false
  private var countedTurns: Set<[String]> = []

  /// A prompt that arrives now can wait in the runtime until this turn ends.
  var isRunning: Bool { phase != .resting && !isCounted }

  mutating func displayed(_ state: AgentDisplayState, end: () -> AgentTurnEnd) -> AgentTurnEnd? {
    switch state {
    case .working:
      if phase == .resting { (isCounted, sawHook) = (false, false) }
      phase = .working
      return nil
    case .blocked:
      guard phase != .resting else { return nil }
      phase = .blocked
      isCounted = false
      return nil
    case .idle, .done:
      let previous = phase
      phase = .resting
      guard previous != .resting else { return nil }
      owesHook = !sawHook
      guard !isCounted else { return nil }
      return previous == .blocked ? .interrupted : end()
    }
  }

  mutating func hookEnded(_ turn: Turn, end: AgentTurnEnd) -> HookResult {
    let key = turn.id.map { [turn.session, $0] }
    if let key, countedTurns.contains(key) { return .old }
    let isResting = phase == .resting
    if isResting ? isCounted : turn.hasBackgroundWork && end != .interrupted {
      if let key { countedTurns.insert(key) }
      (isCounted, sawHook, owesHook) = (!isResting, false, false)
      return .counted(end)
    }
    guard !isResting, !owesHook else {
      owesHook = false
      return .old
    }
    (isCounted, sawHook) = (false, true)
    return .deferred
  }
}
