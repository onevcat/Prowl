import Foundation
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
    #expect(count > 8_000)
  }

  /// No order lets a turn count for an item that arrived after the turn started.
  @Test func anItemCountsOnlyAfterATurnThatSawIt() {
    for order in Self.orders {
      let counts = order.play().itemCounts
      let turns = order.turnsWithHook.filter { $0 >= order.firstTurnAfterItem }
      #expect(counts == turns.suffix(counts.count), "\(order)")
      if order.reportsAtOnce {
        #expect(counts.count >= turns.count - (order.canCountOneTurnLater ? 1 : 0), "\(order)")
      }
    }
  }

  @Test func anItemThatTheAgentReadCountsAtOnce() {
    var tracker = AgentTurnTracker()
    _ = tracker.displayed(.working, hookCounts: true) { .finished }
    tracker.delivered("item", at: Date(timeIntervalSince1970: 1))
    #expect(tracker.hookEnded(turn("1", at: 2)) { _ in [] } == [])
  }

  @Test func aTurnIDBelongsToItsSession() {
    var tracker = AgentTurnTracker()
    #expect(tracker.hookEnded(turn("1")) { $0 } != nil)
    #expect(tracker.hookEnded(turn("1", at: 5)) { $0 } == nil)
    #expect(tracker.hookEnded(turn("1", session: "t")) { $0 } != nil)
    // An old version of the runtime does not name its turns.
    for _ in 0..<2 { #expect(tracker.hookEnded(turn(nil)) { $0 } != nil) }
  }

  /// The turn left a job or an unread item, and then the agent rests with no new turn.
  @Test func anAgentThatStartsNoMoreTurnsSettlesOnce() {
    func rest(job: Bool, item: TimeInterval? = nil, _ end: AgentTurnEnd = .finished) -> [AgentTurnEnd?] {
      var tracker = AgentTurnTracker()
      _ = tracker.displayed(.working, hookCounts: true) { .finished }
      if let item { tracker.delivered("item", at: Date(timeIntervalSince1970: item)) }
      _ = tracker.hookEnded(turn("1", at: 2, hasJob: job)) { $0 }
      return (0..<2).map { _ in
        let result = tracker.displayed(.done, hookCounts: true) { end }
        _ = tracker.displayed(.working, hookCounts: true) { end }
        return result
      }
    }
    #expect(rest(job: true) == [.settled, nil])
    #expect(rest(job: false, item: 1) == [.settled, nil])
    #expect(rest(job: false) == [nil, nil])
    #expect(rest(job: true, .interrupted) == [nil, nil])
    // The runtime did not take this item yet, so it starts one more turn.
    #expect(rest(job: true, item: 3) == [nil, nil])
  }

  @Test func theTurnAfterAJobEndsTheWait() {
    var tracker = AgentTurnTracker()
    _ = tracker.displayed(.working, hookCounts: true) { .finished }
    _ = tracker.hookEnded(turn("1", hasJob: true)) { $0 }
    _ = tracker.hookEnded(turn("2", at: 1)) { $0 }
    #expect(tracker.displayed(.done, hookCounts: true) { .finished } == nil)
  }

  private func turn(
    _ id: String?, session: String = "s", at time: TimeInterval = 0, hasJob: Bool = false
  ) -> AgentTurnTracker.Turn {
    .init(
      session: session, id: id, hookStartedAt: Date(timeIntervalSince1970: time), hasBackgroundWork: hasJob)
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

/// One order of the signals of up to three turns, with one item that arrives between them. The time
/// of an event is its position.
private struct TurnOrders: CustomStringConvertible {
  /// What follows a turn.
  enum Next: CaseIterable {
    case rest
    /// The runtime starts the prompt that it kept, or a background job ends and starts a turn. The
    /// display does not change.
    case hiddenTurn
    /// A person stops the turn. There is no hook.
    case escape
  }

  enum Event: Equatable {
    case working, settled, item
    case start(Int)
    case end(Int)
    /// The runtime starts the hook process.
    case hook(Int)
    /// Prowl gets the hook.
    case report(Int)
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
  /// The clock gives the item and a hook the same time.
  var tiedHook: Int?

  var description: String { "\(turns) \(events.map { "\($0)" }) tied: \(tiedHook ?? -1)" }
  var turnsWithHook: [Int] { turns.indices.filter { turns[$0] != .escape } }

  private func time(_ event: Event) -> Int { events.firstIndex(of: event) ?? events.count }

  var firstTurnAfterItem: Int { turns.indices.first { time(.start($0)) > time(.item) } ?? turns.count }

  /// Prowl gets each hook before the runtime continues, as Claude Code does.
  var reportsAtOnce: Bool {
    let signals = events.filter { $0 != .item }
    return turnsWithHook.allSatisfy { turn in
      signals.firstIndex(of: .hook(turn)).map { signals[$0 + 1] == .report(turn) } == true
    }
  }

  /// The item arrived between two turns, but the display showed work. Or the clock does not show
  /// that it arrived before the hook.
  var canCountOneTurnLater: Bool {
    let item = time(.item)
    if let tiedHook, item < tiedHook { return true }
    let isDuringTurn = turns.indices.contains { time(.start($0)) < item && item < time(.end($0)) }
    let display = events[..<item].last { $0 == .working || $0 == .settled }
    return !isDuringTurn && display == .working
  }

  func play(repeatsHooks: Bool = false) -> Result {
    var tracker = AgentTurnTracker()
    var result = Result()
    var last = 0
    for (time, event) in events.enumerated() {
      let date = Date(timeIntervalSince1970: Double(time))
      switch event {
      case .working: _ = tracker.displayed(.working, at: date, hookCounts: true) { .finished }
      case .settled:
        _ = tracker.displayed(.done, at: date, hookCounts: true) {
          turns[last] == .escape ? .interrupted : .finished
        }
      case .start(let turn): last = turn
      case .end, .hook: break
      case .item: tracker.delivered("item", at: tiedHook.map { Date(timeIntervalSince1970: Double($0)) } ?? date)
      case .report(let turn):
        guard let kept = report(turn, to: &tracker) else { continue }
        result.counted.append(turn)
        if time < self.time(.end(turn)) { result.countedTooEarly = true }
        if time > self.time(.item), kept.isEmpty { result.itemCounts.append(turn) }
      }
      guard repeatsHooks else { continue }
      for turn in result.counted where report(turn, to: &tracker) != nil { result.countedAgain = true }
    }
    return result
  }

  private func report(_ turn: Int, to tracker: inout AgentTurnTracker) -> Set<String>? {
    let start = Date(timeIntervalSince1970: Double(time(.hook(turn))))
    return tracker.hookEnded(.init(session: "s", id: String(turn), hookStartedAt: start)) { $0 }
  }

  static func all(turns count: Int) -> [TurnOrders] {
    (1...count).flatMap(sequences).flatMap { turns in
      var events: [Event] = []
      for (turn, next) in turns.enumerated() {
        if turn == 0 || turns[turn - 1] != .hiddenTurn { events.append(.working) }
        events += [.start(turn), .end(turn)]
        // The next turn waits for the hook. Prowl can get it much later.
        if next != .escape { events.append(.hook(turn)) }
        if next != .hiddenTurn { events.append(.settled) }
      }
      return TurnOrders(turns: turns, events: events).withReports().flatMap(\.withItem)
    }
  }

  private static func sequences(_ count: Int) -> [[Next]] {
    guard count > 1 else { return [[.rest], [.escape]] }
    return sequences(count - 1).flatMap { rest in Next.allCases.map { [$0] + rest } }
  }

  /// Each hook reaches Prowl at any time after its start, but before the next hook.
  private func withReports() -> [TurnOrders] {
    turnsWithHook.reversed().reduce([self]) { orders, turn in
      orders.flatMap { order in
        let start = order.time(.hook(turn)) + 1
        let end = order.events[start...].firstIndex { if case .report = $0 { true } else { false } }
        return (start...(end ?? order.events.count)).map { index in
          var next = order
          next.events.insert(.report(turn), at: index)
          return next
        }
      }
    }
  }

  private var withItem: [TurnOrders] {
    (0...events.count).flatMap { index -> [TurnOrders] in
      // The display shows the start of a turn at once.
      if index > 0, events[index - 1] == .working { return [] }
      var next = self
      next.events.insert(.item, at: index)
      let ties = [index - 1, index + 1].filter { next.events.indices.contains($0) }
      return [next]
        + ties.compactMap { time in
          guard case .hook = next.events[time] else { return nil }
          var tied = next
          tied.tiedHook = time
          return tied
        }
    }
  }
}
