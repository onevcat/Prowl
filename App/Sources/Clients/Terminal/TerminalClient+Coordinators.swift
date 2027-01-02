import Foundation
import ProwlCLIShared

/// The answer to a start in the form of New Mission.
enum NewMissionStart {
  /// Nothing is saved, so the form must keep the request.
  case refused(String, needsProfile: Bool = false)
  /// The row is saved. The pane is nil when the start failed, and the row has the reason then.
  case saved(replacing: UUID? = nil, launch: @MainActor @Sendable () async -> AgentPane?)
}

/// The answer to the start of one Mission in the form.
enum NewMissionLeadStart {
  /// No Mission stays, so the form must keep the text.
  case refused(String, needsProfile: Bool = false)
  case started(AgentPane?)
}

extension TerminalClient {
  /// Adds the acts of the person on a coordinator. There are none while Missions are off.
  func coordinators(_ manager: WorktreeTerminalManager) -> Self {
    var client = self
    client.newMissionRequest = { [weak manager] id in try? manager?.coordinators?.request(of: id) }
    client.closeReplacedPane = { [weak manager] in manager?.closeReplacedPane($0) }
    client.startCoordinator = { [weak manager] request, id in
      guard let coordinators = manager?.coordinators else { return .refused(NeedsYouFailure.other.message) }
      do {
        let saved = try coordinators.save(request, retrying: id)
        return .saved(replacing: saved.replacing) { [weak manager] in
          let started = await coordinators.launch(saved.row, inBackground: true)
          return started.agentID.flatMap { manager?.pane(ofAgent: $0) }
        }
      } catch {
        let refusal = error as? NewMissionRefusal
        return .refused(
          Self.message(of: error), needsProfile: refusal == .profileMissing || refusal == .runtimeNotSupported)
      }
    }
    client.startMission = { [weak manager] lead in
      guard let start = manager?.startMission else { return .refused(NeedsYouFailure.other.message) }
      do {
        let mission = try await start(
          .init(
            seats: [.init(name: MissionStartInput.lead, profile: lead.profileID)], place: .existing(lead.worktreeID),
            brief: lead.text, name: lead.name)
        ).mission
        let pane = mission.members.first(where: \.lead)?.paneID.flatMap(UUID.init(uuidString:))
        return .started(pane.flatMap { manager?.pane(at: $0) })
      } catch let error as MissionStartUnread {
        // An open form would ask for a second Mission. The list may not show this one, so its pane matters.
        return .started(error.pane.flatMap { manager?.pane(at: $0) })
      } catch {
        return Self.refusal(of: error)
      }
    }
    client.missionUsing = { [weak manager] worktreeID in
      (try? manager?.missions?.missions(using: worktreeID))?.first?.name
    }
    client.asksNewMissionTrust = { profile, worktree in
      let home = AgentProfileLaunchPlanner.dedicatedHomeDirectory(
        for: profile.id, base: ProwlPaths.agentProfileHomesDirectory)
      let folder = worktree.map { URL(filePath: $0.path) } ?? ProwlPaths.coordinatorDirectory
      return FolderTrustCheck().question(
        for: profile, dedicatedHome: profile.bindsDedicatedHome ? home : nil, folder: folder,
        repositoryRoot: worktree.map { URL(filePath: $0.root) } ?? folder)
        != nil
    }
    client.lacksNetwork = { [weak manager] profiles, worktree in
      // The folder of the coordinators does not exist before the first start.
      let folder = worktree.map { URL(filePath: $0.path) } ?? ProwlPaths.coordinatorDirectory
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

  private static func refusal(of error: any Error) -> NewMissionLeadStart {
    switch error {
    case MissionRefusal.allPaused:
      return .refused(String(localized: "All Missions are paused."))
    case MissionRefusal.worktreeInUse:
      return .refused(String(localized: "A Mission uses this worktree."))
    case MissionRefusal.worktreeMissing:
      return .refused(String(localized: "This worktree no longer exists."))
    case MissionRefusal.liveLimit:
      let limit = MissionLimits.live
      return .refused(
        String(localized: "All Missions together have \(limit) live panes, the maximum. Close a Mission first."))
    default:
      // The words of the command line. They say what stopped the start.
      let failure = MissionTeamCommands.failure(error).error
      return .refused(failure.message, needsProfile: failure.code == CLIErrorCode.profileNotFound)
    }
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
