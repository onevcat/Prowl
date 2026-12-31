import Foundation

extension TerminalClient {
  /// Adds Recently Closed. It has no history while Missions are off.
  func closedMissions(_ manager: WorktreeTerminalManager) -> Self {
    var client = self
    client.closedMissions = { [weak manager] limit in try? manager?.closedMissions?(limit) }
    client.reopenMission = { [weak manager] mission in
      await manager?.reopenMission?(mission) ?? .failed(NeedsYouFailure.other.message)
    }
    return client
  }
}
