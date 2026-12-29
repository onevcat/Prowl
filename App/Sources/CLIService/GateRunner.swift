import ComposableArchitecture
import Foundation
import ProwlCLIShared

/// The database owns the queue. The runner remembers only which sessions still have teardown effects.
@MainActor
final class GateRunner {
  private let store: CoordinationStore
  private weak var runtime: WorkflowRuntimeCoordinator?
  @Dependency(\.continuousClock) private var clock
  private let snapshot: () -> WorkflowRuntimeSnapshot
  private var draining: [UUID: String] = [:]
  private var scheduled = false
  private static let logger = ProwlLogger("GateRunner")

  init(
    store: CoordinationStore,
    runtime: WorkflowRuntimeCoordinator,
    snapshot: @escaping () -> WorkflowRuntimeSnapshot
  ) {
    self.store = store
    self.runtime = runtime
    self.snapshot = snapshot
  }

  func install() {
    store.gatesChanged = { [weak self] in self?.schedule() }
    store.cancelGateRun = { [weak runtime] run in
      runtime?.dependencies.send(.userAction(runID: run, .cancel))
    }
    store.gateReleased = { [weak self] run in
      self?.draining[run] = nil
      self?.schedule()
    }
    schedule()
  }

  private func schedule() {
    guard !scheduled else { return }
    scheduled = true
    Task { [weak self] in
      guard let self else { return }
      scheduled = false
      do {
        var complete = try store.collectFinishedGates(excluding: Set(draining.keys))
        let saved = store.retryGateProgress { id in
          guard let session = runtime?.dependencies.sessions().first(where: { $0.run.id == id }) else { return nil }
          return WorkflowHistoryIndex(run: session.run)
        }
        if !saved { complete = false }
        for gate in try store.readyGates() where !draining.values.contains(gate.member) {
          do {
            if try start(gate) == .waitingForDetection { complete = false }
          } catch {
            complete = false
            Self.logger.warning("Could not start a submit gate.", error: error)
          }
        }
        if complete { return }
      } catch {
        Self.logger.warning("Could not read the submit gate queue.", error: error)
      }
      try? await clock.sleep(for: .seconds(1))
      if !Task.isCancelled { schedule() }
    }
  }

  private enum StartResult { case settled, waitingForDetection }

  private func start(_ gate: GateAttempt) throws -> StartResult {
    guard let runtime else { return .settled }
    guard let member = try store.missionMember(agentID: gate.member), member.missionID == gate.mission else {
      try store.finishGate(gate, outcome: .refused)
      return .settled
    }
    // A quit removed all panes. Resume can bind this member after its lead.
    let mission = try store.mission(id: gate.mission)
    if member.state == .starting || mission?.state == .interrupted { return .settled }
    if mission?.membersAtQuit.contains(member.id) == true {
      return .settled
    }
    let snapshot = snapshot()
    guard member.state == .live, let pane = member.pane, store.inboxOwner(at: pane) == gate.member,
      let tree = snapshot.resolution.worktrees.first(where: { $0.tabs.flatMap(\.panes).contains { $0.id == pane } })
    else {
      try store.finishGate(gate, outcome: .refused)
      return .settled
    }
    let dependencies = runtime.dependencies
    let live = dependencies.sessions().filter { !$0.run.status.isTerminal }
    var environment = dependencies.admissionEnvironment().busy(live)
    // A replacement session can own the inbox one roster update before workflow admission sees it.
    // Reuse the collector's retry, which rechecks the place, owner and pause before starting.
    guard environment.detectedAgent(pane) != nil else { return .waitingForDetection }
    environment.gate = gate
    environment.checkGateCapacity = { [store] in try store.requireLivePlace() }
    environment.maker = PaneMaker(surfaceID: pane, agentID: gate.member)
    environment.missionRefusal = { use in
      switch use {
      case .source(let id) where id == pane: nil
      case .role(let id) where id == pane: nil
      default: MissionBoundaryRefusal(message: "A gate can bind only its member or a new role pane.")
      }
    }
    let source = WorkflowRunSource(worktree: tree, paneID: pane, paneIsCaller: false)
    let input = WorkflowInput(action: .run, workflow: gate.workflow)
    switch WorkflowRunAdmission.admit(input, source: source, snapshot: snapshot, environment: environment) {
    case .failure(let error):
      try store.finishGate(gate, outcome: .refused, evidence: error.message)
    case .success(let admitted):
      draining[admitted.session.run.id] = gate.member
      dependencies.send(.started(admitted.session, effects: admitted.effects))
    }
    return .settled
  }
}
