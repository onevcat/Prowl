import Foundation
import ProwlCLIShared

/// What `close` does without `--force` (docs-ai 013, contracts/close.md). The app asks the person before it closes
/// protected work. An agent gets a refusal instead: its command would wait for an answer, also with nobody at the Mac.
@MainActor
struct CLICloseRules {
  typealias Work = WorktreeCommandHandler.ArchiveTerminalWork

  var isAgent: (CLICommandContext) -> Bool = { _ in false }
  var work: (LifecycleResolvedTarget) -> Work = { _ in Work() }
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
    if !force, !work.protectedPanes.isEmpty { throw Self.refusal(work.protectedPanes, resource: resource) }
    // The check above is the answer, so the app does not ask.
    guard await close(target.target, true) else { throw CommandFailure(failureCode, "Failed to close \(resource).") }
    return work.unseenResultPaneIDs
  }

  private static func refusal(_ panes: [WorktreeProtectedPane], resource: String) -> CommandFailure {
    let texts: [(WorktreeProtectedPane.Reason, String)] = [
      (.agentActive, "an agent works there or waits for an answer"),
      (.longRunningCommand, "a command there has reported progress for 10 seconds or more"),
      (.recentInput, "it got input in the last 10 seconds"),
    ]
    let reasons = Set(panes.flatMap(\.reasons))
    let reason = texts.filter { reasons.contains($0.0) }.map(\.1).joined(separator: ", and ")
    return CommandFailure(
      CommandError(
        code: CLIErrorCode.closeProtected,
        message: "Prowl did not close the \(resource): \(reason). Wait until that ends, then try again. "
          + "Use --force only when nobody needs that work.",
        details: try? RawJSON(encoding: WorktreeProtectedDetails(panes: panes))))
  }
}
