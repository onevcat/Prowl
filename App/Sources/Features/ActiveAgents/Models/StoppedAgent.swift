import Foundation
import ProwlCLIShared

/// An agent that stopped when Prowl last quit and that can be resumed (docs-ai 103.028).
nonisolated struct StoppedAgent: Equatable, Identifiable, Sendable {
  /// The ID of its record.
  let id: String
  let profileID: String
  let runtime: String
  let worktreePath: String
  let branch: String
  let started: Date
}

/// Why a resume from the app did not bring an agent back. The messages of `agents resume` are for the CLI, but the one
/// about a member of a Mission names it and the command that resumes it.
nonisolated enum AgentResumeFailure: Equatable, Sendable {
  /// The new pane is open, and Prowl still waits there for the agent.
  case waiting
  case stopped
  case running
  case profileDeleted
  case worktreeMissing
  case worktreeChanged
  case missionMember(String)
  case other

  /// Nil when the agent runs again.
  init?(_ response: CommandResponse) {
    guard !response.ok else { return nil }
    let details = try? response.error?.details?.decode(as: AgentsResumeErrorDetails.self)
    switch (details?.reason, details?.cause) {
    case (_, "dispatches-not-moved"): return nil
    case (_, "timeout"): self = .waiting
    case (_, "suspended"), (_, "agent-exit"): self = .stopped
    case ("live", _), ("pane-live", _), ("resuming", _): self = .running
    case ("profile-deleted", _), ("runtime-changed", _): self = .profileDeleted
    case ("worktree-missing", _): self = .worktreeMissing
    case ("worktree-changed", _): self = .worktreeChanged
    case ("mission-member", _): self = response.error.map { .missionMember($0.message) } ?? .other
    default: self = .other
    }
  }

  var message: String {
    switch self {
    case .waiting: String(localized: "Waiting in its new tab. Look there for a question.")
    case .stopped: String(localized: "It stopped in its new tab. Look there for the reason.")
    case .running: String(localized: "It still runs or is starting. Try again in a moment.")
    case .profileDeleted: String(localized: "Its profile was deleted or uses another agent now.")
    case .worktreeMissing: String(localized: "Its worktree is no longer in Prowl.")
    case .worktreeChanged: String(localized: "Its worktree is on another branch now.")
    case .missionMember(let message): message
    case .other: String(localized: "Could not resume it. Try again.")
    }
  }
}
