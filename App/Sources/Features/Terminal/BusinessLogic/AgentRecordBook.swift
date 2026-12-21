import Foundation

private let agentRecordLogger = ProwlLogger("AgentRecords")

/// The durable records of the agents that Prowl starts from a Profile (docs-ai 103 A6a), by the
/// pane where each one runs now. Only the owner of the data folder keeps records: a second
/// instance has no store, and records nothing.
///
/// A record is live from the launch until its pane closes or its agent ends. Then it is gone:
/// a later agent in the same pane is not the agent of the record. Only `prowl agents resume`
/// makes a gone record live again, in the new pane, when that pane hosts the agent of the record.
@MainActor
final class AgentRecordBook {
  typealias Record = AgentRecord

  /// Why a resumed launch did not become the agent of its record.
  enum ResumeFailure: String, Equatable {
    case agentExit = "agent-exit"
    case paneClosed = "pane-closed"
    case storeFailed = "store-failed"
  }

  /// How one resume stands, by agent ID.
  enum ResumeProgress: Equatable {
    /// The launch has no pane yet (nil), or its pane does not host the agent of the record yet.
    case waiting(surfaceID: UUID?)
    /// The pane reported the session of the record: the record is live there.
    case hosted(surfaceID: UUID)
    /// The record stays gone. The pane stays open.
    case failed(surfaceID: UUID, ResumeFailure)
  }

  private struct Live {
    let id: String
    let agent: DetectedAgent
    var sessionID: String?
    /// A managed hook reported a session. It belongs to the launch, so it wins over the
    /// detector, which can lag a new conversation and would otherwise make the ID go back.
    var hookOwnsSession = false
    /// A hook session whose write failed. The next report and the retirement write it first,
    /// so a failed write does not leave the older session as the latest one.
    var pendingHookSession: String?
  }

  private struct Resume {
    let record: Record
    let agent: DetectedAgent
    /// The worktree as the resume found it; the record saves it when it is live again.
    let worktree: Record.Worktree
    /// The caller of `agents resume`. The record becomes live after the call left the router.
    let actor: String
    var progress = ResumeProgress.waiting(surfaceID: nil)
  }

  private let store: CoordinationStore?
  private let now: @MainActor () -> Date
  private let makeID: @MainActor () -> String
  private var live: [UUID: Live] = [:]
  private var resuming: [String: Resume] = [:]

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
    live[surfaceID] = Live(id: record.id, agent: plan.runtime.agent)
  }

  /// The detector reported the pane's agent. Only an `exact` session of the launched runtime counts.
  func detected(_ entry: ActiveAgentEntry) {
    let exactSession = entry.session.flatMap { $0.confidence == .exact ? $0.id : nil }
    if let exactSession {
      confirmResume(surfaceID: entry.surfaceID, agent: entry.agent, sessionID: exactSession, fromHook: false)
    }
    guard let record = live[entry.surfaceID], record.agent == entry.agent else { return }
    if let pending = record.pendingHookSession {
      saveSession(pending, surfaceID: entry.surfaceID, fromHook: true)
      return
    }
    guard let exactSession, !record.hookOwnsSession else { return }
    saveSession(exactSession, surfaceID: entry.surfaceID, fromHook: false)
  }

  /// A managed hook of the launch reported its session; Prowl accepts these only as `exact`.
  func hookReported(sessionID: String?, surfaceID: UUID) {
    guard let sessionID, !sessionID.isEmpty else { return }
    confirmResume(surfaceID: surfaceID, agent: nil, sessionID: sessionID, fromHook: true)
    saveSession(sessionID, surfaceID: surfaceID, fromHook: true)
  }

  func surfaceClosed(_ surfaceID: UUID) {
    failResume(surfaceID: surfaceID, .paneClosed)
    retire(surfaceID, reason: .paneClosed)
  }

  /// The launched agent ended and the pane stays.
  func agentEnded(_ surfaceID: UUID) {
    failResume(surfaceID: surfaceID, .agentExit)
    retire(surfaceID, reason: .agentExit)
  }

  /// Nil in a second instance, which cannot read the store.
  func goneRecords() throws -> [Record]? {
    try store?.agents(state: .gone)
  }

  // MARK: - Resume

  /// The record of `id` in either state; nil when it is unknown or in a second instance.
  func record(id: String) throws -> Record? {
    try store?.agent(id: id)
  }

  func isResuming(_ id: String) -> Bool {
    resuming[id] != nil
  }

  /// True when `agents resume` could start the agent of the record `id` again: its runtime has a resume
  /// form and Prowl knows its session. A dispatch of such an agent is interrupted, not gone, when it is lost.
  func canResume(_ id: String) -> Bool {
    let record: Record?
    do {
      record = try store?.agent(id: id)
    } catch {
      agentRecordLogger.warning("Could not read the record of an agent.", error: error)
      return false
    }
    guard let record, record.sessionID != nil, let runtime = AgentProfileRuntime(rawValue: record.runtime) else {
      return false
    }
    return AgentRuntimeAdapterRegistry.canResume(runtime)
  }

  /// A record that is live while its pane hosts no agent: the agent ended before the detector
  /// first saw it. The record ends as `agent-exit`.
  func endLiveRecordWithoutAgent(id: String) throws {
    guard let store else { return }
    if let surfaceID = live.first(where: { $0.value.id == id })?.key, let record = live.removeValue(forKey: surfaceID) {
      writePendingHookSession(of: record)
    }
    try store.retireAgent(id: id, reason: .agentExit, at: now())
  }

  /// Holds a gone record for one resume. False when another resume holds it.
  func beginResume(_ record: Record, agent: DetectedAgent, worktree: Record.Worktree, actor: String) -> Bool {
    guard store != nil, resuming[record.id] == nil else { return false }
    resuming[record.id] = Resume(record: record, agent: agent, worktree: worktree, actor: actor)
    return true
  }

  /// The resumed launch opened its pane. It starts no record: the resume reuses its own.
  func resumeLaunched(agentID: String, surfaceID: UUID) {
    resuming[agentID]?.progress = .waiting(surfaceID: surfaceID)
  }

  func resumeProgress(agentID: String) -> ResumeProgress? {
    resuming[agentID]?.progress
  }

  /// Releases the record after a resume succeeded or failed. A pane that did not host the
  /// agent of the record in time keeps running without a record.
  func endResume(agentID: String) {
    resuming.removeValue(forKey: agentID)
  }

  /// The pane of a resume hosts the agent of the record when the detector (for the runtime of
  /// the record) or the managed hook of the launch reports the session of the record. The first
  /// idle screen is no proof: a runtime can show a notice, or update itself and quit.
  private func confirmResume(surfaceID: UUID, agent: DetectedAgent?, sessionID: String, fromHook: Bool) {
    guard let store,
      let match = resuming.first(where: { $0.value.progress == .waiting(surfaceID: surfaceID) }),
      agent.map({ $0 == match.value.agent }) ?? true, sessionID == match.value.record.sessionID
    else { return }
    let (agentID, resume) = (match.key, match.value)
    do {
      try store.resumeAgent(
        id: agentID, lastPane: surfaceID.uuidString, worktree: resume.worktree, actor: resume.actor, at: now())
    } catch {
      agentRecordLogger.warning("Could not store the resume of an agent.", error: error)
      resuming[agentID]?.progress = .failed(surfaceID: surfaceID, .storeFailed)
      return
    }
    live[surfaceID] = Live(id: agentID, agent: resume.agent, sessionID: sessionID, hookOwnsSession: fromHook)
    resuming[agentID]?.progress = .hosted(surfaceID: surfaceID)
  }

  private func failResume(surfaceID: UUID, _ failure: ResumeFailure) {
    guard let agentID = resuming.first(where: { $0.value.progress == .waiting(surfaceID: surfaceID) })?.key
    else { return }
    resuming[agentID]?.progress = .failed(surfaceID: surfaceID, failure)
  }

  // MARK: - Session

  private func saveSession(_ sessionID: String, surfaceID: UUID, fromHook: Bool) {
    guard let store, var record = live[surfaceID] else { return }
    defer { live[surfaceID] = record }
    if record.sessionID != sessionID {
      do {
        try store.updateAgentSession(id: record.id, sessionID: sessionID, at: now())
      } catch {
        // The next report tries again. A hook whose ID is not stored does not own the session
        // yet; it stays pending and wins over the detector at the next report.
        agentRecordLogger.warning("Could not store the session of an agent.", error: error)
        if fromHook { record.pendingHookSession = sessionID }
        return
      }
      record.sessionID = sessionID
    }
    if fromHook {
      record.hookOwnsSession = true
      record.pendingHookSession = nil
    }
  }

  private func writePendingHookSession(of record: Live) {
    guard let store, let pending = record.pendingHookSession, pending != record.sessionID else { return }
    do {
      try store.updateAgentSession(id: record.id, sessionID: pending, at: now())
    } catch {
      agentRecordLogger.warning("Could not store the session of an ending agent.", error: error)
    }
  }

  private func retire(_ surfaceID: UUID, reason: Record.GoneReason) {
    guard let store, let record = live.removeValue(forKey: surfaceID) else { return }
    writePendingHookSession(of: record)
    do {
      try store.retireAgent(id: record.id, reason: reason, at: now())
    } catch {
      // The row stays live until the next owner opens the store and retires it (`restart`).
      agentRecordLogger.warning("Could not mark an agent record gone.", error: error)
    }
  }
}
