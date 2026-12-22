import Foundation

private let agentRecordLogger = ProwlLogger("AgentRecords")

/// The durable records of the agents that Prowl starts from a Profile (docs-ai 103 A6a), by the
/// pane where each one runs now. Only the owner of the data folder keeps records: a second
/// instance has no store, and records nothing.
///
/// A record is live from the launch until its pane closes or its agent ends. Then it is gone,
/// and it stays gone: a later agent in the same pane is not the agent of the record.
@MainActor
final class AgentRecordBook {
  typealias Record = AgentRecord

  private struct Live {
    let id: String
    let agent: DetectedAgent
    var sessionID: String?
    /// A managed hook reported a session. It belongs to the launch, so it wins over the
    /// detector, which can lag a new conversation and would otherwise make the ID go back.
    var hookOwnsSession = false
  }

  private let store: CoordinationStore?
  private let now: @MainActor () -> Date
  private let makeID: @MainActor () -> String
  private var live: [UUID: Live] = [:]

  init(
    store: CoordinationStore?,
    now: @escaping @MainActor () -> Date = Date.init,
    makeID: @escaping @MainActor () -> String = { UUID().uuidString }
  ) {
    self.store = store
    self.now = now
    self.makeID = makeID
  }

  /// False in a second instance: it keeps no records.
  var isDurable: Bool { store != nil }

  func agentID(surfaceID: UUID) -> String? {
    live[surfaceID]?.id
  }

  var agentIDsBySurfaceID: [UUID: String] {
    live.mapValues(\.id)
  }

  func launched(_ plan: AgentProfileLaunchPlan, surfaceID: UUID, in worktree: Worktree) {
    guard let store else { return }
    let time = now()
    let record = Record(
      id: makeID(), created: time, changed: time, state: .live, profileID: plan.profileID.uuidString,
      runtime: plan.runtime.rawValue,
      worktree: Record.Worktree(
        id: worktree.id, path: worktree.location.path, root: worktree.repositoryLocation.path,
        branch: worktree.name),
      lastPane: surfaceID.uuidString)
    do {
      try store.startAgent(record)
    } catch {
      agentRecordLogger.warning("Could not store the record of a launched agent.", error: error)
      return
    }
    store.locateInbox(agentID: record.id, at: surfaceID)
    live[surfaceID] = Live(id: record.id, agent: plan.runtime.agent)
  }

  /// The detector reported the pane's agent. Only an `exact` session of the launched runtime counts.
  func detected(_ entry: ActiveAgentEntry) {
    guard let session = entry.session, session.confidence == .exact,
      let record = live[entry.surfaceID], record.agent == entry.agent, !record.hookOwnsSession
    else { return }
    saveSession(session.id, surfaceID: entry.surfaceID, fromHook: false)
  }

  /// A managed hook of the launch reported its session; Prowl accepts these only as `exact`.
  func hookReported(sessionID: String?, surfaceID: UUID) {
    guard let sessionID, !sessionID.isEmpty else { return }
    saveSession(sessionID, surfaceID: surfaceID, fromHook: true)
  }

  func surfaceClosed(_ surfaceID: UUID) {
    retire(surfaceID, reason: .paneClosed)
  }

  /// The launched agent ended and the pane stays.
  func agentEnded(_ surfaceID: UUID) {
    retire(surfaceID, reason: .agentExit)
  }

  /// Nil in a second instance, which cannot read the store.
  func goneRecords() throws -> [Record]? {
    try store?.agents(state: .gone)
  }

  private func saveSession(_ sessionID: String, surfaceID: UUID, fromHook: Bool) {
    guard let store, var record = live[surfaceID] else { return }
    defer { live[surfaceID] = record }
    if record.sessionID != sessionID {
      do {
        try store.updateAgentSession(id: record.id, sessionID: sessionID, at: now())
      } catch {
        // The next report tries again. A hook whose ID is not stored does not own the
        // session yet, so the detector can still save the same exact ID.
        agentRecordLogger.warning("Could not store the session of an agent.", error: error)
        return
      }
      record.sessionID = sessionID
    }
    if fromHook { record.hookOwnsSession = true }
  }

  private func retire(_ surfaceID: UUID, reason: Record.GoneReason) {
    guard let store, let record = live.removeValue(forKey: surfaceID) else { return }
    store.locateInbox(agentID: record.id, at: nil)
    do {
      try store.retireAgent(id: record.id, reason: reason, at: now())
    } catch {
      // The row stays live until the next owner opens the store and retires it (`restart`).
      agentRecordLogger.warning("Could not mark an agent record gone.", error: error)
    }
  }
}
