import Foundation
import Testing

@testable import Prowl

struct MissionSpeakerPolicyTests {
  private typealias Policy = MissionSpeakerPolicy

  private nonisolated static let coordinator = MissionParty(agentID: "coordinator")
  private nonisolated static let outsider = MissionParty(agentID: "outsider")
  private nonisolated static let lead = member("lead", isLead: true)
  private nonisolated static let dev = member("dev")
  /// A Mission that `lead` started.
  private nonisolated static let childLead = member("child-lead", mission: "child", isLead: true, parent: "lead")
  private nonisolated static let childDev = member("child-dev", mission: "child", parent: "lead")
  private nonisolated static let speech: [MissionSpeakerAction] = [.type, .message, .dispatch, .moveTask]
  private nonisolated static let everyAction: [MissionSpeakerAction] =
    speech + [
      .close, .startAgent, .task, .startWorkflow(fromCallerPane: false), .takeWorkflowRole, .deliverForRole,
      .cancelWorkflow,
    ]

  private nonisolated static func member(
    _ id: String, mission: String = "root", isLead: Bool = false, parent: String? = "coordinator"
  ) -> MissionParty {
    .init(agentID: id, membership: .init(missionID: mission, isLead: isLead, parentAgentID: parent))
  }

  private func refusal(
    _ action: MissionSpeakerAction, _ sender: MissionParty, _ target: MissionTarget?, isItself: Bool = true
  ) -> String? {
    Policy.refusal(action, from: .agent(sender, isItself: isItself), to: target)?.message
  }

  @Test(arguments: everyAction)
  func thePersonIsNeverRefused(action: MissionSpeakerAction) {
    for party in [Self.lead, Self.dev, Self.outsider, nil] {
      #expect(Policy.refusal(action, from: .person, to: .init(party: party)) == nil)
    }
  }

  @Test(arguments: everyAction)
  func nothingChangesOutsideMissions(action: MissionSpeakerAction) {
    let targets: [MissionTarget?] = [
      nil, .init(party: nil), .init(party: Self.coordinator), .init(party: Self.outsider),
      .init(party: nil, maker: Self.outsider), .init(party: .init(agentID: nil)),
    ]
    for target in targets {
      #expect(Policy.refusal(action, from: .unknown, to: target) == nil)
      for sender in [Self.coordinator, Self.outsider, MissionParty(agentID: nil)] {
        #expect(refusal(action, sender, target) == nil)
        #expect(refusal(action, sender, target, isItself: false) == nil)
      }
    }
  }

  @Test(arguments: speech + [.close])
  func anUnknownCallerDoesNotReachAMember(action: MissionSpeakerAction) {
    #expect(Policy.refusal(action, from: .unknown, to: .init(party: Self.dev))?.message.contains("identify") == true)
  }

  @Test(arguments: speech)
  func membersOfOneMissionUseMessages(action: MissionSpeakerAction) {
    for (sender, receiver) in [(Self.lead, Self.dev), (Self.dev, Self.lead)] {
      let message = refusal(action, sender, .init(party: receiver))
      #expect((message == nil) == [.message, .moveTask].contains(action))
    }
    #expect(refusal(.dispatch, Self.lead, .init(party: Self.dev))?.contains("mission assign") == true)
    #expect(refusal(.type, Self.lead, .init(party: Self.dev))?.contains("prowl message") == true)
  }

  @Test(arguments: speech)
  func aParentAndALeadUseReportsAndReplies(action: MissionSpeakerAction) {
    for (parent, lead) in [(Self.coordinator, Self.lead), (Self.lead, Self.childLead)] {
      #expect(refusal(action, parent, .init(party: lead))?.contains("mission reply") == true)
      #expect(refusal(action, lead, .init(party: parent))?.contains("mission report") == true)
    }
  }

  @Test(arguments: speech)
  func noOneElseCrossesTheBoundary(action: MissionSpeakerAction) {
    let pairs = [
      (Self.dev, Self.coordinator), (Self.dev, Self.outsider), (Self.lead, Self.outsider),
      (Self.dev, Self.childLead), (Self.dev, Self.childDev), (Self.lead, Self.childDev),
      (Self.childDev, Self.lead), (Self.childDev, Self.dev), (Self.childLead, Self.coordinator),
      (Self.outsider, Self.dev), (Self.outsider, Self.lead), (Self.coordinator, Self.dev),
      (Self.coordinator, Self.childLead), (MissionParty(agentID: nil), Self.lead),
    ]
    for (sender, receiver) in pairs {
      #expect(refusal(action, sender, .init(party: receiver)) != nil, "\(sender) → \(receiver)")
    }
  }

  @Test func onlyTheLeadReportsAndOnlyTheParentReplies() {
    for (parent, lead) in [(Self.coordinator, Self.lead), (Self.lead, Self.childLead)] {
      let mission = MissionTarget(party: lead)
      #expect(refusal(.report, lead, mission) == nil)
      #expect(refusal(.reply, parent, mission) == nil)
      for action in [MissionSpeakerAction.report, .reply] {
        #expect(Policy.refusal(action, from: .person, to: mission) == nil)
        #expect(Policy.refusal(action, from: .unknown, to: mission) != nil)
        #expect(refusal(action, lead, mission, isItself: false) != nil)
        #expect(refusal(action, parent, mission, isItself: false) != nil)
        for other in [Self.dev, Self.childDev, Self.outsider, MissionParty(agentID: nil)] {
          #expect(refusal(action, other, mission) != nil)
        }
      }
      #expect(refusal(.report, parent, mission) != nil)
      #expect(refusal(.reply, lead, mission) != nil)
    }
  }

  /// The store knows which agent outside of a Mission is a coordinator.
  @Test func theLeadAndAgentsOutsideAsk() {
    for asker in [Self.lead, Self.childLead, Self.coordinator, Self.outsider] {
      #expect(refusal(.ask, asker, .init(party: asker)) == nil)
      #expect(refusal(.ask, asker, .init(party: asker), isItself: false) != nil)
    }
    #expect(refusal(.ask, Self.dev, .init(party: Self.dev)) != nil)
    #expect(Policy.refusal(.ask, from: .unknown, to: .init(party: Self.lead)) != nil)
  }

  @Test func onlyTheGiverCancelsATaskOfAMission() {
    let action = MissionSpeakerAction.cancelTask
    let task = MissionTarget(party: Self.dev, giverAgentID: Self.lead.agentID)
    #expect(refusal(action, Self.lead, task) == nil)
    #expect(Policy.refusal(action, from: .person, to: task) == nil)
    #expect(Policy.refusal(action, from: .unknown, to: task) != nil)
    #expect(refusal(action, Self.lead, task, isItself: false) != nil)
    for other in [Self.dev, Self.coordinator, Self.outsider, MissionParty(agentID: nil)] {
      #expect(refusal(action, other, task) != nil)
    }
    // The person gave it.
    #expect(refusal(action, MissionParty(agentID: nil), .init(party: Self.dev)) != nil)
  }

  @Test func anUnknownParentIsNotAMatchForAnUnknownAgent() {
    let lead = Self.member("lead", isLead: true, parent: nil)
    #expect(!MissionParty(agentID: nil).isParent(of: lead))
    #expect(!MissionParty(agentID: nil).isSame(as: .init(agentID: nil)))
  }

  @Test func aMemberTypesOnlyIntoShellsThatItMade() {
    #expect(refusal(.type, Self.dev, .init(party: nil)) != nil)
    #expect(refusal(.type, Self.dev, .init(party: nil, maker: Self.lead)) != nil)
    #expect(refusal(.type, Self.dev, .init(party: nil, maker: Self.dev)) == nil)
  }

  @Test(arguments: speech + [.close])
  func onlyItsMakerReachesTheShellOfAMember(action: MissionSpeakerAction) {
    let shell = MissionTarget(party: nil, maker: Self.dev)
    #expect(refusal(action, Self.dev, shell) == nil)
    for sender in [Self.lead, Self.coordinator, Self.outsider] {
      #expect(refusal(action, sender, shell) != nil)
    }
    #expect(Policy.refusal(action, from: .unknown, to: shell) != nil)
    #expect(Policy.refusal(action, from: .person, to: shell) == nil)
  }

  @Test(arguments: everyAction)
  func aPaneThatAMemberMadeHasNoAuthority(action: MissionSpeakerAction) {
    for target in [nil, .init(party: Self.lead), .init(party: nil, maker: Self.dev)] as [MissionTarget?] {
      #expect(refusal(action, Self.dev, target, isItself: false) != nil)
    }
  }

  @Test func onlyAMemberIsStoppedFromStartingAgents() {
    #expect(refusal(.startAgent, Self.lead, nil)?.contains("--resume") == true)
    #expect(refusal(.startAgent, Self.dev, nil, isItself: false) != nil)
    #expect(refusal(.startAgent, Self.coordinator, nil) == nil)
  }

  @Test func aMemberRunsAWorkflowOnlyWithItsOwnPanes() {
    let reviewer = MissionTarget(party: Self.member("reviewer"), maker: Self.dev)
    let source = MissionSpeakerAction.startWorkflow(fromCallerPane: false)
    #expect(refusal(.startWorkflow(fromCallerPane: true), Self.dev, .init(party: Self.dev)) == nil)
    // A pane that the member made takes a role, but is not the source.
    #expect(refusal(source, Self.dev, reviewer) != nil)
    #expect(refusal(.takeWorkflowRole, Self.dev, reviewer) == nil)
    // The same party in another pane is an earlier launch of the member.
    for target in [
      nil, .init(party: Self.dev), .init(party: Self.lead), .init(party: Self.outsider), .init(party: nil),
    ]
      as [MissionTarget?]
    {
      #expect(refusal(source, Self.dev, target) != nil)
      #expect(refusal(.takeWorkflowRole, Self.dev, target) != nil)
    }
    for action in [source, .takeWorkflowRole] {
      for target in [.init(party: Self.dev), reviewer] {
        #expect(refusal(action, Self.outsider, target) != nil)
        #expect(refusal(action, Self.coordinator, target) != nil)
        #expect(Policy.refusal(action, from: .unknown, to: target) != nil)
      }
    }
  }

  @Test func onlyThePersonDeliversForARoleOfAMission() {
    let run = MissionTarget(party: nil, maker: Self.dev)
    for sender in [Self.dev, Self.lead, Self.coordinator, Self.outsider] {
      #expect(refusal(.deliverForRole, sender, run) != nil)
      #expect((refusal(.cancelWorkflow, sender, run) == nil) == (sender == Self.dev))
    }
    // The run of an agent in no Mission.
    let other = MissionTarget(party: Self.outsider, maker: Self.outsider)
    #expect(refusal(.deliverForRole, Self.dev, other) != nil)
    #expect(refusal(.cancelWorkflow, Self.dev, other) != nil)
  }

  @Test func aMemberSettlesItsTasks() {
    #expect(refusal(.task, Self.lead, nil) == nil)
  }

  @Test func anAgentDoesNotCloseAPaneOfAMission() {
    for sender in [Self.lead, Self.dev, Self.coordinator, Self.outsider] {
      #expect(refusal(.close, sender, .init(party: Self.dev))?.contains("mission dismiss") == true)
    }
    // The pane of a workflow that the member started.
    let reviewer = MissionTarget(party: Self.member("reviewer"), maker: Self.dev)
    #expect(refusal(.close, Self.dev, reviewer) == nil)
    #expect(refusal(.close, Self.lead, reviewer) != nil)
    #expect(refusal(.close, Self.dev, .init(party: nil, maker: Self.dev)) == nil)
  }
}
