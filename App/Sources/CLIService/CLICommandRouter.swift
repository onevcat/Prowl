// App/Sources/CLIService/CLICommandRouter.swift
// Routes incoming command envelopes to the appropriate handler.

import Foundation
import ProwlCLIShared

@MainActor
final class CLICommandRouter {
  private static let layoutTimeout = Duration.seconds(30)
  private static let layoutPollInterval = Duration.milliseconds(100)

  private let resolveDispatchCaller: AgentSignalCommandHandler.ResolveCaller
  private let eventIdentity: (String) -> CoordinationEventActor?
  private let missionGuard: MissionCommandGuard?
  private let layoutReady: @MainActor () -> Bool
  private let clock: any Clock<Duration>
  private let openHandler: any CommandHandler
  private let listHandler: any CommandHandler
  private let agentsHandler: any CommandHandler
  private let agentsReadHandler: any CommandHandler
  private let agentsSignalHandler: any CommandHandler
  private let agentsHookHandler: any CommandHandler
  private let agentsDispatchHandler: any CommandHandler
  private let agentsDispatchCompleteHandler: any CommandHandler
  private let agentsDispatchAbandonHandler: any CommandHandler
  private let agentsWaitHandler: any CommandHandler
  private let agentsResumeHandler: any CommandHandler
  private let taskHandler: any CommandHandler
  private let inboxHandler: any CommandHandler
  private let eventsHandler: any CommandHandler
  private let missionHandler: any CommandHandler
  private let messageHandler: any CommandHandler
  private let profilesHandler: any CommandHandler
  private let projectsHandler: any CommandHandler
  private let worktreeHandler: any CommandHandler
  private let focusHandler: any CommandHandler
  private let sendHandler: any CommandHandler
  private let keyHandler: any CommandHandler
  private let readHandler: any CommandHandler
  private let createHandler: any CommandHandler
  private let closeHandler: any CommandHandler
  private let tabHandler: any CommandHandler
  private let paneHandler: any CommandHandler
  private let workflowHandler: any CommandHandler
  private let canvasHandler: any CommandHandler
  #if DEBUG
    /// Set only in a private acceptance copy that records a live run.
    var recorder: CommandRecorder?
  #endif

  init(
    resolveDispatchCaller: @escaping AgentSignalCommandHandler.ResolveCaller = { _ in nil },
    eventIdentity: @escaping (String) -> CoordinationEventActor? = { _ in nil },
    missionGuard: MissionCommandGuard? = nil,
    layoutReady: @escaping @MainActor () -> Bool = { true },
    clock: any Clock<Duration> = ContinuousClock(),
    openHandler: any CommandHandler = StubCommandHandler(command: "open"),
    listHandler: any CommandHandler = StubCommandHandler(command: "list"),
    agentsHandler: any CommandHandler = StubCommandHandler(command: "agents"),
    agentsReadHandler: any CommandHandler = StubCommandHandler(command: "agents.read"),
    agentsSignalHandler: any CommandHandler = StubCommandHandler(command: "agents.signal"),
    agentsHookHandler: any CommandHandler = StubCommandHandler(command: "agents._hook"),
    agentsDispatchHandler: any CommandHandler = StubCommandHandler(command: "agents.dispatch"),
    agentsDispatchCompleteHandler: any CommandHandler = StubCommandHandler(command: "agents.dispatch-complete"),
    agentsDispatchAbandonHandler: any CommandHandler = StubCommandHandler(command: "agents.dispatch-abandon"),
    agentsWaitHandler: any CommandHandler = StubCommandHandler(command: "agents.wait"),
    agentsResumeHandler: any CommandHandler = StubCommandHandler(command: "agents.resume"),
    taskHandler: any CommandHandler = StubCommandHandler(command: "task"),
    inboxHandler: any CommandHandler = StubCommandHandler(command: "inbox"),
    eventsHandler: any CommandHandler = StubCommandHandler(command: "events"),
    missionHandler: any CommandHandler = StubCommandHandler(command: "mission"),
    messageHandler: any CommandHandler = StubCommandHandler(command: "message"),
    profilesHandler: any CommandHandler = StubCommandHandler(command: "profiles"),
    projectsHandler: any CommandHandler = StubCommandHandler(command: "projects"),
    worktreeHandler: any CommandHandler = StubCommandHandler(command: "worktree"),
    focusHandler: any CommandHandler = StubCommandHandler(command: "focus"),
    sendHandler: any CommandHandler = StubCommandHandler(command: "send"),
    keyHandler: any CommandHandler = StubCommandHandler(command: "key"),
    readHandler: any CommandHandler = StubCommandHandler(command: "read"),
    createHandler: any CommandHandler = StubCommandHandler(command: "create"),
    closeHandler: any CommandHandler = StubCommandHandler(command: "close"),
    tabHandler: any CommandHandler = StubCommandHandler(command: "tab"),
    paneHandler: any CommandHandler = StubCommandHandler(command: "pane"),
    workflowHandler: any CommandHandler = StubCommandHandler(command: "workflow"),
    canvasHandler: any CommandHandler = StubCommandHandler(command: "canvas")
  ) {
    self.resolveDispatchCaller = resolveDispatchCaller
    self.eventIdentity = eventIdentity
    self.missionGuard = missionGuard
    self.layoutReady = layoutReady
    self.clock = clock
    self.openHandler = openHandler
    self.listHandler = listHandler
    self.agentsHandler = agentsHandler
    self.agentsReadHandler = agentsReadHandler
    self.agentsSignalHandler = agentsSignalHandler
    self.agentsHookHandler = agentsHookHandler
    self.agentsDispatchHandler = agentsDispatchHandler
    self.agentsDispatchCompleteHandler = agentsDispatchCompleteHandler
    self.agentsDispatchAbandonHandler = agentsDispatchAbandonHandler
    self.agentsWaitHandler = agentsWaitHandler
    self.agentsResumeHandler = agentsResumeHandler
    self.taskHandler = taskHandler
    self.inboxHandler = inboxHandler
    self.eventsHandler = eventsHandler
    self.missionHandler = missionHandler
    self.messageHandler = messageHandler
    self.profilesHandler = profilesHandler
    self.projectsHandler = projectsHandler
    self.worktreeHandler = worktreeHandler
    self.focusHandler = focusHandler
    self.sendHandler = sendHandler
    self.keyHandler = keyHandler
    self.readHandler = readHandler
    self.createHandler = createHandler
    self.closeHandler = closeHandler
    self.tabHandler = tabHandler
    self.paneHandler = paneHandler
    self.workflowHandler = workflowHandler
    self.canvasHandler = canvasHandler
  }

  func route(
    _ envelope: CommandEnvelope,
    context: CLICommandContext = CLICommandContext()
  ) async -> CommandResponse {
    #if DEBUG
      if let recorder {
        return await recorder.record(envelope, caller: actor(for: context)) {
          await perform(envelope, context: context)
        }
      }
    #endif
    return await perform(envelope, context: context)
  }

  /// The name of the caller in the event log.
  private func actor(for context: CLICommandContext) -> String {
    resolveDispatchCaller(context).map { "pane:" + $0.surfaceID.uuidString }
      ?? context.callerProcessID.map { "cli:" + String($0) } ?? "app"
  }

  /// The launch restore closes the panes that are open in its worktrees. A pane that opens earlier is lost.
  private func waitForLayout() async -> Bool {
    var waited = Duration.zero
    while !layoutReady() {
      guard waited < Self.layoutTimeout, (try? await clock.sleep(for: Self.layoutPollInterval)) != nil else {
        return false
      }
      waited += Self.layoutPollInterval
    }
    return true
  }

  // Intentional exhaustive routing table for the public CLI command union.
  // swiftlint:disable:next cyclomatic_complexity
  private func perform(_ envelope: CommandEnvelope, context: CLICommandContext) async -> CommandResponse {
    if envelope.command.opensPane, await !waitForLayout() {
      return CommandResponse(
        ok: false,
        command: envelope.command.name,
        schemaVersion: "prowl.cli.\(envelope.command.name).v1",
        error: CommandError(
          code: CLIErrorCode.timeout,
          message: "Prowl is still restoring the workspace. Please retry in a moment."
        )
      )
    }
    // No suspension follows before the handler resolves the same target.
    if let refusal = missionGuard?.refusal(for: envelope.command, context: context) {
      return CommandResponse(
        ok: false,
        command: envelope.command.name,
        schemaVersion: "prowl.cli.\(envelope.command.name).v1",
        error: CommandError(code: CLIErrorCode.missionBoundary, message: refusal.message)
      )
    }
    let handler: any CommandHandler
    switch envelope.command {
    case .open: handler = openHandler
    case .list: handler = listHandler
    case .agents: handler = agentsHandler
    case .agentsRead: handler = agentsReadHandler
    case .agentsSignal: handler = agentsSignalHandler
    case .agentsHook: handler = agentsHookHandler
    case .agentsInput, .agentsDispatch: handler = agentsDispatchHandler
    case .agentsDispatchComplete: handler = agentsDispatchCompleteHandler
    case .agentsDispatchAbandon: handler = agentsDispatchAbandonHandler
    case .agentsWait: handler = agentsWaitHandler
    case .agentsResume: handler = agentsResumeHandler
    case .task: handler = taskHandler
    case .inbox: handler = inboxHandler
    case .eventsExport: handler = eventsHandler
    case .mission: handler = missionHandler
    case .message: handler = messageHandler
    case .profiles, .profilesRuntimes, .profilesAdd, .profilesUpdate: handler = profilesHandler
    case .projectsSuggest, .projectsResolve, .projectsAdd, .foldersList: handler = projectsHandler
    case .worktreeCreate, .worktreeArchive, .worktreeList: handler = worktreeHandler
    case .focus: handler = focusHandler
    case .send: handler = sendHandler
    case .key: handler = keyHandler
    case .read: handler = readHandler
    case .create: handler = createHandler
    case .close: handler = closeHandler
    case .tab: handler = tabHandler
    case .pane: handler = paneHandler
    case .workflow: handler = workflowHandler
    case .canvas: handler = canvasHandler
    }
    let paneMaker = envelope.command.canMakePane ? missionGuard?.paneMaker(context) : nil
    return await PaneMaker.$current.withValue(paneMaker) {
      await handle(envelope, context: context, handler: handler)
    }
  }

  private func handle(
    _ envelope: CommandEnvelope, context: CLICommandContext, handler: any CommandHandler
  ) async -> CommandResponse {
    switch envelope.command {
    case .create, .tab, .pane, .agentsDispatch, .agentsDispatchAbandon, .agentsResume, .workflow, .message, .inbox,
      .task, .mission:
      let actor = actor(for: context)
      return await CoordinationStore.$actor.withValue(actor) {
        await CoordinationStore.$eventActor.withValue(eventIdentity(actor)) {
          await handler.handle(envelope: envelope, context: context)
        }
      }
    default:
      return await handler.handle(envelope: envelope, context: context)
    }
  }
}

extension Command {
  /// `open` and `agents resume` also open panes, but they wait in their own handlers. `mission resume` looks at the
  /// worktrees first, so they must be there.
  fileprivate var opensPane: Bool {
    switch self {
    case .create: true
    case .tab(let input): input.action == .create
    case .workflow(let input): input.action == .run
    case .mission(.resume): true
    default: false
    }
  }
}

extension Command {
  fileprivate var canMakePane: Bool {
    switch self {
    case .open, .create, .tab, .agentsResume, .worktreeCreate, .workflow: true
    default: false
    }
  }
}

// MARK: - Stub handler (placeholder until real handlers are implemented)

struct StubCommandHandler: CommandHandler {
  let command: String

  // swiftlint:disable:next async_without_await
  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    CommandResponse(
      ok: false,
      command: command,
      schemaVersion: "prowl.cli.\(command).v1",
      error: CommandError(
        code: "NOT_IMPLEMENTED",
        message: "Command '\(command)' is not yet implemented."
      )
    )
  }
}
