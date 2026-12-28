import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct MissionCommandGuardTests {
  private static func input(_ pane: UUID) -> [Command] {
    [
      .send(SendInput(selector: .pane(pane.uuidString), text: "hi")),
      .key(KeyInput(selector: .pane(pane.uuidString), rawToken: "enter", token: "enter")),
      .agentsInput(DispatchInput(pane: pane.uuidString, prompt: "hi")),
      .agentsDispatch(DispatchInput(pane: pane.uuidString, prompt: "hi")),
      .message(MessageInput(pane: pane.uuidString, text: "hi")),
      .message(MessageInput(question: .ask(pane: pane.uuidString, task: nil), text: "hi")),
    ]
  }

  private static func close(_ pane: UUID) -> [Command] {
    [
      .close(CloseInput(selector: .pane(pane.uuidString))),
      .pane(PaneInput(action: .close, selector: .pane(pane.uuidString))),
      .tab(TabInput(action: .close, selector: .pane(pane.uuidString))),
    ]
  }

  @Test func aPaneSpeaksForTheAgentInItOrForItsMaker() throws {
    let world = MissionGuardWorld()
    let dev = try #require(world.members[world.dev])
    #expect(try world.caller(at: world.shell) == .person)
    #expect(try world.caller(at: nil) == .unknown)
    #expect(try world.caller(at: world.dev) == .agent(dev, isItself: true))
    #expect(try world.caller(at: world.devShell) == .agent(dev, isItself: false))
    #expect(try world.caller(at: world.outsiderShell) == .agent(.init(agentID: "outsider"), isItself: false))
    // The pane of the member is closed, but its shell pane is still open.
    world.members[world.dev] = nil
    world.members[UUID()] = dev
    #expect(try world.caller(at: world.devShell) == .agent(dev, isItself: false))
    // An agent that the member started in its shell stays inside the limits of the member.
    world.agents[world.devShell] = "hidden"
    #expect(try world.caller(at: world.devShell) == .agent(dev, isItself: false))
    world.agents[world.outsiderShell] = "own"
    #expect(try world.caller(at: world.outsiderShell) == .agent(.init(agentID: "own"), isItself: true))
  }

  @Test func onlyThePhoneIsThePersonWithNoPane() throws {
    let commandGuard = MissionGuardWorld().commandGuard
    #expect(try commandGuard.caller(.remoteMirror) == .person)
    #expect(try commandGuard.caller(CLICommandContext()) == .unknown)
  }

  @Test func aTokenGivesLimitsAndNoAuthority() throws {
    let world = MissionGuardWorld()
    let context = CLICommandContext(callerProcessID: MissionGuardWorld.caller)
    let lead = try #require(world.members[world.lead])
    world.tokenPane = world.lead
    #expect(try world.caller(at: nil) == .agent(lead, isItself: false))
    #expect(world.commandGuard.paneMaker(context) == .init(surfaceID: world.lead, agentID: "lead"))
    let give = Command.mission(.assign(.init(target: "dev", mission: nil, prompt: "p")))
    let settle = Command.task(TaskInput(action: .accept, id: "t"))
    for command in [give, settle] + Self.input(world.dev) + Self.input(world.shell) + Self.close(world.dev) {
      let message = try #require(world.refusal(command, from: nil), "\(command)")
      #expect(message.contains("no longer in the pane of the member"))
    }
    #expect(world.commandGuard.refusal(.source(world.lead), context: context) != nil)
    #expect(
      world.commandGuard.refusal(.deliverForRole, onRunOf: nil, panes: [world.lead], context: context) != nil)
    // A caller with a pane is what its pane says.
    #expect(try world.caller(at: world.shell) == .person)
    #expect(world.refusal(settle, from: world.lead) == nil)
    // A token of a closed pane, and one of a pane that is in no Mission.
    world.tokenPane = nil
    #expect(try world.caller(at: nil) == .unknown)
    world.tokenPane = world.shell
    #expect(try world.caller(at: nil) == .unknown)
  }

  @Test func theAgentAndNotItsShellIsRecordedAsTheMaker() {
    let world = MissionGuardWorld()
    let context = CLICommandContext(callerProcessID: MissionGuardWorld.caller)
    world.pane = world.dev
    #expect(world.commandGuard.paneMaker(context) == .init(surfaceID: world.dev, agentID: "dev"))
    world.pane = world.devShell
    #expect(world.commandGuard.paneMaker(context) == .init(surfaceID: world.dev, agentID: "dev"))
    world.pane = world.shell
    #expect(world.commandGuard.paneMaker(context) == nil)
    #expect(world.commandGuard.paneMaker(.remoteMirror) == nil)
  }

  @Test func eachPathIntoAMemberIsClosedForOtherAgents() {
    let world = MissionGuardWorld()
    for command in Self.input(world.dev) + Self.close(world.dev) {
      #expect(world.refusal(command, from: world.outsider) != nil, "\(command.name)")
      #expect(world.refusal(command, from: world.outsiderShell) != nil, "\(command.name)")
      #expect(world.refusal(command, from: nil) != nil, "\(command.name)")
      #expect(world.refusal(command, from: world.shell) == nil, "\(command.name)")
      #expect(world.commandGuard.refusal(for: command, context: .remoteMirror) == nil, "\(command.name)")
    }
  }

  @Test func aMemberReachesItsMissionOnlyWithMessages() {
    let world = MissionGuardWorld()
    for command in Self.input(world.lead) {
      #expect((world.refusal(command, from: world.dev) == nil) == (command.name == "message"), "\(command.name)")
    }
    for command in Self.input(world.outsider) + Self.input(world.shell) {
      #expect(world.refusal(command, from: world.dev) != nil, "\(command.name)")
    }
  }

  @Test func aPaneThatAMemberMadeIsAPartOfItsMission() {
    let world = MissionGuardWorld()
    for command in Self.input(world.devShell) + Self.close(world.devShell) {
      #expect(world.refusal(command, from: world.outsider) != nil, "\(command.name)")
      #expect(world.refusal(command, from: world.dev) == nil, "\(command.name)")
    }
    // An agent runs in it, as in a role of a workflow.
    world.agents[world.devShell] = "reviewer"
    for command in Self.input(world.devShell) {
      #expect(world.refusal(command, from: world.outsider) != nil, "\(command.name)")
      #expect((world.refusal(command, from: world.dev) == nil) == (command.name == "message"), "\(command.name)")
      #expect((world.refusal(command, from: world.lead) == nil) == (command.name == "message"), "\(command.name)")
    }
  }

  @Test func aPaneThatProwlOpenedForAMissionHasNoAuthority() throws {
    let world = MissionGuardWorld()
    for command in Self.input(world.dev) + Self.input(world.lead) + Self.close(world.dev) {
      #expect(world.refusal(command, from: world.gate) != nil, "\(command.name)")
    }
    for command in Self.input(world.gate) + Self.close(world.gate) {
      #expect(world.refusal(command, from: world.outsider) != nil, "\(command.name)")
    }
    world.pane = world.gate
    let maker = world.commandGuard.paneMaker(CLICommandContext(callerProcessID: MissionGuardWorld.caller))
    #expect(maker == .init(surfaceID: world.gate, agentID: nil))
  }

  @Test func aTabWithAMemberIsNotClosedByAnAgent() {
    let world = MissionGuardWorld()
    let tab = Command.tab(TabInput(action: .close, selector: .pane(world.shell.uuidString)))
    #expect(world.refusal(tab, from: world.outsider) != nil)
    #expect(world.refusal(.close(CloseInput(selector: .pane(world.shell.uuidString))), from: world.outsider) == nil)
  }

  @Test func aMemberStartsNoAgentButCanOpenAShell() {
    let world = MissionGuardWorld()
    let shell = Command.create(CreateInput(resource: .tab, selector: .none))
    let agent = Command.create(CreateInput(resource: .tab, selector: .none, launch: .init(profile: "p")))
    let resume = Command.agentsResume(AgentsResumeInput(agentID: "a"))
    for pane in [world.lead, world.dev, world.devShell] {
      #expect(world.refusal(shell, from: pane) == nil)
      #expect(world.refusal(agent, from: pane) != nil)
      #expect(world.refusal(resume, from: pane) != nil)
    }
    for pane in [world.outsider, world.outsiderShell, world.shell, nil] {
      #expect(world.refusal(agent, from: pane) == nil)
      #expect(world.refusal(resume, from: pane) == nil)
    }
  }

  @Test func theShellOfAMemberCannotSettleATask() {
    let world = MissionGuardWorld()
    let accept = Command.task(TaskInput(action: .accept, id: "t", submission: 1))
    let read = Command.task(TaskInput(action: .read, id: "t"))
    #expect(world.refusal(accept, from: world.lead) == nil)
    #expect(world.refusal(accept, from: world.shell) == nil)
    #expect(world.refusal(accept, from: world.devShell) != nil)
    #expect(world.refusal(read, from: world.devShell) == nil)
    let move = { Command.task(TaskInput(action: .move, id: "t", destination: $0)) }
    #expect(world.refusal(move(world.dev.uuidString), from: world.lead) == nil)
    #expect(world.refusal(move(world.outsider.uuidString), from: world.lead) != nil)
    #expect(world.refusal(move(world.dev.uuidString), from: world.outsider) != nil)
  }

  @Test func withNoMissionNoCommandIsRefused() {
    let world = MissionGuardWorld()
    world.members = [:]
    let commands =
      [world.lead, world.outsider, world.shell, world.devShell].flatMap { Self.input($0) + Self.close($0) }
      + [.create(CreateInput(resource: .tab, selector: .none, launch: .init(profile: "p")))]
    for pane in [world.dev, world.devShell, world.outsiderShell, world.shell, nil] {
      for command in commands { #expect(world.refusal(command, from: pane) == nil, "\(command.name)") }
    }
  }

  @Test func aCommandThatCannotBeCheckedIsRefused() {
    struct Unreadable: Error {}
    let world = MissionGuardWorld()
    var commandGuard = world.commandGuard
    commandGuard.place = { _ in throw Unreadable() }
    let context = CLICommandContext(callerProcessID: MissionGuardWorld.caller)
    let send = Self.input(world.outsider)[0]
    for pane in [world.dev, world.shell] {
      world.pane = pane
      #expect(commandGuard.refusal(for: send, context: context)?.message.contains("Mission records") == true)
      #expect(commandGuard.refusal(for: .list(ListInput()), context: context) == nil)
    }
    #expect(commandGuard.refusal(for: .task(TaskInput(action: .read, id: "t")), context: context) == nil)
    commandGuard.missionTask = { _ in throw Unreadable() }
    let abandon = Command.agentsDispatchAbandon(DispatchAbandonInput(dispatchID: "t", reason: "Stop"))
    #expect(commandGuard.refusal(for: abandon, context: context) != nil)
    for command in Self.input(world.dev) + Self.close(world.dev) + [abandon] {
      #expect(commandGuard.refusal(for: command, context: .remoteMirror) == nil, "\(command.name)")
    }
  }

  @Test func aPaneMadeWhileTheRecordsCannotBeReadStillLeadsToItsMember() throws {
    struct Unreadable: Error {}
    let world = MissionGuardWorld()
    let dev = try #require(world.members[world.dev])
    // Only the shell of the member is left.
    world.agents[world.dev] = nil
    var commandGuard = world.commandGuard
    commandGuard.place = { _ in throw Unreadable() }
    for pane in [world.dev, world.devShell] {
      world.pane = pane
      let made = UUID()
      world.makers[made] = commandGuard.paneMaker(CLICommandContext(callerProcessID: MissionGuardWorld.caller))
      #expect(try world.caller(at: made) == .agent(dev, isItself: false))
    }
  }

  @Test func aRunBelongsToTheMissionOfItsStarterAndOfItsRoles() {
    let world = MissionGuardWorld()
    let context = CLICommandContext(callerProcessID: MissionGuardWorld.caller)
    func refused(_ maker: UUID?, _ panes: Set<UUID>, from pane: UUID?) -> Bool {
      world.pane = pane
      let maker = maker.map { PaneMaker(surfaceID: $0, agentID: world.agents[$0]) }
      return world.commandGuard.refusal(.cancelWorkflow, onRunOf: maker, panes: panes, context: context) != nil
    }
    #expect(!refused(world.dev, [world.dev], from: world.dev))
    #expect(refused(world.dev, [], from: world.outsider))
    #expect(refused(nil, [world.shell, world.dev], from: world.outsider))
    #expect(refused(nil, [world.dev], from: nil))
    #expect(!refused(world.dev, [world.dev], from: world.shell))
    #expect(!refused(world.outsider, [world.outsider], from: nil))
  }

  @Test func aMemberStartsAWorkflowOnlyFromItsCurrentPane() {
    let world = MissionGuardWorld()
    // An agent in a pane that the member made, and the pane of an earlier launch of the member.
    world.agents[world.devShell] = "helper"
    let earlier = UUID()
    world.members[earlier] = world.members[world.dev]
    let context = CLICommandContext(callerProcessID: MissionGuardWorld.caller)
    world.pane = world.dev
    func isAllowed(_ use: MissionWorkflowUse) -> Bool { world.commandGuard.refusal(use, context: context) == nil }
    #expect(isAllowed(.source(world.dev)))
    #expect(!isAllowed(.source(world.devShell)))
    #expect(isAllowed(.role(world.devShell)))
    #expect(!isAllowed(.source(earlier)))
    #expect(!isAllowed(.role(earlier)))
    #expect(!isAllowed(.source(nil)))
  }

  // MARK: - Router

  @MainActor
  private final class Recorder: CommandHandler {
    var calls = 0
    var maker: PaneMaker?

    // swiftlint:disable:next async_without_await
    func handle(envelope: CommandEnvelope) async -> CommandResponse {
      calls += 1
      maker = PaneMaker.current
      return CommandResponse(ok: true, command: envelope.command.name, schemaVersion: "test")
    }
  }

  @Test func theRouterStopsARefusedCommandBeforeItsHandler() async {
    let world = MissionGuardWorld()
    world.pane = world.outsider
    let handler = Recorder()
    let router = CLICommandRouter(missionGuard: world.commandGuard, sendHandler: handler)
    let envelope = CommandEnvelope(output: .json, command: Self.input(world.dev)[0])

    let refused = await router.route(envelope, context: CLICommandContext(callerProcessID: MissionGuardWorld.caller))
    #expect(refused.error?.code == CLIErrorCode.missionBoundary)
    #expect(refused.schemaVersion == "prowl.cli.send.v1")
    #expect(handler.calls == 0)

    #expect(await router.route(envelope, context: .remoteMirror).ok)
    #expect(handler.calls == 1)
  }

  @Test func aNewPaneGetsTheAgentOfTheCommand() async {
    let world = MissionGuardWorld()
    let handler = Recorder()
    let router = CLICommandRouter(missionGuard: world.commandGuard, createHandler: handler)
    let envelope = CommandEnvelope(
      output: .json, command: .create(CreateInput(resource: .tab, selector: .none)))
    let context = CLICommandContext(callerProcessID: MissionGuardWorld.caller)

    world.pane = world.devShell
    _ = await router.route(envelope, context: context)
    #expect(handler.maker == .init(surfaceID: world.dev, agentID: "dev"))
    world.pane = world.shell
    _ = await router.route(envelope, context: context)
    #expect(handler.maker == nil)
  }
}
