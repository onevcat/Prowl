// App/Sources/Clients/Workflow/WorkflowRunIndexClient.swift
// The index and the state of workflow runs. The app that owns the coordination store keeps them
// there; an app without the store keeps its own runs in memory (docs-ai 103.016).

import ComposableArchitecture
import Foundation

nonisolated struct WorkflowRunIndexClient: Sendable {
  /// Why this app has no store. Its runs work, but it cannot see or remove the runs of the owner.
  enum Limit: Equatable, Sendable {
    case anotherInstance
    case storeUnavailable

    var message: String {
      switch self {
      case .anotherInstance:
        String(
          localized:
            """
            Another Prowl app is using this history, so only runs from this app appear here, and they cannot be \
            deleted. To see all runs, quit the other app, then reopen this one.
            """)
      case .storeUnavailable:
        String(
          localized:
            """
            Prowl could not open its run history, so only runs from this session appear here, and they cannot be \
            deleted. Reopen Prowl to try again. If this continues, install the latest version.
            """)
      }
    }
  }

  var limit: @MainActor @Sendable () -> Limit?
  var save: @MainActor @Sendable (WorkflowHistoryIndex) throws -> Void
  var all: @MainActor @Sendable () throws -> [WorkflowHistoryIndex]
  var find: @MainActor @Sendable (UUID) throws -> WorkflowHistoryIndex?
  var delete: @MainActor @Sendable ([UUID]) throws -> Void
  /// The runs that this launch marked as interrupted.
  var interrupted: @MainActor @Sendable () -> [UUID]
  var startGate: @MainActor @Sendable (WorkflowHistoryIndex, GateAttempt) throws -> Void = { _, _ in
    throw CoordinationStore.Failure.database
  }
  var protectedRuns: @MainActor @Sendable () throws -> Set<UUID> = { [] }
  var gateWait: @MainActor @Sendable (UUID, String) -> AsyncStream<Void>? = { _, _ in nil }
  var wakeGate: @MainActor @Sendable (UUID) -> Void = { _ in }
  var deferGateResult: @MainActor @Sendable (WorkflowHistoryIndex) -> Void = { _ in }
  var gateSample: @MainActor @Sendable (UUID, URL, Bool) async throws -> Void = { _, _, _ in }
  var released: @MainActor @Sendable (UUID) -> Void = { _ in }
}

nonisolated extension WorkflowRunIndexClient {
  @MainActor
  static func live(_ dispatches: AgentDispatchStore) -> Self {
    guard let store = dispatches.coordination else {
      return .memory(limit: dispatches.isStoreOccupied ? .anotherInstance : .storeUnavailable)
    }
    return .store(store)
  }

  static func store(_ store: CoordinationStore) -> Self {
    Self(
      limit: { nil },
      save: { try store.saveWorkflowRun($0) },
      all: { try store.workflowRuns() },
      find: { try store.workflowRun(id: $0) },
      delete: { try store.deleteWorkflowRuns($0) },
      interrupted: { store.interruptedRuns },
      startGate: { try store.saveWorkflowRun($0, gate: $1) },
      protectedRuns: { try Set(store.runningGates().compactMap(\.run)) },
      gateWait: { store.gateWait($0, mission: $1) },
      wakeGate: { store.wakeGate($0) },
      deferGateResult: { store.pendingGateResults[$0.id] = $0 },
      gateSample: { try await store.sampleGate(run: $0, root: $1, atEnd: $2) },
      released: { store.gateReleased($0) }
    )
  }

  static func memory(limit: Limit? = nil) -> Self {
    let runs = LockIsolated<[UUID: WorkflowHistoryIndex]>([:])
    return Self(
      limit: { limit },
      save: { run in runs.withValue { $0[run.id] = run } },
      all: { Array(runs.value.values) },
      find: { runs.value[$0] },
      delete: { ids in runs.withValue { runs in for id in ids { runs[id] = nil } } },
      interrupted: { [] }
    )
  }
}

nonisolated extension WorkflowRunIndexClient: DependencyKey {
  /// The app installs the client of its store at launch, before the first use.
  static let liveValue = Self.memory(limit: .storeUnavailable)
  static var testValue: Self { .memory() }
}
