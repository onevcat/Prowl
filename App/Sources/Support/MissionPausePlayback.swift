#if DEBUG
  import Foundation
  import ProwlCLIShared

  /// The `pause` fixture needs six decisions by the person. Neither a CLI command nor a file can
  /// supply an ID or choose an action. The private copy only accepts the next cue in this script.
  @MainActor
  enum MissionPausePlayback {
    nonisolated static let isMessageLoop: Bool = {
      guard let root = PrivateAcceptanceCopy.root,
        let scenario = try? String(contentsOf: root.appending(path: "logs/scenario"), encoding: .utf8)
      else { return false }
      return scenario == "message-loop" || scenario.hasPrefix("message-loop quit after ")
    }()

    static func start(in store: CoordinationStore?) {
      guard ProcessInfo.processInfo.environment["PROWL_ACCEPTANCE_PAUSE"] == "1",
        let root = PrivateAcceptanceCopy.root, let store
      else { return }
      Task {
        do { try await play(in: store, at: root) } catch {
          appLogger.warning("Cannot play the Mission pause fixture.", error: error)
        }
      }
    }

    private static func play(in store: CoordinationStore, at root: URL) async throws {
      func wait(_ marker: String) async throws {
        let file = root.appending(path: marker)
        while !FileManager.default.fileExists(atPath: file.path) {
          try await Task.sleep(for: .milliseconds(100))
        }
      }

      if isMessageLoop {
        try await wait("continue-team")
        let teams = try store.openMissions()
        guard teams.count == 1, let team = teams.first, store.pauses.automatic.contains(team.id) else { return }
        try store.setPaused(false, missionID: team.id)
        return
      }
      try await wait("pause-team")
      let teams = try store.openMissions()
      guard teams.count == 1, let team = teams.first, team.state == .running else { return }
      try store.setPaused(true, missionID: team.id)
      try await wait("pause-all")
      try store.setPaused(true)
      try await wait("continue-all")
      try store.setPaused(false)
      try await wait("continue-team")
      try store.setPaused(false, missionID: team.id)

      try await wait("pause-child")
      let children = try store.openMissions().filter { $0.parentMissionID == team.id }
      guard children.count == 1, let child = children.first, child.state == .running else { return }
      try store.setPaused(true, missionID: child.id)
      try await wait("continue-child")
      try store.setPaused(false, missionID: child.id)
    }
  }
#endif
