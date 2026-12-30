import Foundation

/// The answer to a start in the form of New Mission.
enum NewMissionStart {
  /// Nothing is saved, so the form must keep the request.
  case refused(String, needsProfile: Bool = false)
  /// The row is saved. The pane is nil when the start failed, and the row has the reason then.
  case saved(launch: @MainActor @Sendable () async -> AgentPane?)
}

extension TerminalClient {
  /// Adds the acts of the person on a coordinator. There are none while Missions are off.
  func coordinators(_ manager: WorktreeTerminalManager) -> Self {
    var client = self
    client.newMissionRequest = { [weak manager] id in try? manager?.coordinators?.request(of: id) }
    client.startCoordinator = { [weak manager] request, id in
      guard let coordinators = manager?.coordinators else { return .refused(NeedsYouFailure.other.message) }
      do {
        let coordinator = try coordinators.save(request, retrying: id)
        return .saved { [weak manager] in
          let started = await coordinators.launch(coordinator, inBackground: true)
          return started.agentID.flatMap { manager?.pane(ofAgent: $0) }
        }
      } catch {
        let refusal = error as? NewMissionRefusal
        return .refused(
          Self.message(of: error), needsProfile: refusal == .profileMissing || refusal == .runtimeNotSupported)
      }
    }
    client.asksCoordinatorTrust = { profile in
      let home = AgentProfileLaunchPlanner.dedicatedHomeDirectory(
        for: profile.id, base: ProwlPaths.agentProfileHomesDirectory)
      let folder = ProwlPaths.coordinatorDirectory
      return FolderTrustCheck().question(
        for: profile, dedicatedHome: profile.bindsDedicatedHome ? home : nil, folder: folder, repositoryRoot: folder)
        != nil
    }
    client.lacksNetwork = { [weak manager] profiles in
      // The folder does not exist before the first start.
      let folder = ProwlPaths.coordinatorDirectory
      let exists = FileManager.default.fileExists(atPath: folder.path(percentEncoded: false))
      for profile in profiles {
        let place = exists ? folder : FileManager.default.homeDirectoryForCurrentUser
        if await manager?.reachesOnlyProwl(profile, in: place) == true { return true }
      }
      return false
    }
    client.endOfFullPause = { [weak manager] in
      MissionPauseCommand.commands(in: manager?.missions).first { $0.missionID == nil && !$0.paused }
    }
    client.removeCoordinator = { [weak manager] id in
      guard let coordinators = manager?.coordinators else { return NeedsYouFailure.other.message }
      do {
        try coordinators.remove(id)
        return nil
      } catch {
        return Self.message(of: error)
      }
    }
    return client
  }

  private static func message(of error: any Error) -> String {
    switch error {
    case NewMissionRefusal.hasOpenMissions:
      String(localized: "A Mission of this coordinator is open. Close it first.")
    case NewMissionRefusal.isResuming:
      String(localized: "This coordinator is resuming. Try again in a moment.")
    case NewMissionRefusal.profileMissing:
      String(localized: "This Agent Profile no longer exists. Choose a different one.")
    case NewMissionRefusal.runtimeNotSupported:
      String(localized: "Prowl cannot continue a session of this agent. Choose a different Agent Profile.")
    case NewMissionRefusal.notFailed, NewMissionRefusal.hasSession, NewMissionRefusal.notFound:
      String(localized: "This coordinator changed. Close the form and look at its row.")
    case MissionRefusal.allPaused:
      String(localized: "All Missions are paused.")
    default:
      NeedsYouFailure.other.message
    }
  }
}
