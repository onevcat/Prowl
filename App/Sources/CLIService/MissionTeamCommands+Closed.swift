import Foundation
import ProwlCLIShared

/// Recently Closed in the sidebar (docs-ai 103.043).
extension MissionTeamCommands {
  /// The last teams that closed, each with the check of its worktree that a reopen makes.
  func closedMissions(limit: Int) throws -> ClosedMissionPage {
    let missions = try store.closedMissions(limit: limit + 1)
    return ClosedMissionPage(
      rows: missions.prefix(limit).map { mission in
        do {
          _ = try worktree(mission.worktree)
          return ClosedMissionRow(mission: mission)
        } catch {
          return ClosedMissionRow(mission: mission, blocker: Self.appText(error))
        }
      },
      hasMore: missions.count > limit)
  }

  /// The person has the buttons of the row, so a failure has only its cause and not the commands of the CLI.
  func reopenInApp(_ row: ClosedMission) async -> MissionReopenResult {
    do {
      guard try store.isCurrentClose(row) else {
        return .failed(Self.changedText)
      }
      let starts = try await reopenTeam(row.id, context: .app).starts
      if let lead = starts.first, lead.target == nil, let failure = lead.failure {
        return .interrupted(Self.appText(failure.error))
      }
      let problems = starts.compactMap { start in
        start.failure.map { start.member + ": " + Self.appText($0.error) }
      }
      return .reopened(warnings: problems + starts.flatMap(\.warnings).map(\.message))
    } catch {
      return .failed(Self.appText(error))
    }
  }

  // MARK: - Text

  private static var changedText: String {
    String(localized: "This Mission changed after you opened the list. Check its latest state.")
  }

  /// Why the Mission stayed closed.
  private static func appText(_ error: any Error) -> String {
    switch error {
    case MissionRefusal.worktreeChanged:
      return String(localized: "A different worktree is at this path now.")
    case MissionRefusal.worktreeBusy:
      return String(localized: "Prowl archives or removes this worktree now.")
    case MissionRefusal.worktreeInUse(let missions):
      let names = missions.map { "“\($0.name)”" }.joined(separator: ", ")
      return String(localized: "This worktree is in use by \(names). Close that Mission first.")
    case MissionRefusal.liveLimit:
      let limit = MissionLimits.live
      return String(localized: "All Missions together have \(limit) live panes, the maximum. Close a Mission first.")
    case MissionRefusal.notFound: return changedText
    default:
      let failure = failure(error).error
      switch failure.code {
      case CLIErrorCode.targetNotFound: return String(localized: "The worktree is gone or archived.")
      // A command opened, closed or started this Mission at the same time.
      case CLIErrorCode.missionStateConflict where error is CommandFailure: return changedText
      default: return failure.message
      }
    }
  }

  /// Why an agent did not come back. The texts of its resume name the next command, so those have other words here.
  private static func appText(_ failure: CommandError) -> String {
    let details = try? failure.details?.decode(as: AgentsResumeErrorDetails.self)
    if let pid = details?.pid {
      return String(localized: "The last process of this agent (PID \(String(pid))) did not end. End it first.")
    }
    switch (failure.code, details?.reason ?? details?.cause) {
    case (CLIErrorCode.agentResumeUnsupported, _):
      return String(localized: "The runtime of this agent cannot continue a session.")
    case (CLIErrorCode.agentResumeRefused, AgentResumeCommandHandler.Refusal.sessionUnknown.rawValue):
      return String(localized: "Prowl does not know the session of this agent.")
    case (CLIErrorCode.agentResumeFailed, "timeout"):
      return String(localized: "The agent did not continue in its new pane in time. Look there for a prompt.")
    default: return failure.message
    }
  }
}
