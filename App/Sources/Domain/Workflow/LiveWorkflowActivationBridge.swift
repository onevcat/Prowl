import Foundation
import ProwlCLIShared

/// Production adapter for B2 activation effects. It resolves the exact live surface at issuance
/// time, then delegates all lifecycle ownership to the existing dispatch store.
@MainActor
final class LiveWorkflowActivationBridge: WorkflowActivationBridge {
  typealias ResolveTarget = @MainActor (UUID) -> TabResolvedTarget?

  private let terminalManager: WorktreeTerminalManager
  private let resolveTarget: ResolveTarget

  init(terminalManager: WorktreeTerminalManager, resolveTarget: @escaping ResolveTarget) {
    self.terminalManager = terminalManager
    self.resolveTarget = resolveTarget
  }

  func openMessageActivation(surfaceID: UUID) -> Result<String, WorkflowActivationOpenFailure> {
    guard let target = resolveTarget(surfaceID) else { return .failure(.surfaceMissing) }
    do {
      return .success(try terminalManager.issueAgentDispatch(boundTo: target, purpose: .workflowStep).record.id)
    } catch let error as AgentDispatchStoreError {
      return .failure(Self.openFailure(for: error))
    } catch {
      return .failure(.failed("\(error)"))
    }
  }

  func cancelActivation(dispatchID: String) {
    terminalManager.cancelAgentDispatchIssuance(dispatchID: dispatchID)
  }

  func abandonActivation(dispatchID: String, reason: String) {
    terminalManager.settleWorkflowActivation(dispatchID: dispatchID, result: .abandoned(reason))
  }

  func completeActivation(dispatchID: String, summary: String) {
    terminalManager.settleWorkflowActivation(dispatchID: dispatchID, result: .delivered(summary))
  }

  func observeActivation(dispatchID: String) -> AgentDispatchObservationStream? {
    try? terminalManager.observeAgentDispatch(dispatchID: dispatchID)
  }

  private static func openFailure(for error: AgentDispatchStoreError) -> WorkflowActivationOpenFailure {
    switch error {
    case .surfacePending: .roleBusy
    case .capacityExceeded: .capacityExceeded
    case .bindingMissing, .notFound: .surfaceMissing
    case .inboxRequired, .parentRequired, .invalidParent, .storageFailed, .alreadyBound, .sourceMismatch,
      .alreadyCompleted,
      .alreadyTerminal:
      .failed("\(error)")
    }
  }
}
