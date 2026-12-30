import Foundation
import ProwlCLIShared

/// Measures how long Prowl reminds the person of each result (docs-ai 103.050). Time without Prowl, time in which the
/// Mac sleeps, and a pause do not count: the person can miss the reminder then.
@MainActor
final class ResultReminderClock {
  var uptime = { ProcessInfo.processInfo.systemUptime }

  private struct Run {
    let mission: String
    let start: TimeInterval
  }

  /// By the version of the result. The time since the start is not saved yet.
  private var runs: [String: Run] = [:]
  private static let checkpoint: TimeInterval = 10 * 60

  /// Returns the time until the next call, or nil when no result needs one.
  func update(
    _ items: [NeedsYouItem], isHeld: (NeedsYouItem) throws -> Bool, in store: CoordinationStore
  ) throws -> TimeInterval? {
    let now = uptime()
    let old = runs
    runs = [:]
    var next: TimeInterval?
    for item in items where item.kind == .result(.succeeded) && !item.isQuiet {
      guard let mission = item.missionID else { continue }
      let isHeld = try isHeld(item)
      let run = old[item.version] ?? Run(mission: mission, start: now)
      let elapsed = now - run.start
      let shown = try shown(item.version, in: mission, of: store) + elapsed
      let isOver = shown >= ResultReminder.limit
      let saves = isOver || elapsed >= Self.checkpoint || (isHeld && elapsed > 0)
      if saves { try store.saveResultReminder(.init(version: item.version, shown: shown), in: mission) }
      guard !isOver, !isHeld else { continue }
      runs[item.version] = saves ? Run(mission: mission, start: now) : run
      let wait = min(ResultReminder.limit - shown, Self.checkpoint - (saves ? 0 : elapsed))
      next = min(next ?? wait, wait)
    }
    return next
  }

  /// Forgets the time that is not saved.
  func stop() { runs = [:] }

  func save(in store: CoordinationStore) throws {
    let now = uptime()
    for (version, run) in runs {
      let shown = try shown(version, in: run.mission, of: store) + now - run.start
      try store.saveResultReminder(.init(version: version, shown: shown), in: run.mission)
      runs[version] = Run(mission: run.mission, start: now)
    }
  }

  private func shown(_ version: String, in mission: String, of store: CoordinationStore) throws -> TimeInterval {
    guard let saved = try store.resultReminder(in: mission), saved.version == version else { return 0 }
    return saved.shown
  }
}
