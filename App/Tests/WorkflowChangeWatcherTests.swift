import ConcurrencyExtras
import Foundation
import Testing

@testable import Prowl

struct WorkflowChangeWatcherTests {
  private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appending(path: "prowl-change-watcher-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// Let the utility queue deliver the vnode event without blocking a higher-priority thread.
  private func expectChange(
    sourceLocation: SourceLocation = #_sourceLocation,
    _ body: (@escaping @Sendable () -> Void) throws -> Void
  ) async throws {
    let fired = LockIsolated(false)
    try body { fired.setValue(true) }
    await waitUntil(minimumPolls: 0, timeout: .seconds(10), sourceLocation: sourceLocation) { fired.value }
  }

  @Test func editingAWatchedFileInPlaceReportsAChange() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appending(path: "review.yaml", directoryHint: .notDirectory)
    try Data("schema: prowl.workflow/v1\n".utf8).write(to: file)

    var watcher: WorkflowChangeWatcher?
    defer { watcher?.cancel() }
    try await expectChange { onChange in
      watcher = WorkflowChangeWatcher(paths: [directory, file], onChange: onChange)
      // An in-place write touches the file's vnode only, never the directory's.
      let handle = try FileHandle(forWritingTo: file)
      try handle.seekToEnd()
      try handle.write(contentsOf: Data("id: review\n".utf8))
      try handle.close()
    }
  }

  @Test func aMissingDirectoryIsWatchedThroughItsNearestAncestor() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let workflows = root.appending(path: ".prowl/workflows", directoryHint: .isDirectory)

    var watcher: WorkflowChangeWatcher?
    defer { watcher?.cancel() }
    try await expectChange { onChange in
      watcher = WorkflowChangeWatcher(paths: [workflows], onChange: onChange)
      try FileManager.default.createDirectory(
        at: root.appending(path: ".prowl", directoryHint: .isDirectory), withIntermediateDirectories: true)
    }
    #expect(
      WorkflowChangeWatcher.existingPath(for: workflows, fileManager: .default)
        == root.appending(path: ".prowl", directoryHint: .isDirectory).standardizedFileURL.path(percentEncoded: false))
  }
}
