import Foundation
import ProwlCLIShared

/// An open question that only the person can answer. It is not stored: it is there while the question is open.
nonisolated struct NeedsYouItem: Equatable {
  let id: String
  let kind: MissionQuestionKind
  let missionID: String?
  let askerAgentID: String
  let taskID: String?
  let text: String
}

nonisolated enum MissionReportFailure: Error, Equatable {
  /// The pane is not the pane of the lead of an open Mission.
  case notLead
}

nonisolated struct MissionProgress: Equatable {
  let time: Date
  let text: String
}

/// The lead of a Mission speaks to the party above it (docs-ai 103.032).
extension CoordinationStore {
  /// The person as the receiver of a question. No agent record has this ID, and the person has no turn that
  /// ends, so no reminder and no "no answer" applies.
  static let personID = "person"

  func reportQuestion(
    id: String, kind: MissionQuestionKind, from sender: (pane: UUID, label: String), taskID: String?, text: String
  ) throws -> (missionID: String, receipt: QuestionReceipt) {
    let (lead, mission) = try reportingLead(at: sender.pane)
    // The task excuses its holder while the question is open, so it must have the link when there is no doubt.
    let task = try questionTask(taskID ?? onlyTask(heldBy: lead), askedBy: sender.pane, agentID: lead)
    var item = InboxItem(id: id, kind: .question, sender: sender.label, senderAgentID: lead, wake: true, task: task)
    item.missionID = mission.id
    item.questionKind = kind
    let receiver = kind == .approval ? Self.personID : Self.receiverID(mission.parent)
    return (mission.id, try openQuestion(item, from: lead, to: receiver, text: text))
  }

  /// Returns the Mission.
  func reportProgress(from sender: (pane: UUID, label: String), text: String) throws -> String {
    let (lead, mission) = try reportingLead(at: sender.pane)
    var item = InboxItem(
      id: UUID().uuidString, kind: .progress, sender: sender.label, senderAgentID: lead, wake: false)
    item.missionID = mission.id
    try writeBody(text) { name in
      try event("mission.progress", id: mission.id, actor: Self.actor)
      try insertInbox(item, for: Self.receiverID(mission.parent), name: name, actor: Self.actor)
    }
    return mission.id
  }

  func latestProgress(of missionID: String) throws -> MissionProgress? {
    let row = try database.run(
      """
      SELECT e.time, i.body FROM inbox_items i JOIN events e ON e.record_id = i.id AND e.kind = 'inbox.queued'
      WHERE json_extract(i.header, '$.kind') = 'progress' AND json_extract(i.header, '$.mission') = ?
      ORDER BY i.rowid DESC LIMIT 1
      """, [missionID]
    ).first
    guard let row else { return nil }
    guard let time = Double(row[0]) else { throw Failure.invalidRecord }
    return .init(time: Date(timeIntervalSinceReferenceDate: time), text: try readBody(row[1]))
  }

  func needsYou() throws -> [NeedsYouItem] {
    try database.run(
      """
      SELECT q.id, q.asker, q.task_id, i.header, i.body FROM questions q JOIN inbox_items i ON i.id = q.id
      WHERE q.receiver = ? AND q.state = 'open' ORDER BY q.rowid
      """, [Self.personID]
    ).map { row in
      let item = try JSONDecoder().decode(InboxItem.self, from: Data(row[3].utf8))
      return NeedsYouItem(
        id: row[0], kind: item.questionKind ?? .judgment, missionID: item.missionID, askerAgentID: row[1],
        taskID: row[2].isEmpty ? nil : row[2], text: try readBody(row[4]))
    }
  }

  /// Who gets a question that `agentID` passes on. Nil when the agent has no place in the tree of Missions.
  func partyAbove(_ agentID: String, isReport: Bool) throws -> (receiver: String, missionID: String?)? {
    if let member = try missionMember(agentID: agentID), let mission = try mission(id: member.missionID),
      mission.state != .closed
    {
      if member.isLead { return (Self.receiverID(mission.parent), mission.id) }
      // Only the lead speaks for the Mission.
      return try missionMembers(of: mission.id).first(where: \.isLead)?.agentID.map { ($0, mission.id) }
    }
    // A coordinator is the root of a tree. Its other questions follow the tasks, as they do with no Mission.
    return isReport ? (Self.personID, nil) : nil
  }

  /// Runs in the transaction that closes the Mission.
  func withdrawQuestions(ofMission missionID: String, actor: String) throws -> [TaskNotice] {
    let rows = try database.run(
      """
      SELECT q.id FROM questions q JOIN mission_members m ON m.agent_id = q.asker
      WHERE m.mission_id = ? AND q.state = 'open' ORDER BY q.rowid
      """, [missionID])
    return try rows.flatMap { try withdrawChain(from: question(id: $0[0]), actor: actor, caller: nil) }
  }

  private func reportingLead(at pane: UUID) throws -> (agentID: String, mission: MissionRecord) {
    guard let agentID = inboxOwner(at: pane), let member = try missionMember(agentID: agentID), member.isLead,
      let mission = try mission(id: member.missionID), mission.state != .closed
    else { throw MissionReportFailure.notLead }
    return (agentID, mission)
  }

  private func onlyTask(heldBy agentID: String) throws -> String? {
    let rows = try database.run(
      """
      SELECT id FROM dispatches WHERE state = 'pending' AND json_extract(binding, '$.agent_id') = ?
        AND json_extract(binding, '$.task') IS NOT NULL LIMIT 2
      """, [agentID])
    return rows.count == 1 ? rows[0][0] : nil
  }

  private static func receiverID(_ parent: MissionParent) -> String {
    switch parent {
    case .person: personID
    case .agent(let id): id
    }
  }
}
