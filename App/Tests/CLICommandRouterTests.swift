// App/Tests/CLICommandRouterTests.swift
// Unit tests for CLICommandRouter and StubCommandHandler.

import ConcurrencyExtras
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

struct CLICommandRouterTests {

  // MARK: - Stub handler returns NOT_IMPLEMENTED

  @MainActor
  @Test func stubHandlerReturnsNotImplemented() async {
    let router = CLICommandRouter()
    let envelope = CommandEnvelope(output: .json, command: .list(ListInput()))
    let response = await router.route(envelope)
    #expect(response.ok == false)
    #expect(response.error?.code == "NOT_IMPLEMENTED")
    #expect(response.command == "list")
  }

  @MainActor
  @Test func routerDispatchesOpenToOpenHandler() async {
    let router = CLICommandRouter()
    let envelope = CommandEnvelope(
      output: .text,
      command: .open(OpenInput(path: "/tmp/test"))
    )
    let response = await router.route(envelope)
    #expect(response.command == "open")
    #expect(response.error?.code == "NOT_IMPLEMENTED")
  }

  @MainActor
  @Test func routerDispatchesSendToSendHandler() async {
    let router = CLICommandRouter()
    let envelope = CommandEnvelope(
      output: .json,
      command: .send(SendInput(text: "hello"))
    )
    let response = await router.route(envelope)
    #expect(response.command == "send")
    #expect(response.error?.code == "NOT_IMPLEMENTED")
  }

  @MainActor
  @Test func routerDispatchesFocusToFocusHandler() async {
    let router = CLICommandRouter()
    let envelope = CommandEnvelope(
      output: .text,
      command: .focus(FocusInput(selector: .pane("p1")))
    )
    let response = await router.route(envelope)
    #expect(response.command == "focus")
  }

  @MainActor
  @Test func routerDispatchesAgentsToAgentsHandler() async {
    let router = CLICommandRouter()
    let envelope = CommandEnvelope(
      output: .json,
      command: .agents(AgentsInput())
    )
    let response = await router.route(envelope)
    #expect(response.command == "agents")
    #expect(response.error?.code == "NOT_IMPLEMENTED")
  }

  @MainActor
  @Test func routerDispatchesAgentsSignalWithCallerContext() async {
    let handler = ContextRecordingCommandHandler(command: "agents.signal")
    let router = CLICommandRouter(agentsSignalHandler: handler)
    let envelope = CommandEnvelope(
      output: .json,
      command: .agentsSignal(AgentSignalInput(event: .turnEnded))
    )

    let response = await router.route(
      envelope,
      context: CLICommandContext(callerProcessID: 42)
    )

    #expect(response.command == "agents.signal")
    #expect(handler.callerProcessID == 42)
  }

  @MainActor
  @Test func routerDispatchesProfilesToProfilesHandler() async {
    let router = CLICommandRouter()
    let envelope = CommandEnvelope(
      output: .json,
      command: .profiles(ProfilesInput())
    )
    let response = await router.route(envelope)
    #expect(response.command == "profiles")
    #expect(response.error?.code == "NOT_IMPLEMENTED")
  }

  @MainActor
  @Test func routerDispatchesTheProfileSetupCommandsToTheProfilesHandler() async {
    let router = CLICommandRouter(
      profilesHandler: ProfilesCommandHandler { ProfilesRuntimeSnapshot(profiles: [], probeResults: [:]) })
    let id = UUID().uuidString

    let add = await router.route(CommandEnvelope(output: .json, command: .profilesAdd(ProfilesAddInput(id: id))))
    #expect(add.command == "profiles.add")
    #expect(add.error?.code == "INVALID_ARGUMENT")

    let update = await router.route(
      CommandEnvelope(output: .json, command: .profilesUpdate(ProfilesUpdateInput(id: id, baseRevision: "rev"))))
    #expect(update.command == "profiles.update")
    #expect(update.error?.code == "INVALID_ARGUMENT")
  }

  @MainActor
  @Test func routerDispatchesWorktreeCreateToTheWorktreeHandler() async {
    let router = CLICommandRouter()
    let response = await router.route(
      CommandEnvelope(output: .json, command: .worktreeCreate(WorktreeCreateInput(repository: "app"))))
    #expect(response.command == "worktree")
    #expect(response.error?.code == "NOT_IMPLEMENTED")

    let handled = await CLICommandRouter(
      worktreeHandler: WorktreeCommandHandler(
        environment: .init(
          isReady: { true },
          repositories: { [] },
          fetchesBeforeCreation: { false },
          startCreation: { _, _ in },
          outcome: { _ in nil },
          consumeOutcome: { _ in },
          hasTab: { _ in false }
        ))
    ).route(CommandEnvelope(output: .json, command: .worktreeCreate(WorktreeCreateInput(repository: "app"))))
    #expect(handled.command == "worktree.create")
    #expect(handled.schemaVersion == "prowl.cli.worktree.create.v1")
    #expect(handled.error?.code == CLIErrorCode.targetNotFound)
  }

  @MainActor
  @Test func routerDispatchesWorktreeArchiveToTheWorktreeHandler() async {
    let envelope = CommandEnvelope(output: .json, command: .worktreeArchive(WorktreeArchiveInput(worktree: "topic")))
    let stub = await CLICommandRouter().route(envelope)
    #expect(stub.command == "worktree")
    #expect(stub.error?.code == "NOT_IMPLEMENTED")

    let handled = await CLICommandRouter(
      worktreeHandler: WorktreeCommandHandler(
        environment: .init(
          isReady: { true },
          repositories: { [] },
          fetchesBeforeCreation: { false },
          startCreation: { _, _ in },
          outcome: { _ in nil },
          consumeOutcome: { _ in },
          hasTab: { _ in false }
        ))
    ).route(envelope)
    #expect(handled.command == "worktree.archive")
    #expect(handled.schemaVersion == "prowl.cli.worktree.archive.v1")
    #expect(handled.error?.code == CLIErrorCode.targetNotFound)
  }

  @MainActor
  @Test func routerDispatchesWorktreeListToTheWorktreeHandler() async throws {
    let envelope = CommandEnvelope(output: .json, command: .worktreeList(WorktreeListInput()))
    let stub = await CLICommandRouter().route(envelope)
    #expect(stub.command == "worktree")
    #expect(stub.error?.code == "NOT_IMPLEMENTED")

    let handled = await CLICommandRouter(
      worktreeHandler: WorktreeCommandHandler(
        environment: .init(
          isReady: { true },
          repositories: { [] },
          fetchesBeforeCreation: { false },
          startCreation: { _, _ in },
          outcome: { _ in nil },
          consumeOutcome: { _ in },
          hasTab: { _ in false }
        ))
    ).route(envelope)
    #expect(handled.command == "worktree.list")
    #expect(handled.schemaVersion == "prowl.cli.worktree.list.v1")
    #expect(try #require(handled.data).decode(as: WorktreeListCommandPayload.self).count == 0)
  }

  @MainActor
  @Test func routerDispatchesCanvasToCanvasHandler() async {
    let router = CLICommandRouter()
    let response = await router.route(CommandEnvelope(output: .json, command: .canvas(CanvasInput(action: .status))))
    #expect(response.command == "canvas")
    #expect(response.schemaVersion == "prowl.cli.canvas.v1")
    #expect(response.error?.code == "NOT_IMPLEMENTED")
  }

  @MainActor
  @Test func routerDispatchesAgentsReadToAgentsReadHandler() async {
    let router = CLICommandRouter()
    let envelope = CommandEnvelope(
      output: .json,
      command: .agentsRead(AgentReadInput(pane: "p7"))
    )
    let response = await router.route(envelope)
    #expect(response.command == "agents.read")
    #expect(response.error?.code == "NOT_IMPLEMENTED")
  }

  @MainActor
  @Test func routerDispatchesKeyToKeyHandler() async {
    let router = CLICommandRouter()
    let envelope = CommandEnvelope(
      output: .json,
      command: .key(KeyInput(rawToken: "enter", token: "enter", repeatCount: 3))
    )
    let response = await router.route(envelope)
    #expect(response.command == "key")
  }

  @MainActor
  @Test func routerDispatchesReadToReadHandler() async {
    let router = CLICommandRouter()
    let envelope = CommandEnvelope(
      output: .text,
      command: .read(ReadInput(last: 10))
    )
    let response = await router.route(envelope)
    #expect(response.command == "read")
  }

  @MainActor
  @Test func routerDispatchesTabToTabHandler() async {
    let router = CLICommandRouter()
    let envelope = CommandEnvelope(
      output: .json,
      command: .tab(TabInput(action: .create))
    )
    let response = await router.route(envelope)
    #expect(response.command == "tab")
  }

  @MainActor
  @Test func routerDispatchesPaneToPaneHandler() async {
    let router = CLICommandRouter()
    let envelope = CommandEnvelope(
      output: .json,
      command: .pane(PaneInput(action: .close))
    )
    let response = await router.route(envelope)
    #expect(response.command == "pane")
  }

  // MARK: - Custom handler injection

  @MainActor
  @Test func routerUsesInjectedHandler() async {
    let customHandler = MockCommandHandler(
      response: CommandResponse(
        ok: true,
        command: "list",
        schemaVersion: "prowl.cli.list.v1"
      )
    )
    let router = CLICommandRouter(listHandler: customHandler)
    let envelope = CommandEnvelope(output: .json, command: .list(ListInput()))
    let response = await router.route(envelope)
    #expect(response.ok == true)
    #expect(response.command == "list")
  }

  // MARK: - Schema version format

  @MainActor
  @Test func stubSchemaVersionFollowsConvention() async {
    let commands: [Command] = [
      .open(OpenInput()),
      .list(ListInput()),
      .agents(AgentsInput()),
      .agentsRead(AgentReadInput(pane: "p7")),
      .agentsSignal(AgentSignalInput(event: .turnEnded)),
      .profiles(ProfilesInput()),
      .focus(FocusInput()),
      .send(SendInput(text: "x")),
      .key(KeyInput(rawToken: "tab", token: "tab")),
      .read(ReadInput()),
      .tab(TabInput(action: .create)),
      .pane(PaneInput(action: .close)),
      .canvas(CanvasInput(action: .status)),
    ]
    let router = CLICommandRouter()
    for cmd in commands {
      let envelope = CommandEnvelope(output: .json, command: cmd)
      let response = await router.route(envelope)
      #expect(response.schemaVersion.hasPrefix("prowl.cli."))
      #expect(response.schemaVersion.hasSuffix(".v1"))
    }
  }

  // MARK: - Launch layout restore

  /// The restore closes the panes that are open in its worktrees, so a pane that opens before it is lost.
  @MainActor
  @Test(arguments: [
    Command.create(CreateInput(resource: .tab, selector: .worktree("app"))),
    .create(CreateInput(resource: .pane, selector: .pane("p7"), direction: .right)),
    .tab(TabInput(action: .create)),
    .workflow(WorkflowInput(action: .run, workflow: "review")),
  ])
  func aCommandThatOpensAPaneWaitsForTheLayout(command: Command) async {
    let sleeps = LockIsolated(0)
    let handler = CountingCommandHandler()
    let router = Self.router(handler, sleeps: sleeps) { sleeps.value >= 3 }
    let response = await router.route(CommandEnvelope(output: .json, command: command))
    #expect(response.ok)
    #expect(handler.calls == [3])
  }

  @MainActor
  @Test(arguments: [
    Command.create(CreateInput(resource: .tab, selector: .worktree("app"))),
    .tab(TabInput(action: .create)),
    .workflow(WorkflowInput(action: .run, workflow: "review")),
  ])
  func aCommandThatOpensAPaneFailsWhenTheLayoutIsNotReadyInTime(command: Command) async {
    let sleeps = LockIsolated(0)
    let handler = CountingCommandHandler()
    let router = Self.router(handler, sleeps: sleeps) { false }
    let response = await router.route(CommandEnvelope(output: .json, command: command))
    #expect(!response.ok)
    #expect(response.command == command.name)
    #expect(response.schemaVersion == "prowl.cli.\(command.name).v1")
    #expect(response.error?.code == CLIErrorCode.timeout)
    #expect(response.error?.message.contains("retry") == true)
    #expect(handler.calls.isEmpty)
  }

  /// `list` is also how a script finds out that the app answers.
  @MainActor
  @Test(arguments: [
    Command.list(ListInput()),
    .agents(AgentsInput()),
    .send(SendInput(text: "x")),
    .close(CloseInput(selector: .pane("p7"))),
    .tab(TabInput(action: .close, selector: .tab("t1"))),
    .workflow(WorkflowInput(action: .list)),
  ])
  func otherCommandsDoNotWaitForTheLayout(command: Command) async {
    let sleeps = LockIsolated(0)
    let handler = CountingCommandHandler()
    let router = Self.router(handler, sleeps: sleeps) { false }
    #expect(await router.route(CommandEnvelope(output: .json, command: command)).ok)
    #expect(sleeps.value == 0 && handler.calls.count == 1)
  }

  @MainActor
  @Test func aReadyLayoutCostsNoTime() async {
    let sleeps = LockIsolated(0)
    let handler = CountingCommandHandler()
    let router = Self.router(handler, sleeps: sleeps) { true }
    #expect(await router.route(CommandEnvelope(output: .json, command: .tab(TabInput(action: .create)))).ok)
    #expect(sleeps.value == 0 && handler.calls.count == 1)
  }

  @MainActor
  private static func router(
    _ handler: CountingCommandHandler, sleeps: LockIsolated<Int>, layoutReady: @escaping @MainActor () -> Bool
  ) -> CLICommandRouter {
    handler.now = { sleeps.value }
    return CLICommandRouter(
      layoutReady: layoutReady, clock: CountingClock(sleeps: sleeps),
      listHandler: handler, agentsHandler: handler, sendHandler: handler, createHandler: handler,
      closeHandler: handler, tabHandler: handler, workflowHandler: handler)
  }
}

// MARK: - Test helpers

/// Records the number of sleeps at each call.
@MainActor
private final class CountingCommandHandler: CommandHandler {
  var now: () -> Int = { 0 }
  private(set) var calls: [Int] = []

  // swiftlint:disable:next async_without_await
  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    calls.append(now())
    return CommandResponse(ok: true, command: envelope.command.name, schemaVersion: "prowl.cli.test.v1")
  }
}

private struct MockCommandHandler: CommandHandler {
  let response: CommandResponse

  // swiftlint:disable:next async_without_await
  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    response
  }
}

@MainActor
private final class ContextRecordingCommandHandler: CommandHandler {
  let command: String
  var callerProcessID: pid_t?

  init(command: String) {
    self.command = command
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    await handle(envelope: envelope, context: CLICommandContext())
  }

  // swiftlint:disable:next async_without_await
  func handle(envelope: CommandEnvelope, context: CLICommandContext) async -> CommandResponse {
    callerProcessID = context.callerProcessID
    return CommandResponse(
      ok: true,
      command: command,
      schemaVersion: "prowl.cli.\(command).v1"
    )
  }
}
