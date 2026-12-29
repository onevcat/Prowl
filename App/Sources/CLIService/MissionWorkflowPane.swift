import Foundation
import ProwlCLIShared

/// The pane of a workflow role that a member of a Mission opens. The Mission record keeps the run
/// and the role, so a run leads back to its Mission.
nonisolated struct MissionWorkflowPane: Equatable, Sendable {
  let runID: UUID
  let role: String
  /// The agent ID of the member that started the run.
  var startedBy: String?

  init(runID: UUID, role: String, startedBy: String? = nil) {
    self.runID = runID
    self.role = role
    self.startedBy = startedBy
  }

  /// A launch gives its run to the pane in the environment.
  init?(_ request: WorkflowLaunchRequest) {
    guard let runID = request.environment[WorkflowSchema.runEnvironmentKey].flatMap(UUID.init(uuidString:)) else {
      return nil
    }
    self.init(runID: runID, role: request.role)
  }

  init?(detail: String) {
    let parts = detail.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
    guard parts.count == 4, parts[0] == Self.prefix, let runID = UUID(uuidString: String(parts[1])) else { return nil }
    self.init(runID: runID, role: String(parts[3]), startedBy: parts[2].isEmpty ? nil : String(parts[2]))
  }

  var detail: String { "\(Self.prefix) \(runID.uuidString) \(startedBy ?? "") \(role)" }

  private static let prefix: Substring = "workflow"
}

/// The place of one launch, from the reservation until its pane is there.
@MainActor
struct MissionWorkflowPlace {
  let store: CoordinationStore
  let launch: MissionLaunch

  /// Nil when no member of a Mission started the run.
  static func reserve(
    for request: WorkflowLaunchRequest, in store: CoordinationStore?
  ) -> Result<MissionWorkflowPlace?, WorkflowLaunchError> {
    guard let store, let pane = MissionWorkflowPane(request) else { return .success(nil) }
    do {
      return .success(
        try store.reserve(pane, startedBy: PaneMaker.current).map { .init(store: store, launch: $0) })
    } catch {
      return .failure(failure(error))
    }
  }

  /// The Mission can close or pause during preparation. Check immediately before launch.
  func launchFailure() -> WorkflowLaunchError? {
    do {
      try store.requirePlace(launch)
      try store.pauses.checkLaunch(in: launch.missionID)
      return nil
    } catch {
      return Self.failure(error)
    }
  }

  func bind(to surfaceID: UUID) -> WorkflowLaunchError? {
    do {
      try store.bind(launch, to: surfaceID, agentID: nil)
      return nil
    } catch {
      return Self.failure(error)
    }
  }

  func release(pendingWrites: CoordinationPendingWrites) {
    store.release(launch, pendingWrites: pendingWrites)
  }

  private static func failure(_ error: Error) -> WorkflowLaunchError {
    switch error as? MissionRefusal {
    case .paused, .allPaused:
      .failed(
        MissionCommandHandler.failure(error).error.message
          + " After the pause ends, choose Retry in the workflow. It does not continue automatically.")
    case .liveLimit:
      .failed(
        "the Missions already have \(MissionLimits.live) live panes. "
          + "prowl mission status shows them. Close one, then relaunch the role")
    case .wrongState(let state):
      .failed("the Mission of this run is \(state.rawValue)")
    case .launchEnded:
      .failed("the Mission of this run closed")
    default:
      .failed("the pane could not be added to its Mission: \(error)")
    }
  }
}

extension CoordinationStore {
  /// A place for the pane, in the Mission of the member that started the run. Nil when no member did.
  func reserve(_ pane: MissionWorkflowPane, startedBy maker: PaneMaker?) throws -> MissionLaunch? {
    guard let party = try maker.flatMap(missionParty(of:)), let mission = party.membership else { return nil }
    var pane = pane
    pane.startedBy = party.agentID
    return try reserve([.pane(detail: pane.detail)], in: mission.missionID).first
  }

  func missionParty(of maker: PaneMaker) throws -> MissionParty? {
    try missionPlace(at: maker.surfaceID)?.party ?? maker.agentID.flatMap(missionParty(agentID:))
  }
}
