import Foundation

/// The place of an agent in a Mission.
nonisolated struct MissionMembership: Sendable, Equatable {
  let missionID: String
  var isLead = false
  /// The agent that started the Mission. Nil when the person did.
  var parentAgentID: String?
}

/// An agent as the policy sees it. A coordinator has no membership.
nonisolated struct MissionParty: Sendable, Equatable {
  let agentID: String?
  var membership: MissionMembership?

  /// An unknown ID is never a match.
  func isSame(as other: MissionParty) -> Bool { agentID != nil && agentID == other.agentID }

  func isParent(of other: MissionParty) -> Bool {
    guard let agentID, let mission = other.membership else { return false }
    return mission.isLead && mission.parentAgentID == agentID
  }
}

/// Who runs a command.
nonisolated enum MissionCaller: Sendable, Equatable {
  /// The phone, or the CLI in a Prowl pane that has no agent and that no agent made.
  case person
  /// `isItself` is false in a pane that the agent made, and in the pane of an earlier launch of a
  /// member. Such a pane of a member has the limits of the member and none of its authority: it
  /// does not speak, start, or settle anything.
  case agent(MissionParty, isItself: Bool)
  /// Prowl does not assume that an unknown caller is the person.
  case unknown
}

/// The pane that a command acts on.
nonisolated struct MissionTarget: Sendable, Equatable {
  /// Nil for a pane that has only a shell.
  let party: MissionParty?
  /// The agent that made the pane.
  var maker: MissionParty?
  /// Only for `cancelTask`. Nil when the person gave the task.
  var giverAgentID: String?

  /// A pane that a member made is a part of its Mission too.
  var isInMission: Bool { party?.membership != nil || maker?.membership != nil }
}

nonisolated enum MissionSpeakerAction: Sendable, Equatable {
  /// Text or keys: `send`, `key`, `agents input`.
  case type
  case message
  /// `agents dispatch`.
  case dispatch
  /// `task move`: the target gets the task.
  case moveTask
  case close
  /// `create --profile`, `agents resume`.
  case startAgent
  /// `workflow run`: the target is the source pane. Nil when the source is only a worktree.
  case startWorkflow(fromCallerPane: Bool)
  /// `workflow run`: the target is an open pane that takes a role.
  case takeWorkflowRole
  /// `workflow deliver` for a step of another pane.
  case deliverForRole
  case cancelWorkflow
  /// A command that uses the authority of the caller for a task.
  case task
  /// `mission report`: the lead to its parent. The target is the lead of the Mission.
  case report
  /// `mission report --kind question`. A coordinator has this too, and the store knows which agent is one.
  case ask
  /// `mission reply`: the parent to the lead. The target is the lead of the Mission.
  case reply
  /// `agents dispatch-abandon`. The target is the holder of the task.
  case cancelTask
}

nonisolated struct MissionBoundaryRefusal: Error, Sendable, Equatable {
  let message: String
}

/// Who can speak to whom (docs-ai 103, "Channels and delivery"). It applies only when the
/// caller or the target is in a Mission: all other commands work as they do with no Mission.
nonisolated enum MissionSpeakerPolicy {
  static func refusal(
    _ action: MissionSpeakerAction, from caller: MissionCaller, to target: MissionTarget? = nil
  ) -> MissionBoundaryRefusal? {
    switch caller {
    case .person:
      return nil
    case .unknown:
      guard target?.isInMission == true else { return nil }
      return .init(
        message: "This pane belongs to a Mission, and Prowl cannot identify the caller. "
          + "Run the command in a Prowl pane that has no agent, or type in the pane.")
    case .agent(let sender, let isItself):
      return refusal(action, from: sender, isItself: isItself, to: target)
    }
  }

  private static func refusal(
    _ action: MissionSpeakerAction, from sender: MissionParty, isItself: Bool, to target: MissionTarget?
  ) -> MissionBoundaryRefusal? {
    if sender.membership != nil, !isItself {
      return .init(
        message:
          "This pane belongs to a member of a Mission. Run the command in the current pane of the member itself. "
          + "After a resume, Prowl must first confirm the session there. Try again in a moment."
      )
    }
    switch action {
    case .startAgent:
      guard sender.membership != nil else { return nil }
      return .init(
        message: "A member of a Mission does not start agents with this command. "
          + "Use prowl mission assign for a seat (with --resume for a member that is gone), "
          + "or prowl mission start for a separate piece of work.")
    case .startWorkflow, .takeWorkflowRole, .deliverForRole, .cancelWorkflow:
      return workflowRefusal(action, from: sender, to: target)
    case .task:
      // The task checks who its giver and its holder are.
      return nil
    case .close:
      guard target?.isInMission == true, !isMaker(sender, of: target) else { return nil }
      return .init(
        message: "An agent does not close a pane of a Mission. "
          + "Use prowl mission dismiss for a member, or prowl mission close for the Mission.")
    case .report, .ask, .reply, .cancelTask:
      return authorityRefusal(action, from: sender, isItself: isItself, to: target)
    case .type, .message, .dispatch, .moveTask:
      guard let target else { return nil }
      guard let receiver = target.party else { return shellRefusal(from: sender, to: target) }
      guard sender.membership != nil || receiver.membership != nil else { return nil }
      return speechRefusal(action, from: sender, to: receiver)
    }
  }

  private static func authorityRefusal(
    _ action: MissionSpeakerAction, from sender: MissionParty, isItself: Bool, to target: MissionTarget?
  ) -> MissionBoundaryRefusal? {
    switch action {
    case .report where !(isItself && isLead(sender, target)):
      .init(message: "Only the lead of a Mission reports to its parent, from its own pane.")
    case .ask where !isItself || sender.membership != nil && !isLead(sender, target):
      .init(message: "Only a coordinator or the lead of a Mission asks with this command, from its own pane.")
    case .reply where !(isItself && isParent(sender, target)):
      .init(
        message: "Only the parent of a Mission replies to its lead, from its own pane."
          + (isLead(sender, target)
            ? " When you asked the person and they answered in this pane, add --from-person." : ""))
    case .cancelTask where !(isItself && isGiver(sender, target)):
      .init(message: "Only the agent that gave this task, or the person, cancels it.")
    default:
      nil
    }
  }

  private static func workflowRefusal(
    _ action: MissionSpeakerAction, from sender: MissionParty, to target: MissionTarget?
  ) -> MissionBoundaryRefusal? {
    guard sender.membership != nil || target?.isInMission == true else { return nil }
    if action == .deliverForRole {
      return .init(message: "Only the person or the pane of the role delivers a step of this workflow run.")
    }
    if case .startWorkflow(let fromCallerPane) = action, sender.membership != nil {
      return fromCallerPane
        ? nil : .init(message: "A member of a Mission runs a workflow only with its own pane as the source.")
    }
    guard !isMaker(sender, of: target) else { return nil }
    if action == .cancelWorkflow {
      return .init(message: "Only the person or the member that started this workflow run cancels it.")
    }
    guard sender.membership != nil else {
      return .init(message: "This pane belongs to a Mission. Only its member starts a workflow with it.")
    }
    return .init(message: "In a workflow of a member of a Mission, the roles are new panes, or panes that it made.")
  }

  /// A command that a member types into the shell of the person would run as the person.
  private static func shellRefusal(from sender: MissionParty, to target: MissionTarget) -> MissionBoundaryRefusal? {
    guard !isMaker(sender, of: target) else { return nil }
    if sender.membership != nil {
      return .init(message: "A member of a Mission types only into shell panes that it made.")
    }
    guard target.isInMission else { return nil }
    return .init(message: "A member of a Mission made this pane. Only that member types into it.")
  }

  private static func speechRefusal(
    _ action: MissionSpeakerAction, from sender: MissionParty, to receiver: MissionParty
  ) -> MissionBoundaryRefusal? {
    if sender.isParent(of: receiver) {
      return .init(
        message: "To speak to the lead of a Mission that you started, use prowl mission reply, "
          + "prowl task return or accept, or prowl mission assign for new work.")
    }
    if receiver.isParent(of: sender) {
      return .init(message: "To speak to the parent of your Mission, use prowl mission report.")
    }
    guard let mission = sender.membership else {
      return .init(message: "This pane belongs to a Mission. Only its members and its parent speak to it.")
    }
    guard mission.missionID == receiver.membership?.missionID else {
      return .init(
        message: "A member speaks only to the members of its Mission. "
          + (mission.isLead
            ? "Use prowl mission report to reach the parent." : "Tell your lead with prowl message."))
    }
    switch action {
    case .message, .moveTask:
      return nil
    case .dispatch where mission.isLead:
      return .init(message: "Give work to a member with prowl mission assign.")
    default:
      return .init(message: "Members of a Mission speak to each other with prowl message.")
    }
  }

  private static func isLead(_ sender: MissionParty, _ target: MissionTarget?) -> Bool {
    guard let lead = target?.party, lead.membership?.isLead == true else { return false }
    return sender.isSame(as: lead)
  }

  private static func isParent(_ sender: MissionParty, _ target: MissionTarget?) -> Bool {
    target?.party.map(sender.isParent) == true
  }

  private static func isGiver(_ sender: MissionParty, _ target: MissionTarget?) -> Bool {
    sender.agentID != nil && sender.agentID == target?.giverAgentID
  }

  private static func isMaker(_ sender: MissionParty, of target: MissionTarget?) -> Bool {
    target?.maker?.isSame(as: sender) == true
  }
}
