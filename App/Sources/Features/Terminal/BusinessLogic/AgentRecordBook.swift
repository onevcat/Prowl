import Foundation
import ProwlCLIShared

private let agentRecordLogger = ProwlLogger("AgentRecords")

/// The durable records of the agents that Prowl starts from a Profile (docs-ai 103 A6a), by the
/// pane where each one runs now. Only the owner of the data folder keeps records: a second
/// instance has no store, and records nothing.
///
/// A record is live from the launch until its pane closes or its agent ends. Then it is gone:
/// a later agent in the same pane is not the agent of the record. Two things make a gone record live
/// again: `prowl agents resume`, in the new pane, when that pane hosts the agent of the record, and the
/// undo of a close, in the same pane, when the process of the agent did not stop.
@MainActor
final class AgentRecordBook {
  typealias Record = AgentRecord

  static let undoActor = "app.undo-close"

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

  private struct PendingSession {
    let id: String
    let time: Date
    let key: String
  }

  /// Queued writes follow this launch, even if the pane closes or hosts someone else.
  private final class Live {
    let id: String
    let agent: DetectedAgent
    var started: Bool
    var sessionID: String?
    var hookOwnsSession: Bool
    /// Reports can repeat or cycle through sessions before a lock clears.
    var pendingSession: PendingSession?
    var processes: [LocalProcessGeneration] = []
    // A resumed launch waits for dispatch settlement and a matching roster entry, in either order.
    var awaitingDelivery = false
    var awaitingDispatches = false
    /// An undo brought the pane back. The agent kept its conversation, so it gets only what it did not read.
    var isReturned = false
    var moved: [InboxItem.TaskVersion] = []

    init(
      id: String, agent: DetectedAgent, started: Bool = false, sessionID: String? = nil, hookOwnsSession: Bool = false
    ) {
      self.id = id
      self.agent = agent
      self.started = started
      self.sessionID = sessionID
      self.hookOwnsSession = hookOwnsSession
    }

    var publishedID: String? { started ? id : nil }
  }

  private struct Resume {
    let record: Record
    let agent: DetectedAgent
    /// The worktree as the resume found it; the record saves it when it is live again.
    let worktree: Record.Worktree
    /// The caller of `agents resume`. The record becomes live after the call left the router.
    let actor: String
    let identity: CoordinationEventActor?
    var progress = ResumeProgress.waiting(surfaceID: nil)
    /// The local processes of the pane while it does not host the agent of the record.
    var processes: [LocalProcessGeneration] = []
  }

  /// The agent of a closed pane that an undo can still bring back.
  private struct Closed {
    let agentID: String
    let agent: DetectedAgent
    let hookOwnsSession: Bool
    let processes: [LocalProcessGeneration]
  }

  private let store: CoordinationStore?
  private let pendingWrites: CoordinationPendingWrites
  private let now: @MainActor () -> Date
  private let makeID: @MainActor () -> String
  private let processStartDate: @MainActor (pid_t) -> Date?
  weak var tasks: AgentDispatchStore?
  var launchGeneration: (UUID) -> LocalProcessGeneration? = { _ in nil }
  var hasForegroundJob: (UUID, LocalProcessGeneration?) -> Bool = { _, _ in false }
  var rosterAgent: (UUID) -> DetectedAgent? = { _ in nil }
  /// The last value is false when the agent kept its conversation and needs no list of its open work.
  var restoreInbox: (String, UUID, [InboxItem.TaskVersion], Bool) throws -> Void = { _, _, _, _ in }
  /// The agent (by ID) runs again in the pane that an undo brought back. Its tasks can follow.
  var agentReturned: (String, UUID) -> Void = { _, _ in }
  /// The pane of a resume hosts the agent of the record (by ID), or cannot host it any more.
  var resumeSettled: (String) -> Void = { _ in }
  /// A resume began or ended.
  var resumingChanged: () -> Void = {}
  var stoppedAgentsChanged: ([StoppedAgent]) -> Void = { _ in }
  /// Resumes the agent of a record (by ID) as `agents resume` does, in the same handler: a call from the app
  /// and one from the CLI share a resume that waits.
  var resumeAgent: (String) async -> AgentResumeFailure? = { _ in .other }
  /// The agents that stopped when Prowl last quit and that `agents resume` can still bring back
  /// (docs-ai 103.028), the last started first. In memory only: the next launch has its own.
  private(set) var stoppedAgents: [StoppedAgent] = []
  private var live: [UUID: Live] = [:]
  private var resuming: [String: Resume] = [:] {
    didSet { if resuming.count != oldValue.count { resumingChanged() } }
  }
  /// The last local processes of each gone record, in memory only: a restart outlives none of them.
  private var lastProcesses: [String: [LocalProcessGeneration]] = [:]
  private var closed: [UUID: Closed] = [:]
  /// The panes that an undo brought back while a lock holds the write.
  private var returning: Set<UUID> = []

  init(
    store: CoordinationStore?,
    pendingWrites: CoordinationPendingWrites = CoordinationPendingWrites(),
    now: @escaping @MainActor () -> Date = Date.init,
    makeID: @escaping @MainActor () -> String = { UUID().uuidString },
    processStartDate: @escaping @MainActor (pid_t) -> Date? = { ProcessDetection.processStartDate(pid: $0) }
  ) {
    self.store = store
    self.pendingWrites = pendingWrites
    self.now = now
    self.makeID = makeID
    self.processStartDate = processStartDate
    stoppedAgents = (store?.stoppedAgents ?? []).filter { canResume($0) && !isReleased($0) }.compactMap { id in
      guard let record = try? store?.agent(id: id) else { return nil }
      return StoppedAgent(
        id: id, profileID: record.profileID, runtime: record.runtime, worktreePath: record.worktree.path,
        branch: record.worktree.branch, started: record.created)
    }.sorted { $0.started > $1.started }
    store?.isResumingGateMember = { [weak self] id in
      guard let self else { return false }
      // A session hook can confirm the record before the roster sees the agent.
      return isResuming(id) || live.values.contains { $0.id == id && $0.awaitingDelivery }
    }
  }

  /// False in a second instance: it keeps no records.
  var isDurable: Bool { store != nil }

  func agentID(surfaceID: UUID) -> String? {
    live[surfaceID]?.publishedID
  }

  /// A hook may be followed by an old turn end while its session change waits for the store.
  func awaitingRecovery(in pane: UUID) -> Bool {
    guard let record = live[pane] else { return false }
    return record.awaitingDelivery || (record.sessionID != nil && record.pendingSession != nil)
  }

  var agentIDsBySurfaceID: [UUID: String] {
    live.compactMapValues(\.publishedID)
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
    let launch = Live(id: record.id, agent: plan.runtime.agent)
    live[surfaceID] = launch
    pendingWrites.save(id: "start:" + record.id, onFailure: "Could not store the record of a launched agent.") {
      [weak self] in
      do {
        try store.startAgent(record)
      } catch {
        if (error as? SQLiteFailure)?.isLock != true, self?.live[surfaceID] === launch {
          self?.live[surfaceID] = nil
        }
        throw error
      }
      launch.started = true
      if self?.live[surfaceID] === launch {
        store.locateInbox(agentID: record.id, at: surfaceID)
      }
    }
  }

  /// A member of a Mission starts a new session in a new pane (docs-ai 103.034). Its record keeps the ID, so its
  /// tasks and its inbox stay. The launch itself is the agent: there is no earlier session to wait for.
  /// The pane has no agent ID when this fails.
  func restarted(_ agentID: String, _ plan: AgentProfileLaunchPlan, surfaceID: UUID, in worktree: Worktree) {
    guard let store, resuming[agentID] == nil else { return }
    do {
      try store.resumeAgent(
        id: agentID, lastPane: surfaceID.uuidString,
        worktree: Record.Worktree(
          id: worktree.id, path: worktree.location.path, root: worktree.repositoryLocation.path,
          branch: worktree.name),
        newRuntime: plan.runtime.rawValue, actor: CoordinationStore.actor, at: now())
    } catch {
      agentRecordLogger.warning("Could not store the new session of an agent.", error: error)
      return
    }
    let record = Live(id: agentID, agent: plan.runtime.agent, started: true)
    record.awaitingDelivery = true
    record.awaitingDispatches = true
    live[surfaceID] = record
    store.locateInbox(agentID: agentID, at: surfaceID)
    runsAgain(agentID)
  }

  private func runsAgain(_ agentID: String) {
    lastProcesses.removeValue(forKey: agentID)
    if let index = stoppedAgents.firstIndex(where: { $0.id == agentID }) {
      stoppedAgents.remove(at: index)
      stoppedAgentsChanged(stoppedAgents)
    }
  }

  /// Nobody waits for an agent whose Mission closed or whose coordinator was removed.
  func dropReleasedAgents() {
    let left = stoppedAgents.filter { !isReleased($0.id) }
    guard left != stoppedAgents else { return }
    stoppedAgents = left
    stoppedAgentsChanged(left)
  }

  private func isReleased(_ id: String) -> Bool {
    do {
      return try store?.isReleased(agentID: id) == true
    } catch {
      agentRecordLogger.warning("Could not read the Mission of an agent.", error: error)
      return false
    }
  }

  /// The detector reported the pane's agent. Only an `exact` session of the launched runtime counts.
  func detected(_ entry: ActiveAgentEntry) {
    let exactSession = entry.session.flatMap { $0.confidence == .exact ? $0.id : nil }
    if let exactSession {
      confirmResume(surfaceID: entry.surfaceID, agent: entry.agent, sessionID: exactSession, fromHook: false)
    }
    guard let record = live[entry.surfaceID] else { return }
    guard record.agent == entry.agent else {
      dropDelivery(record, cause: HeldMessageQueue.agentGoneCause)
      return
    }
    if record.hookOwnsSession {
      writeSession(of: record)
    } else if let exactSession {
      saveSession(exactSession, for: record)
    }
    deliverIfReady(record, at: entry.surfaceID)
  }

  /// The local processes of the pane's agent (launch first). A known pid keeps its start time, so
  /// only a new pid reads the system.
  func noteProcesses(_ processes: [ProcessRef?], surfaceID: UUID) {
    var pids: [pid_t] = []
    for pid in processes.compactMap({ $0?.localPID }) where !pids.contains(pid) { pids.append(pid) }
    func generations(known: [LocalProcessGeneration]) -> [LocalProcessGeneration] {
      let next = pids.compactMap { pid in
        known.first { $0.pid == pid }
          ?? processStartDate(pid).map { LocalProcessGeneration(pid: pid, startedAt: $0) }
      }
      return next.isEmpty ? known : next
    }
    if let record = live[surfaceID] {
      record.processes = generations(known: record.processes)
    } else if let agentID = waitingAgentID(in: surfaceID), let known = resuming[agentID]?.processes {
      resuming[agentID]?.processes = generations(known: known)
    }
  }

  /// True while a process of the gone record `agentID` still runs. A closed pane does not end its agent at
  /// once (Codex shuts down for a few seconds), and a resume must not start a second process on the session.
  func agentProcessRuns(agentID: String) -> Bool {
    !remainingProcesses(agentID: agentID).isEmpty
  }

  private func remainingProcesses(agentID: String) -> [LocalProcessGeneration] {
    guard let processes = lastProcesses[agentID] else { return [] }
    let running = processes.filter(\.isRunning)
    lastProcesses[agentID] = running.isEmpty ? nil : running
    return running
  }

  /// A managed hook of the launch reported its session; Prowl accepts these only as `exact`.
  func hookReported(sessionID: String?, surfaceID: UUID) {
    guard let sessionID, !sessionID.isEmpty else { return }
    if let agentID = waitingAgentID(in: surfaceID), resuming[agentID]?.processes.isEmpty == true,
      let generation = launchGeneration(surfaceID)
    {
      resuming[agentID]?.processes = [generation]
    }
    confirmResume(surfaceID: surfaceID, agent: nil, sessionID: sessionID, fromHook: true)
    guard let record = live[surfaceID] else { return }
    // The roster may have reported this launch before the hook confirmed its session.
    // It need not emit another change. Use the generation already verified for the hook.
    if record.processes.isEmpty, let generation = launchGeneration(surfaceID) {
      record.processes = [generation]
    }
    // A detector can lag a new conversation. The hook wins even while its write waits.
    record.hookOwnsSession = true
    saveSession(sessionID, for: record)
  }

  /// `isRetained` is true while an undo can bring the pane back.
  func surfaceClosed(_ surfaceID: UUID, isRetained: Bool = false) {
    returning.remove(surfaceID)
    if isRetained, let record = live[surfaceID] {
      closed[surfaceID] = Closed(
        agentID: record.id, agent: record.agent, hookOwnsSession: record.hookOwnsSession, processes: record.processes)
    }
    failResume(surfaceID: surfaceID, .paneClosed)
    retire(surfaceID, reason: .paneClosed)
    store?.endMissionLaunch(at: surfaceID, reason: .paneClosed, pendingWrites: pendingWrites)
    store?.closeCoordinatorPane(surfaceID, pendingWrites: pendingWrites)
  }

  /// No undo can bring these panes back any more.
  func surfacesFreed(_ surfaceIDs: [UUID]) {
    for surfaceID in surfaceIDs {
      closed[surfaceID] = nil
      returning.remove(surfaceID)
    }
  }

  /// An undo brought the pane back. Its agent did not stop with the close, so the record is live again when the same
  /// process still runs. When it ended meanwhile, only the reason of the record changes: nobody lost the agent twice.
  /// A member or a workflow role of a Mission stays gone: its Mission already knows about the loss.
  func surfaceRestored(_ surfaceID: UUID) {
    guard let store else { return }
    returning.insert(surfaceID)
    // It can wait behind the write of the close.
    pendingWrites.save(
      id: "returned:" + surfaceID.uuidString, onFailure: "Could not bring back the agent of a restored pane."
    ) { [weak self] in
      guard let self, returning.contains(surfaceID) else { return }
      if try !store.isMissionLaunch(at: surfaceID) { try bringBack(closed[surfaceID], at: surfaceID, in: store) }
      returning.remove(surfaceID)
      closed[surfaceID] = nil
    }
  }

  private func bringBack(_ closed: Closed?, at surfaceID: UUID, in store: CoordinationStore) throws {
    guard let closed else { return try store.reopenPane(surfaceID, agentID: nil) }
    // A remote agent, or one that no probe saw: Prowl cannot know whether it still runs.
    guard !closed.processes.isEmpty else { return }
    let id = closed.agentID
    guard let record = try store.agent(id: id), record.state == .gone, record.lastPane == surfaceID.uuidString,
      live[surfaceID] == nil, resuming[id].map({ $0.progress == .waiting(surfaceID: nil) }) ?? true,
      // The close ended the start of this coordinator. Its row can only start a new agent.
      try store.coordinator(agentID: id)?.state != .interrupted
    else { return }
    let running = closed.processes.filter(\.isRunning)
    guard !running.isEmpty, !running.contains(where: \.isStopped) else {
      return try store.reopenPane(surfaceID, agentID: id)
    }
    try store.resumeAgent(
      id: id, lastPane: record.lastPane, worktree: record.worktree, actor: Self.undoActor, at: now())
    let launch = Live(
      id: id, agent: closed.agent, started: true, sessionID: record.sessionID, hookOwnsSession: closed.hookOwnsSession)
    launch.processes = running
    launch.awaitingDelivery = true
    launch.awaitingDispatches = true
    launch.isReturned = true
    live[surfaceID] = launch
    store.locateInbox(agentID: id, at: surfaceID)
    runsAgain(id)
    agentReturned(id, surfaceID)
  }

  /// The launched agent ended and the pane stays.
  func agentEnded(_ surfaceID: UUID) {
    failResume(surfaceID: surfaceID, .agentExit)
    retire(surfaceID, reason: .agentExit)
    store?.endMissionLaunch(at: surfaceID, reason: .agentExit, pendingWrites: pendingWrites)
  }

  /// Nil in a second instance, which cannot read the store.
  func goneRecords(caller: LocalProcessGeneration? = nil) throws -> [Record]? {
    try store?.agents(state: .gone).filter { record in
      suspendedProcessOfResume(agentID: record.id) == nil && !agentProcessRuns(agentID: record.id)
        && !hasForegroundJob(in: record, caller: caller)
    }
  }

  func recoveryTaskCounts() throws -> [String: AgentTaskCounts] {
    try store?.recoveryTaskCounts() ?? [:]
  }

  /// A waiting resume can already have a stopped process before endResume
  /// transfers it to lastProcesses. A confirmed pane moves it there on retirement.
  func suspendedProcess(agentID: String) -> LocalProcessGeneration? {
    suspendedProcessOfResume(agentID: agentID) ?? remainingProcesses(agentID: agentID).first(where: \.isStopped)
  }

  /// Only read the store for stopped jobs.
  func suspendedRecords() throws -> [(record: Record, pid: pid_t)] {
    guard let store else { return [] }
    let ids = Set(lastProcesses.keys).union(resuming.keys)
    return try ids.sorted().compactMap { id in
      guard let process = suspendedProcess(agentID: id),
        let record = try store.agent(id: id), record.state == .gone
      else { return nil }
      return (record, process.pid)
    }
  }

  /// Losing the pane binding revokes authority immediately. A stopped job can still own
  /// the runtime session, even when the shell has taken the foreground back.
  func processOfRecord(_ record: Record) -> LocalProcessGeneration? {
    let launch = UUID(uuidString: record.lastPane).flatMap { live[$0] }
    let processes = launch?.id == record.id ? launch?.processes : lastProcesses[record.id]
    let running = processes?.filter(\.isRunning) ?? []
    return running.first(where: \.isStopped) ?? running.first
  }

  func hasForegroundJob(in record: Record, caller: LocalProcessGeneration?) -> Bool {
    guard let pane = UUID(uuidString: record.lastPane) else { return false }
    return hasForegroundJob(pane, caller)
  }

  // MARK: - Resume

  /// The record of `id` in either state; nil when it is unknown or in a second instance.
  func record(id: String) throws -> Record? {
    // Resume reads the session before ending a stale live record. Do not let it use an
    // older session or start a new process ahead of the previous launch's retirement.
    guard !pendingWrites.hasWrite(withPrefix: "session:" + id + ":"), !pendingWrites.contains("gone:" + id) else {
      throw CoordinationStore.Failure.database
    }
    return try store?.agent(id: id)
  }

  /// The record IDs that `reference` can mean: the record with exactly this ID, else each one that starts
  /// with it.
  func recordIDs(matching reference: String) throws -> [String] {
    guard let store else { return [] }
    if try store.agent(id: reference) != nil { return [reference] }
    guard reference.count >= AgentsResumeInput.minimumPrefixLength else { return [] }
    return try store.agentIDs(withPrefix: reference)
  }

  func isLive(_ id: String) -> Bool {
    live.values.contains { $0.id == id && $0.started }
  }

  func isResuming(_ id: String) -> Bool {
    resuming[id] != nil
  }

  /// True when `agents resume` could start the agent of the record `id` again: its runtime has a resume
  /// form and Prowl knows its session. A dispatch of such an agent is interrupted, not gone, when it is lost.
  func canResume(_ id: String) -> Bool {
    do {
      return try checkResume(id)
    } catch {
      agentRecordLogger.warning("Could not read the record of an agent.", error: error)
      return false
    }
  }

  /// As `canResume`, for a caller that must not take a failed read for a session that cannot continue.
  func checkResume(_ id: String) throws -> Bool {
    guard let record = try store?.agent(id: id),
      record.sessionID != nil || pendingWrites.hasWrite(withPrefix: "session:" + id + ":"),
      let runtime = AgentProfileRuntime(rawValue: record.runtime)
    else {
      return false
    }
    return AgentRuntimeAdapterRegistry.canResume(runtime)
  }

  /// A lost dispatch of this agent is interrupted and not gone. A member of a Mission can always get a new
  /// session, also when its own one cannot continue.
  func keepsDispatches(_ id: String) -> Bool {
    if canResume(id) { return true }
    do {
      return try store?.openMissionMember(agentID: id) != nil
    } catch {
      agentRecordLogger.warning("Could not read the Mission of an agent.", error: error)
      return false
    }
  }

  /// A record that is live while its pane hosts no agent: the agent ended before the detector
  /// first saw it. The record ends as `agent-exit`.
  func endLiveRecordWithoutAgent(id: String) throws {
    guard let store else { return }
    if let surfaceID = live.first(where: { $0.value.id == id })?.key {
      _ = removeLiveRecord(at: surfaceID)
    }
    saveRetirement(id: id, reason: .agentExit)
    guard try store.agent(id: id)?.state == .gone else { throw CoordinationStore.Failure.database }
  }

  /// Holds a gone record for one resume. False when another resume holds it.
  func beginResume(_ record: Record, agent: DetectedAgent, worktree: Record.Worktree, actor: String) -> Bool {
    guard store != nil, resuming[record.id] == nil else { return false }
    resuming[record.id] = Resume(
      record: record, agent: agent, worktree: worktree, actor: actor, identity: CoordinationStore.eventActor)
    return true
  }

  /// The resumed launch opened its pane. It starts no record: the resume reuses its own.
  func resumeLaunched(agentID: String, surfaceID: UUID) {
    resuming[agentID]?.progress = .waiting(surfaceID: surfaceID)
  }

  func resumeProgress(agentID: String) -> ResumeProgress? {
    resuming[agentID]?.progress
  }

  /// The suspended process in the pane that waits for the agent of the record.
  func suspendedProcessOfResume(agentID: String) -> LocalProcessGeneration? {
    resuming[agentID]?.processes.first { $0.isRunning && $0.isStopped }
  }

  /// Releases the record after a resume succeeded or failed. The process of a pane that did not host
  /// the agent can still open the session, so the next resume waits for its exit.
  func endResume(agentID: String) {
    guard let resume = resuming.removeValue(forKey: agentID) else { return }
    if !resume.processes.isEmpty { lastProcesses[agentID] = resume.processes }
    // Binding a pane happens before its native session is known. Recheck on success and failure.
    store?.gatesChanged()
  }

  private func waitingAgentID(in surfaceID: UUID) -> String? {
    resuming.first { $0.value.progress == .waiting(surfaceID: surfaceID) }?.key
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
      try CoordinationStore.$eventActor.withValue(resume.identity) {
        try store.resumeAgent(
          id: agentID, lastPane: surfaceID.uuidString, worktree: resume.worktree, actor: resume.actor, at: now())
      }
    } catch {
      agentRecordLogger.warning("Could not store the resume of an agent.", error: error)
      resuming[agentID]?.progress = .failed(surfaceID: surfaceID, .storeFailed)
      resumeSettled(agentID)
      return
    }
    let record = Live(
      id: agentID, agent: resume.agent, started: true, sessionID: sessionID, hookOwnsSession: fromHook)
    record.processes = resume.processes
    record.awaitingDelivery = true
    record.awaitingDispatches = true
    live[surfaceID] = record
    runsAgain(agentID)
    resuming[agentID]?.processes = []
    resuming[agentID]?.progress = .hosted(surfaceID: surfaceID)
    resumeSettled(agentID)
  }

  /// Even when retries ran out, the tasks that committed belong in the new pane.
  func dispatchesResumed(agentID: String, moved: [InboxItem.TaskVersion]) {
    guard case .hosted(let pane) = resuming[agentID]?.progress else { return }
    dispatchesMoved(to: pane, agentID: agentID, moved)
  }

  func dispatchesMoved(to pane: UUID, agentID: String, _ moved: [InboxItem.TaskVersion]) {
    guard let record = live[pane], record.id == agentID else { return }
    // A session switch during a partial resume may already have renewed an earlier move.
    record.awaitingDispatches = false
    record.moved += moved
    deliverIfReady(record, at: pane)
  }

  private func deliverIfReady(_ record: Live, at pane: UUID) {
    guard record.awaitingDelivery, !record.awaitingDispatches, record.pendingSession == nil,
      let agent = rosterAgent(pane)
    else { return }
    guard agent == record.agent else {
      dropDelivery(record, cause: HeldMessageQueue.agentGoneCause)
      return
    }
    pendingWrites.save(id: "restore:" + pane.uuidString, onFailure: "Could not restore the agent inbox.") {
      [weak self] in
      guard let self, live[pane] === record, record.awaitingDelivery, record.pendingSession == nil,
        rosterAgent(pane) == record.agent
      else { return }
      try restoreInbox(record.id, pane, record.moved, !record.isReturned)
      record.awaitingDelivery = false
      record.isReturned = false
      record.moved = []
      store?.gatesChanged()
    }
  }

  private func dropDelivery(_ record: Live, cause: String) {
    guard record.awaitingDelivery, let store else { return }
    let taskCount = record.moved.filter {
      tasks?.isPendingTask($0.id, assignment: $0.assignment) == true
    }.count
    let isReturned = record.isReturned
    record.awaitingDelivery = false
    record.isReturned = false
    record.moved = []
    store.gatesChanged()
    pendingWrites.save(id: "drop:" + UUID().uuidString, onFailure: "Could not record a dropped redelivery.") {
      // Even before the roster appears, count the same units as an actual delivery.
      let hasInbox = try store.unreadInbox(for: record.id, forDelivery: true).contains(where: \.wake)
      let count = taskCount + (hasInbox ? 1 : 0)
      if count == 0 {
        guard !isReturned else { return }
        let owed = try store.obligations(of: record.id, hasBackgroundWork: false)
        let interrupted = try store.interruptedTasks(givenBy: record.id).filter { $0.startingMember == nil }
        guard !interrupted.isEmpty || owed.contains(where: { $0.kind != .held && !$0.isExcused }) else { return }
      }
      try store.database.transaction {
        for _ in 0..<max(1, count) { try store.event("agent.redelivery_dropped", id: record.id, actor: cause) }
      }
    }
  }

  private func failResume(surfaceID: UUID, _ failure: ResumeFailure) {
    // A hosted pane counts too, until the command reads the progress: it must not report an ended agent as live.
    guard
      let agentID = resuming.first(where: {
        $0.value.progress == .waiting(surfaceID: surfaceID) || $0.value.progress == .hosted(surfaceID: surfaceID)
      })?.key
    else { return }
    resuming[agentID]?.progress = .failed(surfaceID: surfaceID, failure)
    resumeSettled(agentID)
  }

  // MARK: - Session

  private func saveSession(_ id: String, for record: Live) {
    if (record.pendingSession?.id ?? record.sessionID) != id {
      let key = "session:" + record.id + ":" + UUID().uuidString
      record.pendingSession = PendingSession(id: id, time: now(), key: key)
    }
    writeSession(of: record)
  }

  private func writeSession(of record: Live) {
    guard let store, let pending = record.pendingSession else { return }
    pendingWrites.save(id: pending.key, onFailure: "Could not store the session of an agent.") { [weak self] in
      guard record.started else { return }
      if record.sessionID != pending.id {
        let pane = record.sessionID == nil ? nil : self?.live.first { $0.value === record }?.key
        let renewals = pane.flatMap { self?.tasks?.renewals(in: $0, for: record.id, at: pending.time) } ?? []
        try store.updateAgentSession(id: record.id, sessionID: pending.id, at: pending.time, renewals: renewals)
        record.sessionID = pending.id
        if let self, pane != nil {
          record.moved = tasks?.didRenew(renewals) ?? []
          record.awaitingDelivery = true
          record.isReturned = false
        }
      }
      guard record.pendingSession?.key == pending.key else { return }
      record.pendingSession = nil
      if let self, record.awaitingDelivery, let pane = live.first(where: { $0.value === record })?.key {
        deliverIfReady(record, at: pane)
      }
    }
  }

  private func rememberProcesses(of record: Live) {
    if !record.processes.isEmpty { lastProcesses[record.id] = record.processes }
  }

  private func removeLiveRecord(at surfaceID: UUID, cause: String = HeldMessageQueue.agentGoneCause) -> Live? {
    guard let record = live.removeValue(forKey: surfaceID) else { return nil }
    dropDelivery(record, cause: cause)
    store?.locateInbox(agentID: record.id, at: nil)
    writeSession(of: record)
    rememberProcesses(of: record)
    return record
  }

  private func retire(_ surfaceID: UUID, reason: Record.GoneReason) {
    let cause = reason == .paneClosed ? HeldMessageQueue.paneClosedCause : HeldMessageQueue.agentGoneCause
    guard let record = removeLiveRecord(at: surfaceID, cause: cause) else { return }
    saveRetirement(id: record.id, reason: reason, launch: record)
  }

  private func saveRetirement(id: String, reason: Record.GoneReason, launch: Live? = nil) {
    guard let store else { return }
    let time = now()
    pendingWrites.save(id: "gone:" + id, onFailure: "Could not mark an agent record gone.") {
      guard launch?.started != false else { return }
      try store.retireAgent(id: id, reason: reason, at: time)
    }
  }
}
