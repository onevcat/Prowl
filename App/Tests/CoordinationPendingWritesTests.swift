import SQLite3
import Testing

@testable import Prowl

@MainActor
struct CoordinationPendingWritesTests {
  private let writes = CoordinationPendingWrites()
  private let log = Log()

  @Test func lockStopsTheWritesBehindItAndKeepsTheirOrder() {
    log.failures["a"] = SQLiteFailure(code: SQLITE_BUSY)
    for id in ["a", "b", "c"] { save(id) }
    save("b")
    #expect(log.attempts == ["a"])
    writes.retry()
    #expect(log.attempts == ["a", "a"])
    log.failures["a"] = nil
    writes.retry()
    #expect(log.attempts == ["a", "a", "a", "b", "c"])
    #expect(writes.isEmpty)
    save("d")
    #expect(log.attempts.last == "d")
  }

  @Test func onlyALockIsTriedAgainByDefault() {
    log.failures = ["a": CoordinationStore.Failure.invalidRecord, "b": CoordinationStore.Failure.invalidRecord]
    save("a")
    #expect(writes.isEmpty)
    save("b", retry: .afterAnyFailure)
    // A failure that is not a lock does not stop the others.
    save("c")
    #expect(log.attempts == ["a", "b", "c"])
    #expect(writes.contains("b") && !writes.contains("c"))
    log.failures = [:]
    writes.retry()
    #expect(writes.isEmpty)
  }

  @Test func followUpRunsOnceAndOnlyAfterItsOwnWrite() {
    log.failures["b"] = SQLiteFailure(code: SQLITE_BUSY)
    var notices: [String] = []
    for id in ["a", "b"] {
      writes.save(id: id, onFailure: "failed") {
        try log.run(id)
        notices.append(id)
        writes.save(id: "after " + id, onFailure: "failed") { try log.run("after " + id) }
      }
    }
    #expect(notices == ["a"])
    log.failures = [:]
    writes.retry()
    writes.retry()
    #expect(notices == ["a", "b"])
    #expect(log.attempts == ["a", "after a", "b", "b", "after b"])
  }

  @Test(arguments: [false, true]) func aRunningWriteIsNotSavedAgain(afterLock: Bool) {
    if afterLock { log.failures["a"] = SQLiteFailure(code: SQLITE_BUSY) }
    writes.save(id: "a", onFailure: "failed") {
      try log.run("a")
      save("a")
    }
    log.failures = [:]
    writes.retry()
    #expect(log.attempts == (afterLock ? ["a", "a"] : ["a"]))
    #expect(writes.isEmpty)
    save("a")
    #expect(log.attempts.count == (afterLock ? 3 : 2))
  }

  @Test func retryKeepsTheActorOfTheFirstAttempt() {
    log.failures["a"] = SQLiteFailure(code: SQLITE_BUSY)
    CoordinationStore.$actor.withValue("pane:1") { save("a") }
    log.failures = [:]
    CoordinationStore.$actor.withValue("cli:2") { writes.retry() }
    #expect(log.actors == ["pane:1", "pane:1"])
  }

  private func save(_ id: String, retry rule: CoordinationPendingWrites.RetryRule = .afterLock) {
    writes.save(id: id, onFailure: "failed", retry: rule) { try log.run(id) }
  }

  @MainActor
  private final class Log {
    var failures: [String: any Error] = [:]
    var attempts: [String] = []
    var actors: [String] = []

    func run(_ id: String) throws {
      attempts.append(id)
      actors.append(CoordinationStore.actor)
      if let failure = failures[id] { throw failure }
    }
  }
}
