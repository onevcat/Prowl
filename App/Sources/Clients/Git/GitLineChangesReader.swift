import Foundation

/// Reads line changes for the badges of all worktrees through a few slots.
///
/// Each read starts git processes that scan the whole worktree, and one refresh can ask for every
/// worktree. Without a limit the reads fill the cooperative thread pool with process launches, and
/// all other work of the app waits (docs-ai 100.003).
actor GitLineChangesReader {
  typealias Read = @concurrent @Sendable (URL) async -> GitLineChanges?

  static let local = GitLineChangesReader { await GitClient.local.lineChanges(at: $0) }

  private let limiter: ConcurrencyLimiter
  private let read: Read
  private var waitingReads: [URL: Task<GitLineChanges?, Never>] = [:]

  init(limit: Int = 4, read: @escaping Read) {
    limiter = ConcurrencyLimiter(limit: limit)
    self.read = read
  }

  /// Joins the read that waits for a slot, if the worktree has one. A read that has started can
  /// miss the newest change, so a request during it gets its own read.
  func lineChanges(at worktreeURL: URL) async -> GitLineChanges? {
    if let waitingRead = waitingReads[worktreeURL] {
      return await waitingRead.value
    }
    let task = Task {
      await limiter.run {
        await self.readWillStart(at: worktreeURL)
        return await self.read(worktreeURL)
      }
    }
    waitingReads[worktreeURL] = task
    return await task.value
  }

  private func readWillStart(at worktreeURL: URL) {
    waitingReads[worktreeURL] = nil
  }
}
