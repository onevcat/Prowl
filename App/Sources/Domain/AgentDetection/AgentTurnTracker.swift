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
  private var countedTurns: Set<[String]> = []

  /// A prompt that arrives now can wait in the runtime until this turn ends.
  var isRunning: Bool { phase != .resting && !isCounted }

  mutating func displayed(_ state: AgentDisplayState, end: () -> AgentTurnEnd) -> AgentTurnEnd? {
    switch state {
    case .working:
      if phase == .resting { isCounted = false }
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
      return previous == .blocked ? .interrupted : end()
    }
  }

  mutating func hookEnded(_ turn: Turn, end: AgentTurnEnd) -> AgentTurnEnd? {
    guard phase != .resting, turn.hasBackgroundWork, end != .interrupted else { return nil }
    if let id = turn.id, !countedTurns.insert([turn.session, id]).inserted { return nil }
    isCounted = true
    return end
  }
}
