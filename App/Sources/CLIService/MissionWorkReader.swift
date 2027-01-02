import ConcurrencyExtras
import Foundation
import ProwlCLIShared

/// The commits of a result. This is a step after `TaskFactReader`, whose limit is short, so a slow answer here
/// costs only the lists, never HEAD or the count of uncommitted files.
nonisolated struct MissionWorkReader: Sendable {
  struct Request: Equatable, Sendable {
    let folder: URL
    let head: String
    /// HEAD before the lead started. Nil for a Mission from before Prowl recorded it.
    let start: String?
    /// HEAD at the last result of the Mission, also of an earlier brief.
    let last: String?
  }

  struct Work: Equatable, Sendable {
    var sinceStart: TaskCommitRange?
    var sinceLastResult: TaskCommitRange?
  }

  typealias IsOpen = @MainActor @Sendable () -> Bool

  var timeout: Duration = .seconds(1)
  private static let check: Duration = .milliseconds(50)

  var measure: @Sendable (URL, _ start: String, _ end: String) async -> TaskCommitRange? = { folder, start, end in
    try? await GitClient.local.commitRange(from: start, to: end, at: folder)
  }
  var headCommit: @Sendable (URL) async -> String? = { try? await GitClient.local.commitID(of: "HEAD", for: $0) }

  /// `isOpen` is false when the pane of the lead closes. Its answer must not wait then.
  func read(
    _ request: Request, clock: some Clock<Duration> = ContinuousClock(), isOpen: @escaping IsOpen = { true }
  ) async -> Work {
    @Sendable func range(from start: String?) async -> TaskCommitRange? {
      guard let start else { return nil }
      let range = await limited(clock: clock, isOpen: isOpen) { await measure(request.folder, start, request.head) }
      return range ?? .init(start: start, end: request.head, problem: .unread)
    }
    async let sinceStart = range(from: request.start)
    async let sinceLast = range(from: request.last)
    return await Work(sinceStart: sinceStart, sinceLastResult: sinceLast)
  }

  /// HEAD of the worktree at the start of a Mission.
  func head(of folder: URL, clock: some Clock<Duration> = ContinuousClock()) async -> String? {
    await limited(clock: clock, isOpen: { true }, operation: { await headCommit(folder) })
  }

  private func limited<Value: Sendable>(
    clock: some Clock<Duration>, isOpen: @escaping IsOpen, operation: @escaping @Sendable () async -> Value?
  ) async -> Value? {
    guard await isOpen() else { return nil }
    return await withCheckedContinuation { continuation in
      let pending = LockIsolated(true)
      let finish: @Sendable (Value?) -> Void = { value in
        let isFirst = pending.withValue { flag in
          defer { flag = false }
          return flag
        }
        if isFirst { continuation.resume(returning: value) }
      }
      let end = clock.now.advanced(by: timeout)
      let timer = Task {
        while clock.now < end, await isOpen() {
          do { try await clock.sleep(for: min(Self.check, clock.now.duration(to: end))) } catch { return }
        }
        finish(nil)
      }
      Task.detached {
        finish(await operation())
        timer.cancel()
      }
    }
  }
}

extension CoordinationStore {
  /// Nil when there is nothing to compare with.
  func workRequest(of missionID: String, in tree: MissionWorktree, head: String) throws -> MissionWorkReader.Request? {
    guard let mission = try mission(id: missionID), mission.worktree.isSame(as: tree) != false else { return nil }
    let results = try missionTasks(of: missionID).compactMap(\.binding?.task).filter { $0.isBrief == true }
      .flatMap { $0.submissions ?? [] }
    let last = results.last?.facts.head
    guard mission.startCommit != nil || last != nil else { return nil }
    return .init(folder: URL(filePath: tree.path), head: head, start: mission.startCommit, last: last)
  }
}
