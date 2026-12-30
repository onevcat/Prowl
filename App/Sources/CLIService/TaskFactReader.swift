import ConcurrencyExtras
import Foundation
import ProwlCLIShared

/// A stalled filesystem cannot hold up an answer. As with folder reads, a timed-out
/// command owns its slot until it actually exits.
nonisolated struct TaskFactReader: Sendable {
  enum Outcome: String, Sendable {
    case complete, missingHead, missingStatus, unavailable, timeout, capacity, closing, noCheckout

    static func sampled(_ facts: TaskFacts) -> Self {
      switch (facts.head, facts.changedFiles) {
      case (.some, .some): .complete
      case (nil, .some): .missingHead
      case (.some, nil): .missingStatus
      case (nil, nil): .unavailable
      }
    }
  }

  static func log(_ outcome: Outcome, elapsed: Duration) {
    let milliseconds = Int(elapsed / .milliseconds(1))
    ProwlLogger("TaskFacts").debug("result=\(outcome.rawValue) elapsed_ms=\(milliseconds)")
  }

  var report: @Sendable (Outcome, Duration) -> Void = TaskFactReader.log
  private let active = LockIsolated(0)
  typealias CanExtend = @MainActor @Sendable () async -> Bool
  var timeout: Duration = .milliseconds(220)
  struct Reading: Sendable {
    var facts = TaskFacts()
    var branch: String?
    var worktree: MissionWorktree?
  }

  var measure: @Sendable (URL) async -> Reading = { url in
    await sample(at: url, using: .local)
  }

  static func sample(at url: URL, using git: GitClient) async -> Reading {
    guard let sample = try? await git.taskStatus(at: url) else { return .init() }
    return Reading(facts: .init(head: sample.head, changedFiles: sample.changedFiles), branch: sample.branch)
  }

  func read(_ url: URL) async -> TaskFacts {
    await reading(url).facts
  }

  func reading(
    _ url: URL, canExtend: CanExtend? = nil, clock: some Clock<Duration> = ContinuousClock()
  ) async -> Reading {
    let start = clock.now
    guard
      active.withValue({ count in
        guard count < 4 else { return false }
        count += 1
        return true
      })
    else {
      report(.capacity, start.duration(to: clock.now))
      return .init()
    }
    // Only report the winning result. A Git command can outlive the deadline.
    let sample: Reading? = await withCheckedContinuation { continuation in
      let pending = LockIsolated(true)
      let finish: @Sendable (Reading?) -> Void = { facts in
        if pending.withValue({ flag in
          defer { flag = false }
          return flag
        }) {
          continuation.resume(returning: facts)
        }
      }
      let first = start.advanced(by: timeout)
      let limit = canExtend == nil ? first : first.advanced(by: timeout)
      // A close gives a pending answer 300 ms. Ask once before extending the wait.
      let decision = canExtend.map { check in
        Task {
          do { try await clock.sleep(until: first, tolerance: nil) } catch { return false }
          guard clock.now < limit, await check() else {
            finish(nil)
            return false
          }
          return true
        }
      }
      // The main actor may still be busy with the check when the final deadline arrives.
      let timer = Task {
        do { try await clock.sleep(until: limit, tolerance: nil) } catch { return }
        finish(nil)
        decision?.cancel()
      }
      Task.detached {
        let facts = await measure(url)
        active.withValue { $0 -= 1 }
        defer {
          timer.cancel()
          decision?.cancel()
        }
        if clock.now >= first {
          guard let decision, clock.now < limit, await decision.value, clock.now < limit else {
            finish(nil)
            return
          }
        }
        finish(facts)
      }
    }
    report(sample.map { Outcome.sampled($0.facts) } ?? .timeout, start.duration(to: clock.now))
    return sample ?? .init()
  }
}
