#if DEBUG
  import Foundation

  /// The gate-run fixture cannot confirm a forced close through the CLI. Only its private copy can
  /// replay this single action, with one open Mission and a reviewer pane belonging to its gate.
  @MainActor
  enum GateClosePlayback {
    static func start(in store: CoordinationStore?, closer: @escaping () -> MissionCloser) {
      guard ProcessInfo.processInfo.environment["PROWL_ACCEPTANCE_GATE_CLOSE"] == "1",
        let root = PrivateAcceptanceCopy.root, let store
      else { return }
      Task {
        do {
          let cue = root.appending(path: "close-gate")
          while !FileManager.default.fileExists(atPath: cue.path) {
            try await Task.sleep(for: .milliseconds(100))
          }
          let missions = try store.openMissions()
          let gates = try store.runningGates()
          guard missions.count == 1, let team = missions.first, gates.count == 1,
            let gate = gates.first, gate.mission == team.id, let run = gate.run,
            try store.missionWorkflowPanes(of: team.id).contains(where: { $0.0.runID == run && $0.1 != nil })
          else { return }
          try closer().forceClose(missions)
        } catch {
          appLogger.warning("Cannot play the gate close fixture.", error: error)
        }
      }
    }
  }
#endif
