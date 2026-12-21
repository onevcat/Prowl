import ConcurrencyExtras
import Foundation
import ProwlCLIShared

/// A stalled filesystem cannot hold up an answer. As with folder reads, a timed-out
/// command owns its slot until it actually exits.
nonisolated struct TaskFactReader: Sendable {
  private let active = LockIsolated(0)
  var timeout: Duration = .milliseconds(220)
  var measure: @Sendable (URL) async -> TaskFacts = { url in
    let git = GitClient.local
    let head = try? await git.commitID(of: "HEAD", for: url)
    let files = try? await git.changedFileCount(at: url)
    return TaskFacts(head: head, changedFiles: files)
  }

  func read(_ url: URL) async -> TaskFacts {
    guard
      active.withValue({ count in
        guard count < 4 else { return false }
        count += 1
        return true
      })
    else { return .init() }
    return await withCheckedContinuation { continuation in
      let pending = LockIsolated(true)
      let finish: @Sendable (TaskFacts) -> Void = { facts in
        if pending.withValue({ flag in
          defer { flag = false }
          return flag
        }) {
          continuation.resume(returning: facts)
        }
      }
      let timer = Task {
        do { try await Task.sleep(for: timeout) } catch { return }
        finish(.init())
      }
      Task.detached {
        let facts = await measure(url)
        active.withValue { $0 -= 1 }
        timer.cancel()
        finish(facts)
      }
    }
  }
}
