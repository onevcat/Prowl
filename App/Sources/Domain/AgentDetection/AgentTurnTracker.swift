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
/// background job runs: Claude Code then shows `working` between its turns. Only in this case
/// does the hook count.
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
  /// A hook counted the last turn. When the display settles after it, the job ended, usually
  /// with one more turn that reports its result.
  private var isCounted = false
  private var sawHook = false
  /// The display counted a turn before its hook arrived. That hook reports nothing new.
  private var owesHook = false
  private var lastTurn: (session: String, id: String)?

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
      let end = previous == .blocked ? .interrupted : end()
      owesHook = end != .interrupted && !sawHook
      return end
    }
  }

  mutating func hookEnded(_ turn: Turn, end: AgentTurnEnd) -> AgentTurnEnd? {
    if let id = turn.id, let lastTurn, lastTurn == (turn.session, id) { return nil }
    if owesHook {
      owesHook = false
      remember(turn)
      return nil
    }
    sawHook = true
    guard phase != .resting else { return nil }
    isCounted = turn.hasBackgroundWork && end != .interrupted
    guard isCounted else { return nil }
    sawHook = false
    remember(turn)
    return end
  }

  private mutating func remember(_ turn: Turn) {
    lastTurn = turn.id.map { (turn.session, $0) }
  }
}
