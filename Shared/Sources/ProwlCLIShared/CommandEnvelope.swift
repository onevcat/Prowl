// ProwlShared/CommandEnvelope.swift
// The command contract between CLI parser and app command service.

import Foundation

public struct CommandEnvelope: Codable, Sendable {
  public let output: OutputMode
  public let command: Command

  public init(output: OutputMode, command: Command) {
    self.output = output
    self.command = command
  }
}

public enum Command: Codable, Sendable {
  case open(OpenInput)
  case list(ListInput)
  case agents(AgentsInput)
  case agentsRead(AgentReadInput)
  case agentsSignal(AgentSignalInput)
  case agentsHook(AgentNativeHookInput)
  case agentsInput(DispatchInput)
  case agentsDispatch(DispatchInput)
  case agentsDispatchComplete(DispatchCompleteInput)
  case agentsDispatchAbandon(DispatchAbandonInput)
  case agentsWait(AgentWaitInput)
  case agentsResume(AgentsResumeInput)
  case task(TaskInput)
  case inbox(InboxInput)
  case eventsExport(EventsExportInput)
  case mission(MissionInput)
  case message(MessageInput)
  case profiles(ProfilesInput)
  case profilesRuntimes(ProfilesRuntimesInput)
  case profilesAdd(ProfilesAddInput)
  case profilesUpdate(ProfilesUpdateInput)
  case projectsSuggest(ProjectsSuggestInput)
  case projectsResolve(ProjectsResolveInput)
  case projectsAdd(ProjectsAddInput)
  case foldersList(FoldersListInput)
  case worktreeCreate(WorktreeCreateInput)
  case worktreeArchive(WorktreeArchiveInput)
  case worktreeList(WorktreeListInput)
  case focus(FocusInput)
  case send(SendInput)
  case key(KeyInput)
  case read(ReadInput)
  case create(CreateInput)
  case close(CloseInput)
  case tab(TabInput)
  case pane(PaneInput)
  case workflow(WorkflowInput)
  case canvas(CanvasInput)

  public var name: String {
    switch self {
    case .open: "open"
    case .list: "list"
    case .agents: "agents"
    case .agentsRead: "agents.read"
    case .agentsSignal: "agents.signal"
    case .agentsHook: "agents._hook"
    case .agentsInput: "agents.input"
    case .agentsDispatch: "agents.dispatch"
    case .agentsDispatchComplete: "agents.dispatch-complete"
    case .agentsDispatchAbandon: "agents.dispatch-abandon"
    case .agentsWait: "agents.wait"
    case .agentsResume: "agents.resume"
    case .task(let input): "task." + input.action.rawValue
    case .inbox(.list): "inbox"
    case .inbox(.read): "inbox.read"
    case .eventsExport: "events.export"
    case .mission(.status): "mission.status"
    case .mission(.log): "mission.log"
    case .mission(.timeline): "mission.timeline"
    case .mission(.start): "mission.start"
    case .mission(.assign): "mission.assign"
    case .mission(.dismiss): "mission.dismiss"
    case .mission(.report), .mission(.message): "mission.report"
    case .mission(.reply): "mission.reply"
    case .mission(.close): "mission.close"
    case .mission(.reopen): "mission.reopen"
    case .mission(.resume): "mission.resume"
    case .mission(.card), .mission(.coordinatorCard): "mission.card"
    case .message: "message"
    case .profiles: "profiles"
    case .profilesRuntimes: "profiles.runtimes"
    case .profilesAdd: "profiles.add"
    case .profilesUpdate: "profiles.update"
    case .projectsSuggest: "projects.suggest"
    case .projectsResolve: "projects.resolve"
    case .projectsAdd: "projects.add"
    case .foldersList: "folders.list"
    case .worktreeCreate: "worktree.create"
    case .worktreeArchive: "worktree.archive"
    case .worktreeList: "worktree.list"
    case .focus: "focus"
    case .send: "send"
    case .key: "key"
    case .read: "read"
    case .create: "create"
    case .close: "close"
    case .tab: "tab"
    case .pane: "pane"
    case .workflow: "workflow"
    case .canvas: "canvas"
    }
  }
}
