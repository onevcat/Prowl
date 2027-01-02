import Foundation
import ProwlCLIShared

/// The agents that an output refers to (contracts/mission.md, "The identity of an agent").
///
/// An output can come after a change that took effect, so a record that cannot be read is an unknown one and no error.
extension CoordinationStore {
  /// The agent in its present pane.
  func identity(ofAgent id: String) -> AgentIdentity {
    guard let record = try? agent(id: id) else { return AgentIdentity(agentID: id) }
    return AgentIdentity(
      agentID: id, paneID: record.state == .live ? record.lastPane : nil, name: agentName(record))
  }

  /// The giver or the holder of a task, nil for the person. Without a recorded agent ID only the pane is known,
  /// because a later agent can use it.
  func identity(ofParty party: String, agentID: String?) -> AgentIdentity? {
    guard case .pane(let pane) = TaskParty(stored: party) else { return nil }
    return agentID.map(identity(ofAgent:)) ?? AgentIdentity(paneID: pane.uuidString)
  }

  func identified(_ decision: TaskGateReview.Decision?) -> TaskGateReview.Decision? {
    guard var decision else { return nil }
    // The actor is an agent ID, or a party when the pane had no record.
    decision.actorAgent =
      TaskParty(stored: decision.actor) == nil
      ? identity(ofAgent: decision.actor) : identity(ofParty: decision.actor, agentID: nil)
    return decision
  }

  func identified(_ item: InboxItem) -> InboxItem {
    var item = item
    item.senderAgent = item.senderAgentID.map(identity(ofAgent:))
    return item
  }

  /// The records whose last pane is this one.
  func agents(lastIn pane: String) -> [AgentRecord] {
    let records = try? database.run("SELECT id FROM agents WHERE json_extract(body, '$.last_pane') = ?", [pane])
      .compactMap { try agent(id: $0[0]) }
    return records ?? []
  }

  /// The actor of an event in `pane`. An event has no agent ID, so the record must be the only one that fits the time:
  /// the shell that an agent leaves, and a different agent before it, can write events too.
  func identity(ofActorIn pane: String, at time: Date, among records: [AgentRecord]) -> AgentIdentity {
    let agents = records.filter { $0.created <= time && ($0.state == .live || time <= $0.changed) }
    guard agents.count == 1, let agent = agents.first else { return AgentIdentity(paneID: pane) }
    return AgentIdentity(agentID: agent.id, paneID: pane, name: agentName(agent))
  }
}
