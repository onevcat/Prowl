import Foundation

private let pendingWriteLogger = ProwlLogger("CoordinationPendingWrites")

/// Store writes for things that already happened, so no caller can repeat them. A write that
/// fails on a lock stays in memory, and the owner calls `retry()` from its timer.
///
/// Each write commits on its own. Put work that needs the commit, such as a notice, after the
/// transaction in the same closure. While a lock stops one write, the others join it without
/// a wait of their own: the main thread waits once for the lock, not once for each write.
@MainActor
final class CoordinationPendingWrites {
  enum RetryRule {
    case afterLock
    case afterAnyFailure
  }

  private struct Write {
    let id: String
    let failure: String
    let rule: RetryRule
    let actor: String
    let identity: CoordinationEventActor?
    let run: () throws -> Void
  }

  private enum Outcome {
    case finished
    case failed
    case locked
  }

  private var writes: [Write] = []
  private var runningIDs: Set<String> = []
  private var isLocked = false
  private var isRetrying = false

  /// The shared timer must also wake when no message is waiting.
  var didQueue: () -> Void = {}

  var isEmpty: Bool { writes.isEmpty }

  func contains(_ id: String) -> Bool {
    writes.contains { $0.id == id }
  }

  func hasWrite(withPrefix prefix: String) -> Bool {
    writes.contains { $0.id.hasPrefix(prefix) }
  }

  /// Runs `run` now, or after the writes that wait for a lock. Does nothing while `id` waits
  /// or runs.
  func save(
    id: String, onFailure failure: String, retry rule: RetryRule = .afterLock, _ run: @escaping () throws -> Void
  ) {
    guard !contains(id), !runningIDs.contains(id) else { return }
    let write = Write(
      id: id, failure: failure, rule: rule, actor: CoordinationStore.actor, identity: CoordinationStore.eventActor,
      run: run)
    if !isLocked {
      switch attempt(write) {
      case .finished: return
      case .failed: break
      case .locked: isLocked = true
      }
    }
    writes.append(write)
    didQueue()
  }

  func retry() {
    guard !isRetrying, !writes.isEmpty else { return }
    isRetrying = true
    defer { isRetrying = false }
    // A write can save another one, which then joins the end of the list.
    isLocked = true
    var index = 0
    while index < writes.count {
      switch attempt(writes[index]) {
      case .finished: writes.remove(at: index)
      case .failed: index += 1
      case .locked: return
      }
    }
    isLocked = false
  }

  private func attempt(_ write: Write) -> Outcome {
    runningIDs.insert(write.id)
    defer { runningIDs.remove(write.id) }
    do {
      try CoordinationStore.$actor.withValue(write.actor) {
        try CoordinationStore.$eventActor.withValue(write.identity) { try write.run() }
      }
      return .finished
    } catch {
      pendingWriteLogger.warning(write.failure, error: error)
      if (error as? SQLiteFailure)?.isLock == true { return .locked }
      return write.rule == .afterAnyFailure ? .failed : .finished
    }
  }
}
