#if DEBUG
  import Foundation
  import ProwlCLIShared

  /// The button of New Mission is a later slice. The private copy of the acceptance starts a coordinator from a cue
  /// file, one after the other. A CLI command does not exist: an agent must not start a coordinator.
  @MainActor
  enum NewMissionPlayback {
    private struct Cue: Decodable {
      /// The name of a Profile.
      let profile: String
      let text: String
      let repositories: [String]?
      /// The ID of a row whose start failed.
      let retry: String?
    }

    static func start(
      _ launcher: CoordinatorLauncher, profiles: @escaping @MainActor () -> [AgentProfile],
      isReady: @escaping @MainActor () -> Bool
    ) {
      guard ProcessInfo.processInfo.environment["PROWL_ACCEPTANCE_NEW_MISSION"] == "1",
        let root = PrivateAcceptanceCopy.root
      else { return }
      let cue = root.appending(path: "new-mission.json")
      let result = root.appending(path: "new-mission-result.txt")
      Task {
        while true {
          try await Task.sleep(for: .milliseconds(100))
          guard isReady(), let data = try? Data(contentsOf: cue) else { continue }
          var line: String
          do {
            try FileManager.default.removeItem(at: cue)
            let cue = try JSONDecoder().decode(Cue.self, from: data)
            let request = NewMissionRequest(
              text: cue.text, profileID: profiles().first { $0.name == cue.profile }?.id.uuidString ?? "",
              repositories: cue.repositories)
            let row: NewMissionCoordinator
            if let id = cue.retry {
              row = try await launcher.retry(id, with: request)
            } else {
              row = try await launcher.start(request)
            }
            line = "\(row.id) \(row.state.rawValue) \(row.failure.map { "\($0)" } ?? "")"
          } catch {
            line = "refused \(error)"
          }
          try Data(line.utf8).write(to: result, options: .atomic)
        }
      }
    }
  }
#endif
