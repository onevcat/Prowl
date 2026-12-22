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
    let parts = elapsed.components
    let ms = parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
    ProwlLogger("TaskFacts").debug("result=\(outcome.rawValue) elapsed_ms=\(ms)")
  }

  var report: @Sendable (Outcome, Duration) -> Void = TaskFactReader.log
  private let active = LockIsolated(0)
  var timeout: Duration = .milliseconds(220)
  var measure: @Sendable (URL) async -> TaskFacts = { url in
    let git = GitClient.local
    let head = try? await git.commitID(of: "HEAD", for: url)
    let files = try? await git.changedFileCount(at: url)
    return TaskFacts(head: head, changedFiles: files)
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
