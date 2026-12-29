import Foundation
import ProwlCLIShared

/// The buttons of the app that bring a lead back (docs-ai 103.037).
extension MissionTeamCommands {
  /// Runs the command as the person. Returns nil when the lead is back, or why it is not.
  func recover(_ missionID: String, _ recovery: MissionRecovery) async -> String? {
    do {
      // The CLI can bring the lead back before the app removes the button. "New Session" would close that lead.
      guard let mission = try store.mission(id: missionID),
        try store.missionFacts(of: mission, needsYou: []).recoveries.contains(recovery)
      else { return String(localized: "This Mission changed, so nothing started.") }
      switch recovery {
      case .resumeMission: _ = try await resumeTree(missionID, context: .app)
      case .resumeLead: _ = try await assignLead(of: missionID, .resume)
      case .newSession: _ = try await assignLead(of: missionID, .new)
      }
      return nil
    } catch {
      let failure = MissionCommandHandler.failure(error).error
      // The command says only that the lead is not there. Its result has the cause.
      let result = try? failure.details?.decode(as: MissionResumePayload.self)
      let mission = result?.missions.first { $0.id == missionID }
      let cause = mission?.members.first { $0.name == MissionSeat.lead }?.problem ?? mission?.problem
      return cause ?? failure.message
    }
  }

  private func assignLead(
    of missionID: String, _ session: MissionAssignInput.Session
  ) async throws -> MissionAssignPayload {
    try await assign(MissionAssignInput(target: MissionSeat.lead, mission: missionID, session: session), context: .app)
  }
}
