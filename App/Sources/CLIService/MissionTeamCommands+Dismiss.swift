import Foundation
import ProwlCLIShared

/// `mission dismiss` (docs-ai 103.034).
extension MissionTeamCommands {
  func dismiss(_ input: MissionDismissInput, context: CLICommandContext) async throws -> MissionDismissPayload {
    guard let pane = try environment.caller(context).1, let lead = try member(at: pane) else {
      throw CommandFailure(
        CLIErrorCode.missionContextRequired, "Run this command in the pane of the lead of a Mission.")
    }
    guard lead.isLead else {
      throw CommandFailure(CLIErrorCode.missionNotPermitted, "Only the lead dismisses a member.")
    }
    let found = try find(input.member, in: lead.missionID)
    guard !found.isLead else {
      throw CommandFailure(CLIErrorCode.missionNotPermitted, "The lead stays as long as its Mission.")
    }
    if let agentID = found.agentID {
      try await settle(found) { [sessions] in sessions.isSettling(agentID) }
    }
    // The member can change during the wait. No suspension comes after this.
    let member = try find(input.member, in: lead.missionID)
    if member.state == .dismissed {
      return MissionDismissPayload(mission: member.missionID, member: member.name, replayed: true)
    }
    guard member.state != .starting, let agentID = member.agentID else { throw unavailable(member) }

    let held = try heldTasks(of: agentID, in: member.missionID)
    let given = try givenTasks(by: agentID)
    let gates = try store.openGates(in: member.missionID).filter { $0.member == agentID }
    if !input.force {
      let open =
        try (held + given).compactMap(Self.item)
        + gates.map(\.item)
        + store.openQuestions(to: agentID).map { .init(kind: .question, member: member.name, id: $0) }
        + work(of: member, agentID: agentID).map { .init(kind: $0, member: member.name) }
      guard open.isEmpty else { throw Self.refusal(open, of: member) }
    }
    // The member is dismissed last, so the same command can continue after a failure.
    let unanswered = try store.endQuestions(of: agentID)
    for item in held { try cancel(item, by: pane.surfaceID) }
    for gate in gates { try store.cancelGate(gate) }
    try store.dismiss(member)
    if member.state == .live, let pane = member.pane { sessions.closePane(pane) }
    return MissionDismissPayload(
      mission: member.missionID, member: member.name, cancelled: held.map(\.record.id), unanswered: unanswered,
      warnings: given.map { item in
        MissionWarning(
          code: "TASK_WITHOUT_GIVER",
          message: "\(member.name) gave the task \(item.record.id) and does not decide on it now. "
            + "The person can decide, or bring it back with \(member.assignCommand) --resume --prompt -")
      })
  }

  private func find(_ name: String, in missionID: String) throws -> MissionMember {
    let members = try store.missionMembers(of: missionID)
    guard let member = members.first(where: { $0.name == name }) else {
      throw CommandFailure(
        CLIErrorCode.missionSeatNotFound,
        "The team has no member '\(name)'. Members: \(members.map(\.name).joined(separator: ", ")).")
    }
    return member
  }

  /// The work that a close of the pane would stop.
  private func work(of member: MissionMember, agentID: String) -> [MissionOpenWorkItem.Kind] {
    guard member.state == .live else { return [] }
    let activity = store.activity(of: member)
    // A resumed pane has no confirmed agent yet, but the resume is work.
    return (activity.isWorking || sessions.isResuming(agentID) ? [.working] : [])
      + (activity.hasBackgroundWork ? [.background] : [])
  }

  /// A submission is not one of them: its decision belongs to the giver.
  private func heldTasks(of agentID: String, in missionID: String) throws -> [AgentDispatchSnapshot] {
    try store.missionTasks(of: missionID).filter {
      $0.binding?.agentID == agentID && $0.binding?.task?.decision == nil
        && [.pending, .interrupted, .gone].contains($0.record.state)
    }
  }

  /// The open briefs of the Missions that the member started.
  private func givenTasks(by agentID: String) throws -> [AgentDispatchSnapshot] {
    try store.openMissions().filter { $0.parent == .agent(agentID: agentID) }
      .compactMap { try store.currentBrief(of: $0.id) }
  }

  private func cancel(_ item: AgentDispatchSnapshot, by lead: UUID) throws {
    let task = item.binding?.task
    _ = try tasks.reviewTask(
      TaskInput(action: .cancel, id: item.record.id, assignment: task?.assignment, submission: task?.number),
      caller: lead)
  }

  private static func item(_ snapshot: AgentDispatchSnapshot) -> MissionOpenWorkItem? {
    snapshot.binding?.task.map {
      .init(
        kind: .task, id: snapshot.record.id, assignment: $0.assignment,
        submission: snapshot.record.state == .completed ? $0.number : nil)
    }
  }

  private static func refusal(_ open: [MissionOpenWorkItem], of member: MissionMember) -> CommandFailure {
    CommandFailure(
      CommandError(
        code: CLIErrorCode.missionOpenWork,
        message: "The member \(member.name) has open work: \(open.map(\.text).joined(separator: "; ")). "
          + "Settle it first. With --force Prowl cancels the tasks of the member and closes its pane.",
        details: try? RawJSON(encoding: ["open_work": open])))
  }
}
