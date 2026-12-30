import Foundation

extension TerminalClient {
  /// Adds the acts of the person on a coordinator. There are none while Missions are off.
  func coordinators(_ manager: WorktreeTerminalManager) -> Self {
    var client = self
    client.newMissionRequest = { [weak manager] id in try? manager?.coordinators?.request(of: id) }
    client.removeCoordinator = { [weak manager] id in
      guard let coordinators = manager?.coordinators else { return NeedsYouFailure.other.message }
      do {
        try coordinators.remove(id)
        return nil
      } catch NewMissionRefusal.hasOpenMissions {
        return String(localized: "A Mission of this coordinator is open. Close it first.")
      } catch NewMissionRefusal.isResuming {
        return String(localized: "This coordinator is resuming. Try again in a moment.")
      } catch {
        return NeedsYouFailure.other.message
      }
    }
    return client
  }
}
