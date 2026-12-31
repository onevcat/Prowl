import Foundation

extension TerminalClient {
  /// Adds what the Missions page does with a store of Missions.
  func missions(_ manager: WorktreeTerminalManager) -> Self { coordinators(manager).closedMissions(manager) }

  /// Adds Recently Closed. It has no history while Missions are off.
  func closedMissions(_ manager: WorktreeTerminalManager) -> Self {
    var client = self
    client.closedMissions = { [weak manager] limit in try? manager?.closedMissions?(limit) }
    client.reopenMission = { [weak manager] mission in
      await manager?.reopenMission?(mission) ?? .failed(NeedsYouFailure.other.message)
    }
    client.closedMissionEvents = { [weak manager] mission, sequence, limit in
      try? manager?.missions?.closedMissionEvents(mission, after: sequence, limit: limit)
    }
    return client
  }
}
