import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// Each output that refers to an agent names its record, its pane and its name.
@MainActor
struct AgentIdentityTests {
  private let team: MissionTeamFixture

  init() throws {
    team = try MissionTeamFixture()
    nameAgents()
  }

  private func nameAgents() {
    team.store.agentName = { "Name of \($0.id)" }
  }

  private func identity(_ id: String, _ pane: UUID?) -> AgentIdentity {
    .init(agentID: id, paneID: pane?.uuidString, name: "Name of \(id)")
  }

  private func status(_ id: String) async throws -> MissionStatus {
    try #require(try await team.run(.status(id: id), from: team.person).get(MissionStatusPayload.self).missions.first)
  }

  private func events(_ id: String) async throws -> [MissionLogEvent] {
    try await team.run(.log(.init(id: id)), from: team.person).get(MissionLogPayload.self).events
  }

  @Test func aStatusAndATaskAndTheLogNameTheSameAgent() async throws {
    let root = try team.openAgent("root")
    let started = try await team.start(from: root)
    let (mission, brief) = (started.mission.id, try #require(started.brief))
    let lead = try team.pane(of: "lead", in: mission)

    #expect(started.mission.parent.identity == identity("root", root))
    #expect(try await status(mission).parent.identity == identity("root", root))
    let task = try await team.read(brief, from: lead)
    #expect(task.giver == "pane:" + root.uuidString)
    #expect(task.giverAgent == identity("root", root))
    #expect(task.holderAgent == identity("lead", lead))

    _ = try await team.report("Done", from: lead)
    try await team.decide(.accept, brief, assignment: 1, submission: 1, from: root)
    let log = try await events(mission)
    let registered = try #require(log.first { $0.kind == "mission.registered" })
    #expect(registered.actor == "pane:" + root.uuidString && registered.actorAgent == identity("root", root))
    #expect(log.first { $0.kind == "dispatch.completed" }?.actorAgent == identity("lead", lead))
    #expect(log.contains { $0.actor == "app" })
    #expect(log.allSatisfy { ($0.actorAgent != nil) == $0.actor.hasPrefix("pane:") })
  }

  @Test func thePersonIsNoAgent() async throws {
    let mission = try await team.start(from: team.person, brief: "Ship it").mission.id
    let lead = try team.pane(of: "lead", in: mission)
    #expect(try await status(mission).parent == .init(agentID: nil))
    let brief = try #require(try team.tasks(mission).first).id
    _ = try await team.report("Done", from: lead)
    team.personText[lead] = Date.now.addingTimeInterval(60)
    try await team.decide(.accept, brief, assignment: 1, submission: 1, fromPerson: true, from: lead)

    let task = try await team.read(brief, from: lead)
    #expect(task.giver == "person" && task.giverAgent == nil)
    let accepted = try #require(try await events(mission).first { $0.kind == "dispatch.accepted" })
    #expect(accepted.actor == "person via pane:" + lead.uuidString)
    #expect(accepted.actorAgent == nil)
  }

  @Test func anAgentThatIsGoneKeepsItsNameAndHasNoPane() async throws {
    let root = try team.openAgent("root")
    let started = try await team.start(from: root)
    let lead = try team.pane(of: "lead", in: started.mission.id)
    team.close(root)

    let parent = try await status(started.mission.id).parent
    #expect(parent.gone == true && parent.identity == identity("root", nil))
    let task = try await team.read(#require(started.brief), from: lead)
    #expect(task.giverAgent == identity("root", nil))
    // The agent wrote the event before it ended.
    let registered = try await events(started.mission.id).first { $0.kind == "mission.registered" }
    #expect(registered?.actorAgent == identity("root", root))
  }

  @Test func anAgentInANewPaneIsTheSameAgent() async throws {
    let root = try team.openAgent("root")
    let started = try await team.start(from: root)
    let (mission, brief) = (started.mission.id, try #require(started.brief))
    let lead = try team.pane(of: "lead", in: mission)
    _ = try await team.report("Done", from: lead)
    try team.restart()
    nameAgents()
    let resumed = try await team.run(.resume(id: mission), from: team.person).get(MissionResumePayload.self)
    let coordinator = try #require(resumed.coordinator)
    #expect(coordinator.agentID == "root" && coordinator.name == "Name of root")
    let parent = try #require(resumed.missions.first).parent
    let newRoot = try #require(parent.paneID.flatMap(UUID.init(uuidString:)))
    #expect(newRoot != root && parent.identity == identity("root", newRoot))
    #expect(try await team.read(brief, from: newRoot).giverAgent == identity("root", newRoot))

    let log = try await events(mission)
    // Prowl has only the last pane of an agent, and does not guess.
    #expect(log.first { $0.kind == "dispatch.completed" }?.actorAgent == .init(paneID: lead.uuidString))
    #expect(log.first { $0.kind == "mission.registered" }?.actorAgent == .init(paneID: root.uuidString))
  }

  @Test func aPaneDoesNotNameAnAgentThatEndedBeforeTheEvent() async throws {
    let root = try team.openAgent("root")
    let mission = try await team.start(from: root).mission.id
    team.endAgent(in: root)
    try team.store.event("mission.test", id: mission, actor: "pane:" + root.uuidString, at: .now.addingTimeInterval(60))

    let log = try await events(mission)
    #expect(log.first { $0.kind == "mission.registered" }?.actorAgent == identity("root", root))
    #expect(log.first { $0.kind == "mission.test" }?.actorAgent == .init(paneID: root.uuidString))
  }

  @Test func aPaneDoesNotNameAnAgentThatCameAfterTheEvent() async throws {
    let mission = try await team.start(from: team.person).mission.id
    let pane = try team.openAgent("later")
    try team.store.event(
      "mission.test", id: mission, actor: "pane:" + pane.uuidString, at: .now.addingTimeInterval(-3600))
    #expect(try await events(mission).first { $0.kind == "mission.test" }?.actorAgent == .init(paneID: pane.uuidString))
  }

  @Test func aTaskWithoutARecordedGiverHasOnlyItsPane() async throws {
    let (root, worker) = (UUID(), try team.openAgent("worker"))
    let id = try team.holdTask(in: worker, from: root)
    let task = try await team.read(id, from: worker)
    #expect(task.giverAgent == .init(paneID: root.uuidString))
    #expect(task.holderAgent == identity("worker", worker))
  }

  @Test func anInboxItemNamesItsSender() async throws {
    let root = try team.openAgent("root")
    let mission = try await team.start(from: root).mission.id
    let lead = try team.pane(of: "lead", in: mission)
    _ = try await team.report("Done", from: lead)
    let inbox = InboxCommandHandler(store: team.store) { [worktree = team.worktrees[0].id] _ in
      CallerPane(worktreeID: worktree, surfaceID: root)
    }
    func run(_ input: InboxInput) async -> CommandResponse {
      await inbox.handle(envelope: .init(output: .json, command: .inbox(input)), context: .init(callerProcessID: 1))
    }
    let items = try await run(.list).get(InboxListPayload.self).items
    let item = try #require(items.first { $0.kind == .submission })
    #expect(item.senderAgentID == "lead" && item.senderAgent == identity("lead", lead))
    #expect(try await run(.read(item.id)).get(InboxReadPayload.self).item.senderAgent == identity("lead", lead))
    // The stored item has no copy, because the pane can change.
    #expect(try team.store.readInbox(id: item.id, for: "root")?.item.senderAgent == nil)
  }

  @Test func aBrokenRecordOfTheSenderDoesNotHideTheText() async throws {
    let (root, _) = try await reportFromABrokenRecord()
    let item = try #require(try team.store.unreadInbox(for: "root").first { $0.kind == .submission })
    let inbox = InboxCommandHandler(store: team.store) { [worktree = team.worktrees[0].id] _ in
      CallerPane(worktreeID: worktree, surfaceID: root)
    }
    let read = try await inbox.handle(
      envelope: .init(output: .json, command: .inbox(.read(item.id))), context: .init(callerProcessID: 1)
    ).get(InboxReadPayload.self)
    #expect(read.body.contains("Done") && read.item.state == .read)
    #expect(read.item.senderAgent == .init(agentID: "lead"))
  }

  @Test func aBrokenRecordOfTheHolderDoesNotFailADecisionThatTookEffect() async throws {
    let (root, brief) = try await reportFromABrokenRecord()
    try await team.decide(.accept, brief, assignment: 1, submission: 1, from: root)
    let task = try await team.read(brief, from: root)
    #expect(task.decision != nil && task.holderAgent == .init(agentID: "lead"))
    #expect(task.giverAgent == identity("root", root))
  }

  /// The lead reported its brief. Then its record cannot be read.
  private func reportFromABrokenRecord() async throws -> (root: UUID, brief: String) {
    let root = try team.openAgent("root")
    let started = try await team.start(from: root)
    _ = try await team.report("Done", from: team.pane(of: "lead", in: started.mission.id))
    try team.store.database.run("UPDATE agents SET body = '{}' WHERE id = 'lead'")
    return (root, try #require(started.brief))
  }
}
