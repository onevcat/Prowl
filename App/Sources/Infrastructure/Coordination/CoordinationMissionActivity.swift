import Foundation

/// A person can interrupt an automatic action without starting another task. A change of either version is
/// evidence to stop, never authority to act for the person (docs-ai 103.044).
nonisolated struct MissionActivity: Codable, Equatable {
  var version = UUID()
  var humanInput = UUID()
  var time = Date()

  mutating func record(person: Bool) {
    version = UUID()
    if person { humanInput = UUID() }
    time = Date()
  }
}

extension CoordinationStore {
  func missionActivityVersion(of id: String) throws -> UUID? {
    try currentMissionActivity(of: id)?.version
  }

  func missionHumanInputVersion(of id: String) throws -> UUID? {
    try currentMissionActivity(of: id)?.humanInput
  }

  /// A snapshot ends the batch. Even a key in the same clock tick must invalidate the snapshot.
  private func currentMissionActivity(of id: String) throws -> MissionActivity? {
    inputBatch = nil
    guard pendingActivity.isEmpty else { return nil }
    return try storedActivity(of: id)
  }

  /// Only the current app process owns these panes. An agent can resume outside a closed Mission.
  func activityMission(at pane: UUID) throws -> String? {
    try database.run(
      """
      SELECT m.id FROM mission_panes p JOIN missions m ON m.id = p.mission_id
      WHERE p.surface_id != '' AND p.surface_id = ? AND m.kind = 'team' AND m.state != 'closed'
      """, [pane.uuidString]
    ).first?.first
  }

  /// The event already happened. A failed write must block the next automatic check until it is saved.
  func notePaneActivity(_ pane: UUID, person: Bool, pendingWrites: CoordinationPendingWrites) {
    if person {
      let now = ContinuousClock.now
      if let batch = inputBatch, batch.pane == pane, now < batch.end { return }
      inputBatch = (pane, now + .seconds(1))
    }
    let key = "mission-activity:\(pane):\(person)"
    guard pendingActivity.insert(key).inserted else { return }
    pendingWrites.save(
      id: key, onFailure: "Could not save the activity of a Mission.", retry: .afterAnyFailure
    ) {
      [weak self] in
      guard let self else { return }
      if let id = try activityMission(at: pane) {
        try database.transaction { try recordMissionActivity(in: id, person: person) }
      }
      pendingActivity.remove(key)
    }
  }
}
