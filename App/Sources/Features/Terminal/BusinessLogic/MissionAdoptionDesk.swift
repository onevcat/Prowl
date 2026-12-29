import Foundation
import ProwlCLIShared

private let adoptionLogger = ProwlLogger("MissionAdoption")

/// The person gives a Mission whose parent is gone to a different agent, in the app only (docs-ai 103.037).
@MainActor
struct MissionAdoptionDesk {
  let tasks: AgentDispatchStore

  /// Nil when the Mission is closed or cannot be read.
  func offer(for missionID: String) -> MissionAdoptionOffer? {
    guard let store = tasks.coordination else { return nil }
    do {
      guard let mission = try store.mission(id: missionID), ![.starting, .closed].contains(mission.state) else {
        return nil
      }
      let brief = try store.currentBrief(of: missionID).flatMap { try? tasks.prompt(for: $0) }
      return MissionAdoptionOffer(
        missionID: missionID, missionName: mission.name, handover: try store.handover(of: mission),
        brief: brief.flatMap(MissionRow.firstLine),
        candidates: try store.agents(state: .live).compactMap { try candidate($0, for: mission, in: store) },
        isParentGone: try store.hasLostParent(mission))
    } catch {
      adoptionLogger.warning("Could not read what a new parent of a Mission gets.", error: error)
      return nil
    }
  }

  /// Returns nil when the agent is the parent now, or why nothing moved.
  func adopt(_ offer: MissionAdoptionOffer, by agentID: String) -> String? {
    do {
      guard let store = tasks.coordination, let mission = try store.mission(id: offer.missionID) else {
        return String(localized: "This Mission is not open any more.")
      }
      // First the reason that the person can do nothing about: with the former parent back, nothing moves.
      try store.checkAdoption(of: mission, by: agentID)
      guard try store.handover(of: mission) == offer.handover else {
        return String(localized: "The work that waits for the parent changed. Read it again before you continue.")
      }
      try tasks.adoptMission(offer.missionID, by: agentID, actor: TaskParty.person.stored)
      return nil
    } catch MissionRefusal.parentNotGone {
      return String(localized: "The agent that started this Mission is back or starts now, so nothing moved.")
    } catch {
      return MissionCommandHandler.failure(error).error.message
    }
  }

  private func candidate(
    _ agent: AgentRecord, for mission: MissionRecord, in store: CoordinationStore
  ) throws -> MissionAdoptionOffer.Candidate? {
    guard let pane = store.inboxPane(for: agent.id) else { return nil }
    do {
      try store.checkAdoption(of: mission, by: agent.id)
    } catch is MissionRefusal {
      return nil
    }
    let member = try store.missionMember(agentID: agent.id)
    let seat = try member.flatMap { member in
      try store.mission(id: member.missionID).map { "\(member.name) · \($0.name)" }
    }
    return .init(id: agent.id, surfaceID: pane, runtime: agent.runtime, branch: agent.worktree.branch, seat: seat)
  }
}
