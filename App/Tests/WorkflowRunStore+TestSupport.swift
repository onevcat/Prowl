import Foundation

@testable import Prowl

extension WorkflowRunStore {
  /// Reads `run.json` with the state of `run`, as the store row would give it.
  nonisolated func read(_ run: WorkflowRun) throws -> WorkflowRunRecord {
    let row = WorkflowHistoryIndex(record: WorkflowRunRecord(run: run), directory: directory(for: run.id))
    return try Self.readRecord(row, storage: storage)
  }
}
