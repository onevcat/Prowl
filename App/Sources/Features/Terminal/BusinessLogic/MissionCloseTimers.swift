import Foundation
import ProwlCLIShared

/// Only the time when Prowl can offer the notice counts towards the last day (docs-ai 103.045).
nonisolated struct MissionCloseTimer: Codable, Equatable {
  static let day: TimeInterval = 24 * 60 * 60
  var id = UUID()
  let activity: UUID
  let started: Date
  var offered: TimeInterval = 0
  var retry: Retry?

  struct Retry: Codable, Equatable {
    let date: Date
    let reason: MissionIdleHold
  }

  func isDue(at date: Date) -> Bool {
    offered >= Self.day && date >= noticeAt.addingTimeInterval(Self.day) && (retry?.date ?? date) <= date
  }

  var noticeAt: Date { started.addingTimeInterval(2 * Self.day) }
}

nonisolated struct MissionCloseNotice: Equatable, Sendable {
  let closeAt: Date
  var blockedReason: String?
  let timerID: UUID
}

nonisolated extension MissionCloseNotice {
  /// The date is the one of the next check when something stops the close.
  var text: String {
    if let blockedReason { return String(localized: "Kept open.") + " " + blockedReason }
    let date = closeAt.formatted(.dateTime.month(.abbreviated).day())
    return String(localized: "Closes on \(date).")
  }

  var help: String {
    let time = closeAt.formatted(date: .abbreviated, time: .shortened)
    if let blockedReason {
      return blockedReason + " "
        + String(localized: "Prowl tries to close this Mission again on \(time). The worktree itself stays.")
    }
    return String(localized: "Prowl closes this Mission on \(time) if nobody works in it. The worktree itself stays.")
  }
}

nonisolated enum MissionKeepOpenResult: Equatable, Sendable {
  case postponed
  /// The original plan no longer applies. Use the latest row.
  case stale
  /// Nothing was saved. Tell the person to try again.
  case retry
}

/// A due timer still needs all the checks of a close.
@MainActor
final class MissionCloseTimers {
  struct Reading {
    let date: Date
    let uptime: TimeInterval
  }

  var now = { Reading(date: Date(), uptime: ProcessInfo.processInfo.systemUptime) }
  var offersNotices = false
  private(set) var due: Set<String> = []
  private(set) var wakeIn: TimeInterval?

  private struct Offer {
    let timerID: UUID
    let until: TimeInterval
    var closeAt: Date
  }

  private var offers: [String: Offer] = [:]
  private static let checkpoint: TimeInterval = 10 * 60

  func beginRead(_ missions: [MissionRecord]) {
    due.removeAll()
    wakeIn = nil
    let ids = Set(missions.map(\.id))
    offers = offers.filter { ids.contains($0.key) }
  }

  func readFailed() {
    offers.removeAll()
    due.removeAll()
    wakeIn = 60
  }

  func retry(_ id: String) {
    offers[id] = nil
    due.remove(id)
    wake(after: 60)
  }

  private func wake(after seconds: TimeInterval) {
    wakeIn = min(wakeIn ?? seconds, seconds)
  }

  func notice(for id: String, facts: MissionFacts, in store: CoordinationStore) throws -> MissionCloseNotice? {
    let previous = offers.removeValue(forKey: id)
    guard facts.state == .completed else { return nil }
    guard store.pendingActivity.isEmpty else {
      retry(id)
      return nil
    }
    guard facts.isIdleAfterAccept else {
      try store.updateCloseTimer(of: id) { timer, _ in timer = nil }
      return nil
    }
    let time = now()
    var result: MissionCloseNotice?
    try store.updateCloseTimer(of: id) { saved, activity in
      var timer =
        saved.flatMap { $0.activity == activity ? $0 : nil }
        ?? MissionCloseTimer(activity: activity, started: time.date)
      if offersNotices {
        result = offer(&timer, for: id, at: time, previous: previous)
      }
      saved = timer
    }
    return result
  }

  private func offer(
    _ timer: inout MissionCloseTimer, for id: String, at time: Reading, previous: Offer?
  ) -> MissionCloseNotice? {
    let wait = timer.noticeAt.timeIntervalSince(time.date)
    guard wait <= 0 else {
      wake(after: wait)
      return nil
    }
    // Uptime is local to this run. The store has only the time already offered, never the deadline of a past run.
    let left = MissionCloseTimer.day - timer.offered
    var offer =
      previous.flatMap { $0.timerID == timer.id ? $0 : nil }
      ?? Offer(timerID: timer.id, until: time.uptime + left, closeAt: time.date.addingTimeInterval(left))
    let remaining = max(0, offer.until - time.uptime)
    let elapsed = left - remaining
    if elapsed >= Self.checkpoint || remaining == 0 {
      timer.offered = MissionCloseTimer.day - remaining
    }
    let untilDate = timer.noticeAt.addingTimeInterval(MissionCloseTimer.day).timeIntervalSince(time.date)
    let delay = max(remaining, untilDate, timer.retry?.date.timeIntervalSince(time.date) ?? 0)
    if delay == 0 {
      due.insert(id)
    } else if remaining == 0 {
      wake(after: delay)
    } else {
      let nextSave = elapsed >= Self.checkpoint ? Self.checkpoint : Self.checkpoint - elapsed
      wake(after: min(remaining, nextSave))
    }
    let planned = time.date.addingTimeInterval(delay)
    // A saved retry date is exact, even if the app restarts one second before the check.
    if timer.retry != nil || abs(offer.closeAt.timeIntervalSince(planned)) > 1 { offer.closeAt = planned }
    offers[id] = offer
    return MissionCloseNotice(closeAt: offer.closeAt, blockedReason: timer.retry?.reason.text, timerID: timer.id)
  }

  func save(in store: CoordinationStore) throws {
    guard store.pendingActivity.isEmpty else { return }
    let uptime = now().uptime
    for (id, offer) in offers {
      try store.updateCloseTimer(of: id) { timer, activity in
        guard timer?.activity == activity, timer?.id == offer.timerID else { return }
        timer?.offered = MissionCloseTimer.day - max(0, offer.until - uptime)
      }
    }
  }

  func keepOpen(_ id: String, notice: MissionCloseNotice, in store: CoordinationStore) throws -> MissionKeepOpenResult {
    // A failed refresh clears the uptime sample but leaves the last good row on screen.
    guard offersNotices, let mission = try store.mission(id: id), mission.state == .completed else { return .stale }
    guard let activity = try store.missionActivityVersion(of: id) else { return .retry }
    let facts = try store.missionFacts(of: mission, needsYou: store.needsYouWithoutText(in: id))
    guard facts.isIdleAfterAccept else { return .stale }
    var result = MissionKeepOpenResult.stale
    try store.updateCloseTimer(of: id) { timer, _ in
      guard timer?.id == notice.timerID, timer?.activity == activity else { return }
      timer = MissionCloseTimer(activity: activity, started: now().date)
      result = .postponed
    }
    return result
  }
}
