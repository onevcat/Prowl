import Foundation

/// What the person sees before a Mission gets a new parent (docs-ai 103.037).
nonisolated struct MissionAdoptionOffer: Equatable, Sendable {
  /// An agent that can be the parent now.
  struct Candidate: Equatable, Identifiable, Sendable {
    /// The ID of its record.
    let id: String
    let surfaceID: UUID
    let runtime: String
    let branch: String
    /// Its place in a different Mission.
    var seat: String?
  }

  let missionID: String
  let missionName: String
  /// All that moves. The adoption checks that it is still the same.
  let handover: MissionHandover
  /// The first line of the brief.
  var brief: String?
  let candidates: [Candidate]
  /// False when the parent came back since the sheet opened. Then no agent can be the parent.
  var isParentGone = true
}
