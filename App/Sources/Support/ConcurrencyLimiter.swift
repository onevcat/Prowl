/// Runs at most `limit` operations at the same time. The others wait and start in the order in
/// which they arrived.
actor ConcurrencyLimiter {
  private let limit: Int
  private var runningCount = 0
  private var waiters: [CheckedContinuation<Void, Never>] = []

  init(limit: Int) {
    precondition(limit > 0)
    self.limit = limit
  }

  nonisolated func run<Value: Sendable>(
    _ operation: @Sendable () async throws -> Value
  ) async rethrows -> Value {
    await acquire()
    do {
      let value = try await operation()
      await release()
      return value
    } catch {
      await release()
      throw error
    }
  }

  private func acquire() async {
    guard runningCount >= limit else {
      runningCount += 1
      return
    }
    await withCheckedContinuation { waiters.append($0) }
  }

  private func release() {
    // A waiter takes over the slot, so the count does not change.
    guard waiters.isEmpty else {
      waiters.removeFirst().resume()
      return
    }
    runningCount -= 1
  }
}
