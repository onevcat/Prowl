import Foundation
import ProwlCLIShared

/// Opens the pane of a member (docs-ai 103.029). Each launch of a member goes through `launch`, so a rule about
/// member panes needs one place.
@MainActor
final class MissionLauncher {
  struct Environment {
    /// Can suspend. It must not open a pane.
    var prepare: @MainActor (CLIProfileLaunchRequest) async -> Result<CLIProfileLaunchRequest, CLIProfileLaunchFailure>
    /// Opens the pane without a suspension.
    var launch: @MainActor (CLIProfileLaunchRequest) -> Result<TabResolvedTarget, CLIProfileLaunchFailure>
    var cancelPreparation: @MainActor (CLIProfileLaunchRequest) -> Void
    var rollback: @MainActor (TabResolvedTarget) -> Void
    var bindTask: @MainActor (String, TabResolvedTarget) throws -> Void
    var agentID: @MainActor (UUID) -> String?
    /// Gives the open tasks of a member (by agent ID) to its new session.
    var continueTasks: @MainActor (String, TabResolvedTarget) -> AgentDispatchResumption
  }

  enum Session {
    case first
    /// The member keeps its agent ID, and so its tasks and its inbox.
    case new(agentID: String)
    /// Only the tree resume can replace a session that cannot continue. It gives no new task.
    case recovery(agentID: String)
    /// The caller waits until the pane hosts the agent, and then moves the tasks.
    case resume(CLIProfileResume)
  }

  struct Launched {
    let target: TabResolvedTarget
    let task: AgentDispatchSnapshot?
    var continued: [String] = []
    let warnings: [MissionWarning]
  }

  /// The groups that the card and the lines of Prowl tell each member to use. Prowl checks each command by its caller.
  /// `send` and `key` are not here: they type into other panes (docs-ai 103.045).
  static let allowedCommands = ["prowl mission", "prowl task", "prowl inbox", "prowl message"]

  private let store: CoordinationStore
  private let tasks: AgentDispatchStore
  private let queue: HeldMessageQueue
  private let environment: Environment
  /// The panes whose card says that they have no network. A resumed session gets no card, but it can ask for it.
  private(set) var panesWithoutNetwork: Set<UUID> = []

  init(store: CoordinationStore, tasks: AgentDispatchStore, queue: HeldMessageQueue, environment: Environment) {
    self.store = store
    self.tasks = tasks
    self.queue = queue
    self.environment = environment
  }

  struct Request {
    let place: MissionLaunch
    let mission: MissionRecord
    let member: MissionCard.Member
    let profile: AgentProfile
    let worktree: TabResolvedTarget
    var session = Session.first
    var sourceMissionID: String?
    /// Evaluated after the preparation, because the open brief can change meanwhile.
    var task: (() throws -> (AgentDispatchStore.MissionTask, body: String))?
  }

  /// Starts the member with its card and its first task. A failure leaves no pane, no task and no place.
  func launch(_ request: Request) async throws -> Launched {
    var task: AgentDispatchSnapshot?
    var prepared: CLIProfileLaunchRequest?
    var target: TabResolvedTarget?
    do {
      let protocolText = try request.mission.protocolBody.map(store.readBody)
      func card(hasNetwork: Bool = true) -> String {
        MissionCard.text(
          mission: request.mission, member: request.member, protocolText: protocolText, hasNetwork: hasNetwork)
      }
      let isInSystemPrompt = AgentProfileLaunchPlanner.acceptsSystemPromptFile(request.profile)
      var resume: CLIProfileResume?
      var restartedID: String?
      switch request.session {
      case .first: break
      case .new(let agentID), .recovery(let agentID): restartedID = agentID
      case .resume(let value): resume = value
      }
      // A session that continues has the card already.
      let hasFirstText = resume == nil && (request.task != nil || !isInSystemPrompt)
      var launch = CLIProfileLaunchRequest(
        resource: .tab, target: request.worktree, profile: request.profile,
        prompt: hasFirstText ? Self.placeholder : nil, path: nil, direction: nil, background: true, dispatchID: nil,
        resume: resume)
      launch.startsMember = true
      launch.allowedCommands = Self.allowedCommands
      launch.restartedAgentID = restartedID
      if isInSystemPrompt {
        launch.systemPromptFile = try store.writeMissionCard(
          card(), missionID: request.mission.id, member: request.member.name)
      }
      launch = try await environment.prepare(launch).get()
      prepared = launch
      guard !Task.isCancelled else {
        throw CommandFailure(CLIErrorCode.timeout, "The command was cancelled before the member started.")
      }

      try checkPreparedLaunch(request)
      if let (mission, body) = try request.task?() { task = try tasks.issue(mission, body: body) }
      if hasFirstText {
        launch.firstText = firstText(
          for: request, task: task, card: isInSystemPrompt ? nil : card(hasNetwork: launch.hasNetwork),
          restarted: restartedID != nil)
      }
      let opened = try environment.launch(launch).get()
      prepared = nil
      target = opened
      guard let pane = UUID(uuidString: opened.paneID) else { throw MissionRefusal.launchEnded }
      panesWithoutNetwork.formUnion(launch.hasNetwork ? [] : [pane])
      if let task { try environment.bindTask(task.record.id, opened) }
      // The record of a resumed agent becomes live only when its session reports from the pane.
      try store.bind(request.place, to: pane, agentID: resume?.agentID ?? environment.agentID(pane))
      if let task { queue.taskDelivered(task.record.id, to: opened.paneID) }
      var warnings =
        launch.preparedLaunch?.warnings.map { MissionWarning(code: $0.code.rawValue, message: $0.message) } ?? []
      let continued = restartedID.map { environment.continueTasks($0, opened) } ?? .init()
      if !continued.isComplete { warnings.append(Self.tasksNotMoved(continued)) }
      return Launched(target: opened, task: task, continued: continued.moved, warnings: warnings)
    } catch {
      if let task { tasks.cancelIssuance(dispatchID: task.record.id) }
      if let prepared { environment.cancelPreparation(prepared) }
      if let target { environment.rollback(target) }
      store.release(request.place, pendingWrites: tasks.pendingWrites)
      throw error
    }
  }

  private func firstText(
    for request: Request, task: AgentDispatchSnapshot?, card: String?, restarted: Bool
  ) -> String {
    if case .recovery = request.session, store.pauses.holds(request.mission.id) {
      return "This Mission is paused. Do not work. End your turn and wait for Prowl."
    }
    let pointer = task.map { AgentDispatchPrompt.pointer(id: $0.record.id, isBrief: request.member.isLead) }
    let wait = restarted ? Self.waitForOpenTasks : Self.wait
    return [card, pointer ?? (card == nil ? nil : wait)].compactMap(\.self).joined(separator: "\n\n---\n")
  }

  /// A close can revoke the place during preparation. A pause still allows session recovery.
  private func checkPreparedLaunch(_ request: Request) throws {
    try store.requirePlace(request.place)
    switch request.session {
    case .first, .new:
      try store.pauses.checkLaunch(in: request.mission.id)
      if let source = request.sourceMissionID { try store.pauses.checkLaunch(in: source) }
    case .resume, .recovery: break
    }
  }

  /// The plan needs a prompt before the ID of the task is known.
  private static let placeholder = "Prowl Mission"
  private static let wait = "No task is open. Do nothing now. End your turn and wait for the person or for Prowl."
  private static let waitForOpenTasks =
    "You have a new session. Prowl types your open tasks into this pane next. Do nothing now. End your turn."

  private static func tasksNotMoved(_ result: AgentDispatchResumption) -> MissionWarning {
    let tasks = result.failed.isEmpty ? "its open tasks" : "the tasks " + result.failed.joined(separator: ", ")
    return MissionWarning(
      code: "TASKS_NOT_MOVED",
      message: "Prowl could not give \(tasks) to the new session. Use prowl task move or prowl task cancel.")
  }
}

extension MissionCard.Member {
  nonisolated var isLead: Bool { seat == MissionSeat.lead }
}
