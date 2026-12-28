import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct MissionCommandGuardTests {
  /// A root Mission with a lead and a developer, an agent in no Mission, and shells.
  @MainActor
  final class World {
    static let caller: pid_t = 42
    let lead = UUID(), dev = UUID(), outsider = UUID(), shell = UUID()
    let devShell = UUID(), outsiderShell = UUID()
    /// A pane that Prowl opened for the Mission, for example a role of a gate.
    let gate = UUID()
    var members: [UUID: MissionParty] = [:]
    var agents: [UUID: String] = [:]
    var makers: [UUID: PaneMaker] = [:]
    var tabs: [[UUID]] = []
    /// The pane of the caller. Nil for a caller that Prowl cannot identify.
    var pane: UUID?

    init() {
      let mission = "mission"
      members = [
        lead: .init(agentID: "lead", membership: .init(missionID: mission, isLead: true)),
        dev: .init(agentID: "dev", membership: .init(missionID: mission)),
        gate: .init(agentID: nil, membership: .init(missionID: mission)),
      ]
      agents = [lead: "lead", dev: "dev", outsider: "outsider"]
      makers = [
        devShell: .init(surfaceID: dev, agentID: "dev"),
        outsiderShell: .init(surfaceID: outsider, agentID: "outsider"),
      ]
      tabs = [[shell, dev]]
    }

    var commandGuard: MissionCommandGuard {
      MissionCommandGuard(
        resolveCaller: { [self] context in
          guard context.callerProcessID == Self.caller, let pane else { return nil }
          return CallerPane(worktreeID: "wt", surfaceID: pane)
        },
        place: { [self] pane in members[pane].map { MissionPanePlace(party: $0, isItself: pane != gate) } },
        memberWithID: { [self] id in members.values.first { $0.agentID == id } },
        agentID: { [self] in agents[$0] },
        hasAgent: { [self] in agents[$0] != nil },
        maker: { [self] in makers[$0] },
        resolve: { [self] selector in
          guard case .pane(let value) = selector, let pane = UUID(uuidString: value) else { return nil }
          return (pane, tabs.first { $0.contains(pane) } ?? [pane])
        },
        resolveClose: { selector in
          guard case .pane(let value) = selector, let pane = UUID(uuidString: value) else { return [] }
          return [pane]
        })
    }

    func refusal(_ command: Command, from pane: UUID?) -> String? {
      self.pane = pane
      return commandGuard.refusal(for: command, context: CLICommandContext(callerProcessID: Self.caller))?.message
    }

    func caller(at pane: UUID?) throws -> MissionCaller {
      self.pane = pane
      return try commandGuard.caller(CLICommandContext(callerProcessID: Self.caller))
    }
  }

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
    let world = World()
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
    let commandGuard = World().commandGuard
    #expect(try commandGuard.caller(.remoteMirror) == .person)
    #expect(try commandGuard.caller(CLICommandContext()) == .unknown)
  }

  @Test func theAgentAndNotItsShellIsRecordedAsTheMaker() {
    let world = World()
    let context = CLICommandContext(callerProcessID: World.caller)
    world.pane = world.dev
    #expect(world.commandGuard.paneMaker(context) == .init(surfaceID: world.dev, agentID: "dev"))
    world.pane = world.devShell
    #expect(world.commandGuard.paneMaker(context) == .init(surfaceID: world.dev, agentID: "dev"))
    world.pane = world.shell
    #expect(world.commandGuard.paneMaker(context) == nil)
    #expect(world.commandGuard.paneMaker(.remoteMirror) == nil)
  }

  @Test func eachPathIntoAMemberIsClosedForOtherAgents() {
    let world = World()
    for command in Self.input(world.dev) + Self.close(world.dev) {
      #expect(world.refusal(command, from: world.outsider) != nil, "\(command.name)")
      #expect(world.refusal(command, from: world.outsiderShell) != nil, "\(command.name)")
      #expect(world.refusal(command, from: nil) != nil, "\(command.name)")
      #expect(world.refusal(command, from: world.shell) == nil, "\(command.name)")
      #expect(world.commandGuard.refusal(for: command, context: .remoteMirror) == nil, "\(command.name)")
    }
  }

  @Test func aMemberReachesItsMissionOnlyWithMessages() {
    let world = World()
    for command in Self.input(world.lead) {
      #expect((world.refusal(command, from: world.dev) == nil) == (command.name == "message"), "\(command.name)")
    }
    for command in Self.input(world.outsider) + Self.input(world.shell) {
      #expect(world.refusal(command, from: world.dev) != nil, "\(command.name)")
    }
  }

  @Test func aPaneThatAMemberMadeIsAPartOfItsMission() {
    let world = World()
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
    let world = World()
    for command in Self.input(world.dev) + Self.input(world.lead) + Self.close(world.dev) {
      #expect(world.refusal(command, from: world.gate) != nil, "\(command.name)")
    }
    for command in Self.input(world.gate) + Self.close(world.gate) {
      #expect(world.refusal(command, from: world.outsider) != nil, "\(command.name)")
    }
    world.pane = world.gate
    let maker = world.commandGuard.paneMaker(CLICommandContext(callerProcessID: World.caller))
    #expect(maker == .init(surfaceID: world.gate, agentID: nil))
  }

  @Test func aTabWithAMemberIsNotClosedByAnAgent() {
    let world = World()
    let tab = Command.tab(TabInput(action: .close, selector: .pane(world.shell.uuidString)))
    #expect(world.refusal(tab, from: world.outsider) != nil)
    #expect(world.refusal(.close(CloseInput(selector: .pane(world.shell.uuidString))), from: world.outsider) == nil)
  }

  @Test func aMemberStartsNoAgentButCanOpenAShell() {
    let world = World()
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
    let world = World()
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
    let world = World()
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
    let world = World()
    var commandGuard = world.commandGuard
    commandGuard.place = { _ in throw Unreadable() }
    let context = CLICommandContext(callerProcessID: World.caller)
    let send = Self.input(world.outsider)[0]
    for pane in [world.dev, world.shell] {
      world.pane = pane
      #expect(commandGuard.refusal(for: send, context: context)?.message.contains("Mission records") == true)
      #expect(commandGuard.refusal(for: .list(ListInput()), context: context) == nil)
    }
    #expect(commandGuard.refusal(for: .task(TaskInput(action: .read, id: "t")), context: context) == nil)
    for command in Self.input(world.dev) + Self.close(world.dev) {
      #expect(commandGuard.refusal(for: command, context: .remoteMirror) == nil, "\(command.name)")
    }
  }

  @Test func aPaneMadeWhileTheRecordsCannotBeReadStillLeadsToItsMember() throws {
    struct Unreadable: Error {}
    let world = World()
    let dev = try #require(world.members[world.dev])
    // Only the shell of the member is left.
    world.agents[world.dev] = nil
    var commandGuard = world.commandGuard
    commandGuard.place = { _ in throw Unreadable() }
    for pane in [world.dev, world.devShell] {
      world.pane = pane
      let made = UUID()
      world.makers[made] = commandGuard.paneMaker(CLICommandContext(callerProcessID: World.caller))
      #expect(try world.caller(at: made) == .agent(dev, isItself: false))
    }
  }

  @Test func aRunBelongsToTheMissionOfItsStarterAndOfItsRoles() {
    let world = World()
    let context = CLICommandContext(callerProcessID: World.caller)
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
    let world = World()
    world.pane = world.outsider
    let handler = Recorder()
    let router = CLICommandRouter(missionGuard: world.commandGuard, sendHandler: handler)
    let envelope = CommandEnvelope(output: .json, command: Self.input(world.dev)[0])

    let refused = await router.route(envelope, context: CLICommandContext(callerProcessID: World.caller))
    #expect(refused.error?.code == CLIErrorCode.missionBoundary)
    #expect(refused.schemaVersion == "prowl.cli.send.v1")
    #expect(handler.calls == 0)

    #expect(await router.route(envelope, context: .remoteMirror).ok)
    #expect(handler.calls == 1)
  }

  @Test func aNewPaneGetsTheAgentOfTheCommand() async {
    let world = World()
    let handler = Recorder()
    let router = CLICommandRouter(missionGuard: world.commandGuard, createHandler: handler)
    let envelope = CommandEnvelope(
      output: .json, command: .create(CreateInput(resource: .tab, selector: .none)))
    let context = CLICommandContext(callerProcessID: World.caller)

    world.pane = world.devShell
    _ = await router.route(envelope, context: context)
    #expect(handler.maker == .init(surfaceID: world.dev, agentID: "dev"))
    world.pane = world.shell
    _ = await router.route(envelope, context: context)
    #expect(handler.maker == nil)
  }
}
