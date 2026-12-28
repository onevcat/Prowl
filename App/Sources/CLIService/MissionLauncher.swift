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
  }

  struct Launched {
    let target: TabResolvedTarget
    let task: AgentDispatchSnapshot?
    let warnings: [MissionWarning]
  }

  private let store: CoordinationStore
  private let tasks: AgentDispatchStore
  private let queue: HeldMessageQueue
  private let environment: Environment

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
    /// Evaluated after the preparation, because the open brief can change meanwhile.
    var task: (() throws -> (AgentDispatchStore.MissionTask, body: String))?
  }

  /// Starts the member with its card and its first task. A failure leaves no pane, no task and no place.
  func launch(_ request: Request) async throws -> Launched {
    var task: AgentDispatchSnapshot?
    var prepared: CLIProfileLaunchRequest?
    var target: TabResolvedTarget?
    do {
      let card = MissionCard.text(
        mission: request.mission, member: request.member,
        protocolText: try request.mission.protocolBody.map(store.readBody))
      let isInSystemPrompt = AgentProfileLaunchPlanner.acceptsSystemPromptFile(request.profile)
      let hasFirstText = request.task != nil || !isInSystemPrompt
      var launch = CLIProfileLaunchRequest(
        resource: .tab, target: request.worktree, profile: request.profile,
        prompt: hasFirstText ? Self.placeholder : nil, path: nil, direction: nil, background: true, dispatchID: nil)
      launch.startsMember = true
      if isInSystemPrompt {
        launch.systemPromptFile = try store.writeMissionCard(
          card, missionID: request.mission.id, member: request.member.name)
      }
      launch = try await environment.prepare(launch).get()
      prepared = launch
      guard !Task.isCancelled else {
        throw CommandFailure(CLIErrorCode.timeout, "The command was cancelled before the member started.")
      }

      try store.requirePlace(request.place)
      if let (mission, body) = try request.task?() { task = try tasks.issue(mission, body: body) }
      if hasFirstText {
        let pointer = task.map { AgentDispatchPrompt.pointer(id: $0.record.id, isBrief: request.member.isLead) }
        let texts = [isInSystemPrompt ? nil : card, pointer ?? (isInSystemPrompt ? nil : Self.wait)]
        launch.firstText = texts.compactMap(\.self).joined(separator: "\n\n---\n")
      }
      let opened = try environment.launch(launch).get()
      prepared = nil
      target = opened
      guard let pane = UUID(uuidString: opened.paneID) else { throw MissionRefusal.launchEnded }
      if let task { try environment.bindTask(task.record.id, opened) }
      try store.bind(request.place, to: pane, agentID: environment.agentID(pane))
      if let task { queue.taskDelivered(task.record.id, to: opened.paneID) }
      return Launched(
        target: opened, task: task,
        warnings: launch.preparedLaunch?.warnings.map { .init(code: $0.code.rawValue, message: $0.message) } ?? [])
    } catch {
      if let task { tasks.cancelIssuance(dispatchID: task.record.id) }
      if let prepared { environment.cancelPreparation(prepared) }
      if let target { environment.rollback(target) }
      store.release(request.place, pendingWrites: tasks.pendingWrites)
      throw error
    }
  }

  /// The plan needs a prompt before the ID of the task is known.
  private static let placeholder = "Prowl Mission"
  private static let wait = "No task is open. Do nothing now. End your turn and wait for the person or for Prowl."
}

extension MissionCard.Member {
  nonisolated var isLead: Bool { seat == MissionSeat.lead }
}
