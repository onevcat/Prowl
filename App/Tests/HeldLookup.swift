import ConcurrencyExtras

/// A lookup that waits until `release()`. Waiting ignores task cancellation, like a `git`
/// process that keeps running, so a cancelled add resumes only when the test releases it.
final class HeldLookup: Sendable {
  private struct Waiters {
    var isReleased = false
    var continuations: [CheckedContinuation<Void, Never>] = []
  }

  private let waiters = LockIsolated(Waiters())
  private let entered: AsyncStream<Void>
  private let enteredContinuation: AsyncStream<Void>.Continuation

  init() {
    (entered, enteredContinuation) = AsyncStream.makeStream()
  }

  func hold() async {
    await withCheckedContinuation { continuation in
      let isReleased = waiters.withValue { waiters in
        if !waiters.isReleased { waiters.continuations.append(continuation) }
        return waiters.isReleased
      }
      if isReleased { continuation.resume() }
      enteredContinuation.yield()
    }
  }

  /// Returns once a lookup is waiting.
  func waitUntilEntered() async {
    for await _ in entered { return }
  }

  /// Lets every waiting and later lookup through.
  func release() {
    let continuations = waiters.withValue { waiters in
      waiters.isReleased = true
      defer { waiters.continuations = [] }
      return waiters.continuations
    }
    for continuation in continuations { continuation.resume() }
  }
}
