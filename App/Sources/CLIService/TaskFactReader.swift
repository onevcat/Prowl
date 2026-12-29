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
  var timeout: Duration = .milliseconds(220)
  var measure: @Sendable (URL) async -> TaskFacts = { url in
    await sample(at: url, using: .local)
  }

  static func sample(at url: URL, using git: GitClient) async -> TaskFacts {
    guard let sample = try? await git.taskStatus(at: url) else { return TaskFacts() }
    return TaskFacts(head: sample.head, changedFiles: sample.changedFiles)
  }

  func read(_ url: URL) async -> TaskFacts {
    let start = ContinuousClock.now
    guard
      active.withValue({ count in
        guard count < 4 else { return false }
        count += 1
        return true
      })
    else {
      report(.capacity, start.duration(to: .now))
      return .init()
    }
    // Only report the winning result. A Git command can outlive the deadline.
    let sample: TaskFacts? = await withCheckedContinuation { continuation in
      let pending = LockIsolated(true)
      let finish: @Sendable (TaskFacts?) -> Void = { facts in
        if pending.withValue({ flag in
          defer { flag = false }
          return flag
        }) {
          continuation.resume(returning: facts)
        }
      }
      let timer = Task {
        do { try await Task.sleep(for: timeout) } catch { return }
        finish(nil)
      }
      Task.detached {
        let facts = await measure(url)
        active.withValue { $0 -= 1 }
        timer.cancel()
        finish(facts)
      }
    }
    report(sample.map(Outcome.sampled) ?? .timeout, start.duration(to: .now))
    return sample ?? .init()
  }
}
