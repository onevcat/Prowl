import Foundation
import ProwlCLIShared

/// An explicit change, not a toggle. An old menu item must not undo a more recent choice.
nonisolated struct MissionPauseCommand: Identifiable, Equatable, Sendable {
  let missionID: String?
  let paused: Bool
  let title: String
  let detail: String

  var id: String { "mission.\(paused ? "pause" : "continue").\(missionID.map { "one.\($0)" } ?? "all")" }

  var icon: String { paused ? "pause.circle" : "play.circle" }

  /// Use the manager's feature-gated store. Even with no open Missions the global switch must be reachable.
  @MainActor static func commands(in store: CoordinationStore?) -> [Self] {
    guard let store else { return [] }
    let pauses = store.pauses
    let global = Self(
      missionID: nil, paused: !pauses.all,
      title: pauses.all ? String(localized: "Resume All Missions") : String(localized: "Pause All Missions"),
      detail: pauses.all
        ? String(localized: "Missions paused separately will stay paused.")
        : String(localized: "Stop new starts and automatic delivery. Current turns can finish."))
    // The global switch comes from committed state, even when the roster cannot be read.
    let missions: [MissionRecord]
    do {
      missions = try store.openMissions().filter { $0.state != .starting }
    } catch {
      ProwlLogger("Missions").warning("Could not load individual pause controls.", error: error)
      return [global]
    }
    return [global]
      + missions.map { mission in
        let held = pauses.individual.contains(mission.id)
        let title: String
        if pauses.automatic.contains(mission.id) {
          title = String(localized: "End Automatic Pause: \(mission.name)")
        } else if held && pauses.all {
          title = String(localized: "Remove Individual Pause: \(mission.name)")
        } else if held {
          title = String(localized: "Resume Mission: \(mission.name)")
        } else {
          title = String(localized: "Pause Mission: \(mission.name)")
        }
        let detail = pauses.all ? String(localized: "All Missions are paused. ID: \(mission.id)") : mission.id
        return Self(missionID: mission.id, paused: !held, title: title, detail: detail)
      }
  }
}
