import ConcurrencyExtras
import Foundation
import Testing

@testable import Prowl

struct GitLineChangesReaderTests {
  @Test func readsWaitForASlotAndAllFinish() async {
    let running = LockIsolated(0)
    let maximum = LockIsolated(0)
    let startedCount = LockIsolated(0)
    let (secondStarted, secondStartedContinuation) = AsyncStream.makeStream(of: Void.self)
    let reader = GitLineChangesReader(limit: 2) { url in
      let count = running.withValue {
        $0 += 1
        return $0
      }
      maximum.withValue { $0 = max($0, count) }
      let order = startedCount.withValue {
        $0 += 1
        return $0
      }
      // The first read waits for the second one, so two reads always overlap.
      if order == 1 {
        for await _ in secondStarted { break }
      } else if order == 2 {
        secondStartedContinuation.yield()
      }
      for _ in 0..<20 { await Task.yield() }
      running.withValue { $0 -= 1 }
      return GitLineChanges(added: Int(url.lastPathComponent) ?? -1, removed: 0)
    }

    let results = await withTaskGroup(of: (Int, GitLineChanges?).self) { group in
      for index in 0..<20 {
        group.addTask { (index, await reader.lineChanges(at: URL(filePath: "/tmp/\(index)"))) }
      }
      var results: [Int: GitLineChanges?] = [:]
      for await (index, changes) in group { results[index] = changes }
      return results
    }

    #expect(maximum.value == 2)
    #expect(results.count == 20)
    #expect(results.allSatisfy { $0.value?.added == $0.key })
  }

  @Test func requestsForOneWorktreeShareOnlyTheReadThatWaits() async {
    let (started, startedContinuation) = AsyncStream.makeStream(of: Int.self)
    let gates = (0..<2).map { _ in AsyncStream.makeStream(of: Void.self) }
    let readCount = LockIsolated(0)
    let reader = GitLineChangesReader(limit: 1) { _ in
      let index = readCount.withValue {
        $0 += 1
        return $0 - 1
      }
      startedContinuation.yield(index)
      for await _ in gates[index].stream { break }
      return GitLineChanges(added: index, removed: 0)
    }
    let url = URL(filePath: "/tmp/worktree")
    var startedReads = started.makeAsyncIterator()

    async let first = reader.lineChanges(at: url)
    #expect(await startedReads.next() == 0)

    // The first read runs, so these requests need a newer one, and one is enough for all. An
    // immediate task is in the queue of the reader before the first read can end.
    let later = (0..<5).map { _ in Task.immediate { await reader.lineChanges(at: url) } }
    gates[0].continuation.yield()
    #expect(await first?.added == 0)
    #expect(await startedReads.next() == 1)
    gates[1].continuation.yield()
    for task in later {
      #expect(await task.value?.added == 1)
    }
    #expect(readCount.value == 2)
  }
}
