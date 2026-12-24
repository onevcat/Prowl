import ComposableArchitecture
import ConcurrencyExtras
import Foundation
import GhosttyKit
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct ProwlAppCLITests {
  @Test func cliRouterWiresAgentsKeyAndReadHandlersInsteadOfStubHandlers() async {
    let store = Store(initialState: AppFeature.State()) {
      AppFeature()
    }
    let terminalManager = WorktreeTerminalManager(runtime: GhosttyRuntime())
    let router = ProwlApp.makeCLICommandRouter(appStore: store, terminalManager: terminalManager)

    let agentsResponse = await router.route(
      CommandEnvelope(output: .json, command: .agents(AgentsInput()))
    )
    let agentReadResponse = await router.route(
      CommandEnvelope(output: .json, command: .agentsRead(AgentReadInput(pane: "p7")))
    )
    let keyResponse = await router.route(
      CommandEnvelope(output: .json, command: .key(KeyInput(rawToken: "enter", token: "enter")))
    )
    let readResponse = await router.route(
      CommandEnvelope(output: .json, command: .read(ReadInput()))
    )

    #expect(agentsResponse.command == "agents")
    #expect(agentReadResponse.command == "agents.read")
    #expect(keyResponse.command == "key")
    #expect(readResponse.command == "read")
    #expect(agentsResponse.error?.code != "NOT_IMPLEMENTED")
    #expect(agentReadResponse.error?.code != "NOT_IMPLEMENTED")
    #expect(keyResponse.error?.code != "NOT_IMPLEMENTED")
    #expect(readResponse.error?.code != "NOT_IMPLEMENTED")
  }

  @Test func cliRouterWiresTheCanvasHandler() async throws {
    let store = Store(initialState: AppFeature.State()) {
      AppFeature()
    }
    let terminalManager = WorktreeTerminalManager(runtime: GhosttyRuntime())
    let router = ProwlApp.makeCLICommandRouter(appStore: store, terminalManager: terminalManager)

    let response = await router.route(CommandEnvelope(output: .json, command: .canvas(CanvasInput(action: .status))))

    #expect(response.ok)
    let payload = try #require(response.data).decode(as: CanvasCommandPayload.self)
    #expect(payload.showing == false)
    #expect(payload.cardCount == 0)
  }

  @Test func cliRouterWiresCallerAttributedAgentSignalIntoTerminalObserver() async throws {
    let store = Store(initialState: AppFeature.State()) {
      AppFeature()
    }
    let terminalManager = WorktreeTerminalManager(runtime: GhosttyRuntime(), skipsSurfaceCreationForTesting: true)
    let worktree = Worktree(
      id: "/tmp/app-cli-signal",
      name: "app-cli-signal",
      detail: "",
      workingDirectory: URL(fileURLWithPath: "/tmp/app-cli-signal"),
      repositoryRootURL: URL(fileURLWithPath: "/tmp/app-cli-signal")
    )
    let state = terminalManager.state(for: worktree)
    let tabID = try #require(state.createTab())
    let surfaceID = try #require(state.focusedSurfaceId(in: tabID))
    var observer = terminalManager.observeAgentState(surfaceID: surfaceID).makeAsyncIterator()
    _ = try await observer.next()
    let router = ProwlApp.makeCLICommandRouter(
      appStore: store,
      terminalManager: terminalManager,
      agentSignalCallerResolver: { context in
        #expect(context.callerProcessID == 42)
        return CallerPane(worktreeID: worktree.id, surfaceID: surfaceID)
      }
    )

    let response = await router.route(
      CommandEnvelope(
        output: .json,
        command: .agentsSignal(AgentSignalInput(event: .needsInput, detail: "Approval required"))
      ),
      context: CLICommandContext(callerProcessID: 42)
    )

    #expect(response.ok)
    guard case .signal(let signal) = try await observer.next() else {
      Issue.record("Expected signal on terminal observer")
      return
    }
    #expect(signal.kind == .needsInput)
    #expect(signal.detail == "Approval required")
    #expect(signal.source == .cooperativeCLI)
  }

  @Test func cliRouterWaitsForTheLaunchLayoutBeforeItCreatesATab() async throws {
    var initial = AppFeature.State()
    initial.repositories.isInitialLoadComplete = true
    initial.isRestoringLaunchLayout = true
    let store = Store(initialState: initial) { AppFeature() }
    let terminalManager = WorktreeTerminalManager(runtime: GhosttyRuntime(), skipsSurfaceCreationForTesting: true)
    let sleeps = LockIsolated(0)
    let router = ProwlApp.makeCLICommandRouter(
      appStore: store, terminalManager: terminalManager, clock: CountingClock(sleeps: sleeps))
    let create = CommandEnvelope(
      output: .json, command: .create(CreateInput(resource: .tab, selector: .worktree("missing"))))

    #expect(await router.route(create).error?.code == CLIErrorCode.timeout)
    #expect(sleeps.value > 0)

    sleeps.setValue(0)
    store.send(.terminalEvent(.layoutRestored(selectedWorktreeID: nil)))
    #expect(await router.route(create).error?.code == CLIErrorCode.targetNotFound)
    #expect(sleeps.value == 0)
  }

  @Test(.timeLimit(.minutes(1))) func openWaitsForTheLaunchLayout() async throws {
    var initial = AppFeature.State()
    initial.repositories.isInitialLoadComplete = true
    initial.isRestoringLaunchLayout = true
    let store = Store(initialState: initial) { AppFeature() }
    let terminalManager = WorktreeTerminalManager(runtime: GhosttyRuntime(), skipsSurfaceCreationForTesting: true)
    let router = ProwlApp.makeCLICommandRouter(appStore: store, terminalManager: terminalManager)
    let answered = LockIsolated(false)
    let open = Task {
      let response = await router.route(CommandEnvelope(output: .json, command: .open(OpenInput(path: nil))))
      answered.setValue(true)
      return response
    }

    try await Task.sleep(for: .milliseconds(200))
    #expect(!answered.value)
    store.send(.terminalEvent(.layoutRestored(selectedWorktreeID: nil)))
    #expect(await open.value.ok)
  }

  @Test func tabCreationRejectsMissingAndAmbiguousWorktreesBeforeCreatingTerminals() {
    let contexts = ["/Project/first", "/Project/second"].map {
      ListRuntimeSnapshotBuilder.WorktreeContext(id: $0, name: "main", path: $0, rootPath: $0, kind: .plain)
    }
    guard case .failure(.notFound) = ProwlApp.resolveCLITabCreationTarget("missing", worktrees: contexts),
      case .failure(.notUnique) = ProwlApp.resolveCLITabCreationTarget("main", worktrees: contexts),
      case .success(let target) = ProwlApp.resolveCLITabCreationTarget("/Project/first", worktrees: contexts)
    else {
      Issue.record("Creation must resolve exactly one known worktree")
      return
    }
    #expect(target.worktreeID == "/Project/first")
  }

  /// Prowl stores a local folder with a trailing slash. A person types it without one.
  @Test func tabCreationIgnoresTheTrailingSlashOfAWorktreePath() {
    let contexts = ["/Project/first/", "/Project/first-two/"].map {
      ListRuntimeSnapshotBuilder.WorktreeContext(id: $0, name: "main", path: $0, rootPath: $0, kind: .git)
    }
    for selector in ["/Project/first", "/Project/first/"] {
      guard case .success(let target) = ProwlApp.resolveCLITabCreationTarget(selector, worktrees: contexts) else {
        Issue.record("\(selector) must name the worktree")
        continue
      }
      #expect(target.worktreeID == "/Project/first/")
    }
    guard case .failure(.notFound) = ProwlApp.resolveCLITabCreationTarget("/Project", worktrees: contexts) else {
      Issue.record("A parent folder must not name the worktree")
      return
    }
  }

  @Test func resolveCLITerminalWorktreeBuildsSyntheticRunnableFolderWorktree() {
    let repository = Repository(
      id: "/Users/test/PlainFolder",
      rootURL: URL(fileURLWithPath: "/Users/test/PlainFolder", isDirectory: true),
      name: "PlainFolder",
      kind: .plain,
      worktrees: []
    )

    let resolved = ProwlApp.resolveCLITerminalWorktree(
      id: repository.id,
      repositories: [repository]
    )

    #expect(resolved?.id == repository.id)
    #expect(resolved?.name == "PlainFolder")
    #expect(
      resolved?.localURL!.standardizedFileURL.path(percentEncoded: false)
        == URL(fileURLWithPath: "/Users/test/PlainFolder", isDirectory: true)
        .standardizedFileURL.path(percentEncoded: false)
    )
  }

}
