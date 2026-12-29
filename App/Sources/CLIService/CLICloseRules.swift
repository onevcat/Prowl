import Foundation
import ProwlCLIShared

/// What `close` does without `--force` (docs-ai 013, contracts/close.md). The app asks the person before it closes
/// protected work. An agent gets a refusal instead: its command would wait for an answer, also with nobody at the Mac.
@MainActor
struct CLICloseRules {
  typealias Work = WorktreeCommandHandler.ArchiveTerminalWork

  var isAgent: (CLICommandContext) -> Bool = { _ in false }
  var work: (LifecycleResolvedTarget) -> Work = { _ in Work() }
  /// The workflow steps that wait for the agent of a pane that closes. When such a role is gone, the run can stay
  /// without the delivery, and Prowl can start only a role with a Profile again.
  var waitingSteps: (LifecycleResolvedTarget) -> [CloseProtectedWorkflowStep] = { _ in [] }
  /// Prowl shows one close prompt at a time, and cancels each close that would show a second one.
  var isPromptOpen: () -> Bool = { false }

  /// Closes the target, and gives the panes that had an agent result that nobody saw.
  func close(
    _ target: LifecycleResolvedTarget, force: Bool, context: CLICommandContext, failureCode: String,
    using close: (TabResolvedTarget, Bool) async -> Bool
  ) async throws(CommandFailure) -> [String] {
    let resource = target.resource.rawValue
    guard isAgent(context) else {
      if await close(target.target, force) { return [] }
      let reason =
        if force { "" } else if isPromptOpen() {
          " Prowl already shows a close prompt for a different close. Answer that prompt first."
        } else {
          " The close was cancelled, or the \(resource) changed before the answer."
        }
      throw CommandFailure(failureCode, "Failed to close \(resource).\(reason)")
    }
    let work = work(target)
    if !force {
      let details = CloseProtectedDetails(panes: work.protectedPanes, workflowSteps: waitingSteps(target))
      if !details.panes.isEmpty || !details.workflowSteps.isEmpty { throw Self.refusal(details, resource: resource) }
    }
    // The check above is the answer, so the app does not ask.
    guard await close(target.target, true) else { throw CommandFailure(failureCode, "Failed to close \(resource).") }
    return work.unseenResultPaneIDs
  }

  private static func refusal(_ details: CloseProtectedDetails, resource: String) -> CommandFailure {
    let texts: [(WorktreeProtectedPane.Reason, String)] = [
      (.agentActive, "an agent works there or waits for an answer"),
      (.longRunningCommand, "a command there has reported progress for 10 seconds or more"),
      (.recentInput, "it got input in the last 10 seconds, or an input method composes text there"),
    ]
    let reasons = Set(details.panes.flatMap(\.reasons))
    let steps = details.workflowSteps.map {
      "the workflow run \($0.runID) waits for the delivery of its step \($0.step) from the role \($0.role) there"
    }
    let status = Set(details.workflowSteps.map(\.runID)).sorted().map { "`prowl workflow status \($0)`" }
    let look = status.isEmpty ? "" : " Look with \(status.joined(separator: " or "))."
    let wait =
      steps.isEmpty && reasons == [.recentInput]
      ? "Wait until the user confirms or cancels text that an input method composes. "
        + "Try again 10 seconds after the last input there."
      : "Wait until that ends, then try again."
    let reason = (steps + texts.filter { reasons.contains($0.0) }.map(\.1)).joined(separator: ", and ")
    return CommandFailure(
      CommandError(
        code: CLIErrorCode.closeProtected,
        message: "Prowl did not close the \(resource): \(reason).\(look) \(wait) "
          + "Ask the user before you use --force.",
        details: try? RawJSON(encoding: details)))
  }
}

extension WorkflowRunsFeature.State {
  /// The steps that wait now for a delivery from one of the panes. A role that delivered already has none.
  func waitingSteps(in panes: Set<UUID>) -> [CloseProtectedWorkflowStep] {
    activeSessions.compactMap { session in
      let run = session.run
      guard let activation = run.currentActivation, activation.state == .waiting,
        let pane = run.bindings[activation.role]?.pane?.surfaceID, panes.contains(pane)
      else { return nil }
      return .init(
        runID: run.id.uuidString, step: activation.stepID, role: activation.role, paneID: pane.uuidString)
    }
  }
}
