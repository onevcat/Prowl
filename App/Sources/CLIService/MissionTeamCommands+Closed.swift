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
          return ClosedMissionRow(mission: mission, blocker: Self.reopenMessage(error))
        }
      },
      hasMore: missions.count > limit)
  }

  /// The person has the buttons of the row, so a failure has only its cause and not the commands of the CLI.
  func reopenInApp(_ row: ClosedMission) async -> MissionReopenResult {
    do {
      guard try store.isCurrentClose(row) else {
        return .failed(String(localized: "This Mission changed after you opened the list. Check its latest state."))
      }
      let starts = try await reopenTeam(row.id, context: .app).starts
      if let lead = starts.first, lead.target == nil, let failure = lead.failure {
        return .interrupted(failure.error.message)
      }
      let problems = starts.compactMap { start in
        start.failure.map { start.member + ": " + $0.error.message }
      }
      return .reopened(warnings: problems + starts.flatMap(\.warnings).map(\.message))
    } catch {
      return .failed(Self.reopenMessage(error))
    }
  }

  private static func reopenMessage(_ error: any Error) -> String {
    if case MissionRefusal.worktreeChanged = error {
      return String(localized: "A different worktree is at this path now.")
    }
    let failure = failure(error).error
    return failure.code == CLIErrorCode.targetNotFound
      ? String(localized: "The worktree is gone or archived.") : failure.message
  }
}
