import Foundation
import ProwlCLIShared

private let gateRecoveryLogger = ProwlLogger("GateRecovery")

extension CoordinationStore {
  /// A failed write keeps the run protected. Let the other members progress and retry after startup.
  func collectFinishedGates(excluding live: Set<UUID> = []) throws -> Bool {
    var collected = true
    // The executor releases its panes even when the index is temporarily unwritable. Retry the
    // terminal row separately per run so other members can collect their results immediately.
    for (id, row) in pendingGateResults where !live.contains(id) {
      do {
        if let current = try workflowRun(id: id), current.finishedAt == nil {
          try saveWorkflowRun(row)
        }
        pendingGateResults[id] = nil
      } catch {
        collected = false
        gateRecoveryLogger.warning("Could not save the terminal state of a gate.", error: error)
      }
    }
    for gate in try runningGates() where gate.run.map(live.contains) != true {
      do {
        try collectGate(gate)
      } catch {
        collected = false
        gateRecoveryLogger.warning("Could not save a gate result.", error: error)
      }
    }
    return collected
  }

  /// Read the index and its content before history retention can remove either one. Persist only the
  /// review evidence in the Mission. A workflow's other files can contain unrelated private inputs.
  private func collectGate(_ gate: GateAttempt) throws {
    guard gate.state == .running, let run = gate.run else { throw Failure.invalidRecord }
    guard let row = try workflowRun(id: run) else {
      try finishGate(gate, outcome: .missing)
      return
    }
    guard row.finishedAt != nil else { return }
    let history = WorkflowHistoryStorage.configured
    guard let record = try? WorkflowRunStore.readRecord(row, storage: history),
      let evidence = try? gateEvidence(record, directory: row.directory, storage: history)
    else {
      try finishGate(gate, outcome: .missing)
      return
    }
    let outcome: TaskGatePayload.State =
      switch row.state {
      case "completed": .completed
      case "cancelled": .cancelled
      case "interrupted": .interrupted
      default: .failed
      }
    try finishGate(gate, outcome: outcome, evidence: evidence)
  }

  private func gateEvidence(
    _ record: WorkflowRunRecord, directory: String, storage: WorkflowHistoryStorage
  ) throws -> String {
    struct Evidence: Encodable {
      let state: [String: WorkflowJSONValue]?
      let summary: String?
    }
    var summary: String?
    if let delivery = record.deliveries["summary"] {
      let url = WorkflowRunPaths.deliveryURL(
        runDirectory: storage.baseURL.appending(path: directory), name: "summary", ordinal: delivery.ordinal)
      let data = try storage.read(url, limit: 64 * 1024 * 1024)
      guard let text = String(data: data, encoding: .utf8) else { throw Failure.invalidRecord }
      summary = text
    }
    let data = try JSONEncoder().encode(Evidence(state: record.state, summary: summary))
    guard let json = String(data: data, encoding: .utf8) else { throw Failure.invalidRecord }
    return json
  }
}
