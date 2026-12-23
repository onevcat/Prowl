import Testing

@testable import Prowl

/// The invariants of docs-ai 103.022. `TurnOrders` starts from the turns that really ran and makes
/// each order in which Prowl can see them.
struct AgentTurnTrackerTests {
  private static let orders = TurnOrders.all(turns: 3)

  @Test func eachTurnWithAHookCountsOnce() {
    var count = 0
    for order in Self.orders {
      let result = order.play(repeatsHooks: true)
      #expect(result.counted == order.turnsWithHook, "\(order)")
      #expect(!result.countedTooEarly && !result.countedAgain, "\(order)")
      count += 1
    }
    #expect(count > 10_000)
  }

  @Test func anItemCountsAfterATurnThatCouldSeeIt() {
    for order in Self.orders {
      let counts = order.play().itemCounts
      // The turns that started after the item arrived.
      let turns = order.turnsWithHook.filter { $0 >= order.firstTurnAfterItem }
      if !order.hidesALateHook {
        #expect(counts.allSatisfy { $0 >= order.firstTurnAfterItem }, "\(order)")
      }
      if order.isPlain {
        #expect(counts == turns, "\(order)")
      } else if turns.count > 1 {
        #expect(counts.contains { $0 <= turns[1] }, "\(order)")
      }
    }
  }

  @Test func anItemThatTheAgentReadCountsAtOnce() {
    var tracker = AgentTurnTracker()
    _ = tracker.displayed(.working, hookCounts: true) { .finished }
    tracker.delivered("item")
    #expect(tracker.hookEnded(.init(session: "s", id: "1")) { _ in [] } == [])
  }

  @Test func aTurnIDBelongsToItsSession() {
    var tracker = AgentTurnTracker()
    #expect(tracker.hookEnded(.init(session: "s", id: "1")) { $0 } != nil)
    #expect(tracker.hookEnded(.init(session: "s", id: "1", hasBackgroundWork: true)) { $0 } == nil)
    #expect(tracker.hookEnded(.init(session: "t", id: "1")) { $0 } != nil)
    // An old version of the runtime does not name its turns.
    for _ in 0..<2 { #expect(tracker.hookEnded(.init(session: "s", id: nil)) { $0 } != nil) }
  }

  /// A lost hook must not make each later item wait.
  @Test func lostHooksDoNotAddUp() {
    var tracker = AgentTurnTracker()
    for _ in 0..<5 {
      _ = tracker.displayed(.working, hookCounts: true) { .finished }
      _ = tracker.displayed(.done, hookCounts: true) { .finished }
    }
    tracker.delivered("item")
    #expect(tracker.hookEnded(.init(session: "s", id: "1")) { $0 } == ["item"])
    #expect(tracker.hookEnded(.init(session: "s", id: "2")) { $0 } == [])
  }

  // MARK: - Runtimes without a hook

  private func ends(_ steps: (AgentDisplayState, AgentTurnEnd)...) -> [AgentTurnEnd] {
    var tracker = AgentTurnTracker()
    return steps.compactMap { step in tracker.displayed(step.0) { step.1 } }
  }

  @Test func theDisplayCountsEachPeriodOfWorkOnce() {
    #expect(
      ends(
        (.idle, .finished), (.done, .finished), (.working, .finished), (.working, .finished), (.done, .finished),
        (.idle, .finished), (.working, .finished), (.idle, .failed)) == [.finished, .failed])
  }

  @Test func aPromptLeftWithoutWorkInterruptsTheTurn() {
    #expect(ends((.blocked, .finished), (.idle, .finished)).isEmpty)
    #expect(ends((.working, .finished), (.blocked, .finished), (.idle, .finished)) == [.interrupted])
    #expect(
      ends((.working, .finished), (.blocked, .finished), (.working, .finished), (.done, .finished)) == [.finished])
  }
}

/// One order of the signals of up to three turns, with one item that arrives between them.
private struct TurnOrders: CustomStringConvertible {
  /// What follows a turn.
  enum Next: CaseIterable {
    case rest
    /// The runtime starts the prompt that it kept. The display does not change.
    case keptPrompt
    /// The background job ends and starts a turn. The display does not change.
    case jobResult
    /// A person stops the background job. The display settles, and no turn follows.
    case jobStops
    /// A person stops the turn. There is no hook.
    case escape

    var hasJob: Bool { self == .jobResult || self == .jobStops }
    var isHidden: Bool { self == .keptPrompt || self == .jobResult }
  }

  enum Event {
    case working, settled, item
    case start(Int)
    case end(Int)
    case hook(Int)
  }

  struct Result {
    var counted: [Int] = []
    var countedAgain = false
    var countedTooEarly = false
    /// The turns that counted for the item while it was unread.
    var itemCounts: [Int] = []
  }

  let turns: [Next]
  var events: [Event]

  var description: String {
    events.map {
      switch $0 {
      case .working: "working"
      case .settled: "settled"
      case .item: "item"
      case .start(let turn): "[\(turn)"
      case .end(let turn): "\(turn)]"
      case .hook(let turn): "Stop(\(turn)\(turns[turn].hasJob ? ", job" : ""))"
      }
    }.joined(separator: " ")
  }

  var turnsWithHook: [Int] { turns.indices.filter { turns[$0] != .escape } }

  private func index(_ matches: (Event) -> Bool) -> Int { events.firstIndex(where: matches) ?? events.count }
  private func start(_ turn: Int) -> Int { index { if case .start(turn) = $0 { true } else { false } } }
  private func end(_ turn: Int) -> Int { index { if case .end(turn) = $0 { true } else { false } } }
  private func hook(_ turn: Int) -> Int { index { if case .hook(turn) = $0 { true } else { false } } }
  private var item: Int { index { if case .item = $0 { true } else { false } } }

  var firstTurnAfterItem: Int { turns.indices.first { start($0) > item } ?? turns.count }

  /// The hook of a turn came after a different event. The item is not a signal of the agent.
  private func isLate(_ turn: Int) -> Bool {
    turns[turn] != .escape
      && !(events[end(turn)..<hook(turn)].dropFirst().allSatisfy { if case .item = $0 { true } else { false } })
  }

  /// Two turns followed each other with no change of the display, and one of their hooks was late.
  /// Prowl cannot see which turn ran when the item arrived (a limit in 022).
  var hidesALateHook: Bool {
    turns.indices.dropLast().contains { turns[$0].isHidden && (isLate($0) || isLate($0 + 1)) }
  }

  /// Each hook came at once, and the display showed the start of the turn that saw the item.
  var isPlain: Bool {
    let first = firstTurnAfterItem
    // The item arrived between the hook and the display.
    if first > 0, item > end(first - 1), case .settled? = events[item...].dropFirst().first { return false }
    guard !turns.indices.contains(where: isLate) else { return false }
    return first == turns.count || first == 0 || !turns[first - 1].isHidden && turns[first - 1] != .jobStops
  }

  func play(repeatsHooks: Bool = false) -> Result {
    var tracker = AgentTurnTracker()
    var result = Result()
    var ended = Set<Int>()
    var last = 0
    var arrived = false
    func hook(_ turn: Int, job: Bool) -> Set<String>? {
      tracker.hookEnded(.init(session: "s", id: String(turn), hasBackgroundWork: job)) { $0 }
    }
    for event in events {
      switch event {
      case .working: _ = tracker.displayed(.working, hookCounts: true) { .finished }
      case .settled:
        _ = tracker.displayed(.done, hookCounts: true) { turns[last] == .escape ? .interrupted : .finished }
      case .start(let turn): last = turn
      case .end(let turn): ended.insert(turn)
      case .item:
        tracker.delivered("item")
        arrived = true
      case .hook(let turn):
        guard let kept = hook(turn, job: turns[turn].hasJob) else { continue }
        result.counted.append(turn)
        if !ended.contains(turn) { result.countedTooEarly = true }
        if arrived, kept.isEmpty { result.itemCounts.append(turn) }
      }
      guard repeatsHooks else { continue }
      for turn in result.counted where hook(turn, job: false) != nil || hook(turn, job: true) != nil {
        result.countedAgain = true
      }
    }
    return result
  }

  static func all(turns count: Int) -> [TurnOrders] {
    (1...count).flatMap(sequences).flatMap { turns in
      var events: [Event] = []
      for (turn, next) in turns.enumerated() {
        if turn == 0 || !turns[turn - 1].isHidden { events.append(.working) }
        events += [.start(turn), .end(turn)]
        if !next.isHidden { events.append(.settled) }
      }
      return TurnOrders(turns: turns, events: events).withHooks().flatMap(\.withItem)
    }
  }

  private static func sequences(_ count: Int) -> [[Next]] {
    guard count > 1 else { return Next.allCases.filter { !$0.isHidden }.map { [$0] } }
    return sequences(count - 1).flatMap { rest in Next.allCases.map { [$0] + rest } }
  }

  /// Hooks arrive in order, at the end of their turn or at any time before the next turn ends.
  private func withHooks() -> [TurnOrders] {
    turnsWithHook.reversed().reduce([self]) { orders, turn in
      orders.flatMap { order in
        var result: [TurnOrders] = []
        for index in (order.end(turn) + 1)...order.events.count {
          var next = order
          next.events.insert(.hook(turn), at: index)
          result.append(next)
          guard index < order.events.count else { break }
          switch order.events[index] {
          case .end, .hook: return result
          default: continue
          }
        }
        return result
      }
    }
  }

  private var withItem: [TurnOrders] {
    (0...events.count).compactMap { index in
      // The start of work shows on the display before the turn can end.
      if index > 0, case .working = events[index - 1] { return nil }
      var next = self
      next.events.insert(.item, at: index)
      return next
    }
  }
}
