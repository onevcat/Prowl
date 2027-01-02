import Foundation
import ProwlCLIShared

/// Starts the agent of New Mission in the folder of the coordinators (docs-ai 103.045). The row of the coordinator is
/// saved first, so a start that fails keeps the request of the person.
@MainActor
final class CoordinatorLauncher {
  struct Environment {
    var profiles: @MainActor () -> [AgentProfile]
    /// Makes the folder when it is missing, and waits until Prowl shows it.
    var folder: @MainActor () async throws -> TabResolvedTarget
    /// As for a member of a Mission.
    var launch: MissionLauncher.Environment
    var closePane: @MainActor (UUID) -> Void
    var isResuming: @MainActor (_ agentID: String) -> Bool
  }

  /// The commands that the card names. `send` and `key` are not here: they type into other panes.
  static let allowedCommands = MissionLauncher.allowedCommands + ["prowl worktree list", "prowl profiles list"]

  private let store: CoordinationStore
  private let pendingWrites: CoordinationPendingWrites
  private let environment: Environment

  var profiles: @MainActor () -> [AgentProfile] { environment.profiles }

  init(store: CoordinationStore, pendingWrites: CoordinationPendingWrites, environment: Environment) {
    self.store = store
    self.pendingWrites = pendingWrites
    self.environment = environment
  }

  /// The failed pane belongs to this launch, not to the new agent recorded in the same row.
  struct Saved {
    let row: NewMissionCoordinator
    let replacing: UUID?
  }

  /// Throws only when it saved nothing. Each later problem is in the result, and its row can start again.
  func start(_ request: NewMissionRequest, inBackground: Bool = false) async throws -> NewMissionCoordinator {
    await launch(try save(request).row, inBackground: inBackground)
  }

  /// Starts a new agent for a row whose start failed, and closes the pane of the failed one.
  func retry(
    _ id: String, with request: NewMissionRequest? = nil, inBackground: Bool = false
  ) async throws -> NewMissionCoordinator {
    let saved = try save(request ?? store.coordinator(id: id).request, retrying: id)
    let started = await launch(saved.row, inBackground: inBackground)
    if let pane = saved.replacing { environment.closePane(pane) }
    return started
  }

  /// Closing the last tab would select another project. The caller closes it after switching to the new pane,
  /// or after the launch fails.
  func save(_ request: NewMissionRequest, retrying id: String? = nil) throws -> Saved {
    _ = try check(request)
    guard let id else { return Saved(row: try store.registerCoordinator(request), replacing: nil) }
    let pane = try pane(of: store.coordinator(id: id))
    return Saved(row: try store.retryCoordinator(id, with: request), replacing: pane)
  }

  /// The full text for the form of a retry. The list has only its first line.
  func request(of id: String) throws -> NewMissionRequest { try store.coordinator(id: id).request }

  /// Closes the pane and the row. Only for an act of the person.
  func remove(_ id: String) throws {
    let coordinator = try store.coordinator(id: id)
    guard coordinator.agentID.map(environment.isResuming) != true else { throw NewMissionRefusal.isResuming }
    let pane = try pane(of: coordinator)
    try store.removeCoordinator(id)
    if let pane { environment.closePane(pane) }
  }

  /// A resume moves the agent to a new pane, and the old pane is then a shell of the person.
  private func pane(of coordinator: NewMissionCoordinator) throws -> UUID? {
    try coordinator.agentID.flatMap(store.agent(id:)).flatMap { UUID(uuidString: $0.lastPane) }
  }

  private func check(_ request: NewMissionRequest) throws -> AgentProfile {
    guard !request.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw NewMissionRefusal.emptyRequest
    }
    guard let profile = environment.profiles().first(where: { $0.id.uuidString == request.profileID }) else {
      throw NewMissionRefusal.profileMissing
    }
    guard AgentRuntimeAdapterRegistry.canResume(profile.runtime) else { throw NewMissionRefusal.runtimeNotSupported }
    return profile
  }

  func launch(_ coordinator: NewMissionCoordinator, inBackground: Bool) async -> NewMissionCoordinator {
    var prepared: CLIProfileLaunchRequest?
    var opened: TabResolvedTarget?
    do {
      let request = coordinator.request
      let profile = try check(request)
      let isInSystemPrompt = AgentProfileLaunchPlanner.acceptsSystemPromptFile(profile)
      var launch = CLIProfileLaunchRequest(
        resource: .tab, target: try await environment.folder(), profile: profile, prompt: request.text, path: nil,
        direction: nil, background: inBackground, dispatchID: nil)
      launch.startsMember = true
      launch.allowedCommands = Self.allowedCommands
      let permitted = request.profiles.map(environment.profiles().names(of:))
      if isInSystemPrompt {
        let card = CoordinatorCard.text(repositories: request.repositories, profiles: permitted)
        launch.systemPromptFile = try store.writeMissionCard(
          card + "\n" + CoordinatorCard.showAgain, missionID: coordinator.id, member: CoordinationStore.coordinatorName)
      }
      launch = try await environment.launch.prepare(launch).get()
      prepared = launch
      if !isInSystemPrompt {
        let card = CoordinatorCard.text(
          .beforeRequest, repositories: request.repositories, profiles: permitted, hasNetwork: launch.hasNetwork)
        launch.firstText = [card, CoordinatorCard.showAgain, "", "---", request.text].joined(separator: "\n")
      }
      try store.pauses.checkLaunch()
      // The person can remove the row while the launch gets ready.
      guard try store.coordinator(id: coordinator.id).state == .starting else { throw NewMissionRefusal.notFound }
      let target = try environment.launch.launch(launch).get()
      prepared = nil
      opened = target
      guard let agentID = UUID(uuidString: target.paneID).flatMap(environment.launch.agentID) else {
        throw MissionRefusal.launchEnded
      }
      try store.bindCoordinator(coordinator.id, agentID: agentID)
      return coordinator.with(state: .starting, agentID: agentID)
    } catch {
      if let prepared { environment.launch.cancelPreparation(prepared) }
      if let opened { environment.launch.rollback(opened) }
      let failure = NewMissionCoordinator.Failure.launch(MissionCommandHandler.failure(error).error.message)
      // No pane is left that could end this start, so a lock must not lose the failure.
      pendingWrites.save(
        id: "coordinator:" + coordinator.id, onFailure: "Could not save the failed start of a coordinator."
      ) { [store] in try store.failCoordinator(coordinator.id, failure) }
      return coordinator.with(state: .interrupted, failure: failure)
    }
  }
}
