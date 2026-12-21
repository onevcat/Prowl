import Foundation
import ProwlCLIShared

/// A decision for one immutable dispatch snapshot. The owner executes the effect
/// before making a new snapshot visible. Replays never touch durable state.
nonisolated struct CoordinationMachine {
  enum Event {
    case bind(AgentDispatchBinding, occupied: Bool)
    case answer(UUID, Int, DispatchCompletionOutcome, String)
    case complete(UUID, DispatchCompletionOutcome, String)
    case abandon(String)
    case gone(DispatchGoneReason)
    /// The pane closed or the agent of the binding exited, and that agent can resume (docs-ai 103 A6a).
    case interrupt(DispatchInterruptionCause)
    /// `agents resume` started the agent of the binding again in another pane. The binding gives the new
    /// surface, target, evidence epoch, and agent (`AgentDispatchBinding.moved(to:)`).
    case resume(AgentDispatchBinding)
  }

  enum Effect: Equatable {
    case bind(AgentDispatchBinding)
    case settle(AgentDispatchRecord)
    /// The dispatch is pending in another pane; `kind` names its event.
    case rebind(AgentDispatchRecord, AgentDispatchBinding, kind: String)
    case replay
  }

  let snapshot: AgentDispatchSnapshot

  func apply(_ event: Event, at now: @autoclosure () -> Date) throws -> Effect {
    let record = snapshot.record
    switch event {
    case .bind(let binding, let occupied):
      return try bind(binding, occupied: occupied)

    case .answer(let caller, let version, let outcome, let summary):
      guard let binding = snapshot.binding, binding.purpose == .dispatch,
        binding.task?.assignment == version
      else { throw AgentDispatchStoreError.sourceMismatch }
      return try completion(caller: caller, outcome: outcome, summary: summary, now: now)

    case .complete(let caller, let outcome, let summary):
      guard snapshot.binding?.task == nil else { throw AgentDispatchStoreError.sourceMismatch }
      return try completion(caller: caller, outcome: outcome, summary: summary, now: now)

    case .abandon(let reason):
      switch record {
      case .pending(let id, let created), .interrupted(let id, let created, _, _):
        return .settle(.abandoned(id: id, createdAt: created, abandonedAt: now(), reason: reason))
      case .abandoned(_, _, _, let previous) where previous == reason:
        return .replay
      case .completed, .gone, .abandoned:
        throw AgentDispatchStoreError.alreadyTerminal
      }

    case .gone(let reason):
      guard case .pending(let id, let created) = record else { throw AgentDispatchStoreError.alreadyTerminal }
      return .settle(.gone(id: id, createdAt: created, goneAt: now(), reason: reason))

    case .interrupt(let cause):
      guard case .pending(let id, let created) = record else { throw AgentDispatchStoreError.alreadyTerminal }
      return .settle(.interrupted(id: id, createdAt: created, interruptedAt: now(), cause: cause))

    case .resume(let pane):
      return try resume(in: pane)
    }
  }

  private func bind(_ binding: AgentDispatchBinding, occupied: Bool) throws -> Effect {
    guard snapshot.record.state == .pending else { throw AgentDispatchStoreError.alreadyTerminal }
    if let existing = snapshot.binding {
      guard existing == binding else { throw AgentDispatchStoreError.alreadyBound }
      return .replay
    }
    guard !occupied else { throw AgentDispatchStoreError.surfacePending }
    return .bind(binding)
  }

  private func resume(in pane: AgentDispatchBinding) throws -> Effect {
    guard case .interrupted(let id, let created, _, _) = snapshot.record else {
      throw AgentDispatchStoreError.alreadyTerminal
    }
    // A workflow step is not resumed, nor a dispatch that another agent (or no agent) got.
    guard let binding = snapshot.binding, binding.purpose == .dispatch, let agentID = binding.agentID,
      agentID == pane.agentID
    else { throw AgentDispatchStoreError.sourceMismatch }
    return .rebind(.pending(id: id, createdAt: created), binding.moved(to: pane), kind: "dispatch.resumed")
  }

  private func completion(
    caller: UUID, outcome: DispatchCompletionOutcome, summary: String, now: () -> Date
  ) throws -> Effect {
    guard let binding = snapshot.binding else { throw AgentDispatchStoreError.bindingMissing }
    guard binding.surfaceID == caller else { throw AgentDispatchStoreError.sourceMismatch }
    switch snapshot.record {
    case .pending(let id, let created):
      return .settle(.completed(id: id, outcome: outcome, summary: summary, createdAt: created, completedAt: now()))
    case .completed(_, let previous, let text, _, _):
      guard previous == outcome, text == summary else { throw AgentDispatchStoreError.alreadyCompleted }
      return .replay
    case .interrupted, .gone, .abandoned:
      throw AgentDispatchStoreError.alreadyTerminal
    }
  }
}
