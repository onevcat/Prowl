import Foundation
import ProwlCLIShared

nonisolated enum AgentDispatchRecord: Equatable, Sendable {
  case pending(id: String, createdAt: Date)
  case interrupted(id: String, createdAt: Date, interruptedAt: Date, cause: DispatchInterruptionCause)
  case completed(
    id: String,
    outcome: DispatchCompletionOutcome,
    summary: String,
    createdAt: Date,
    completedAt: Date
  )
  case gone(id: String, createdAt: Date, goneAt: Date, reason: DispatchGoneReason)
  case abandoned(id: String, createdAt: Date, abandonedAt: Date, reason: String)

  var id: String {
    switch self {
    case .pending(let id, _), .interrupted(let id, _, _, _),
      .completed(let id, _, _, _, _),
      .gone(let id, _, _, _),
      .abandoned(let id, _, _, _):
      id
    }
  }

  var state: DispatchRecordState {
    switch self {
    case .pending: .pending
    case .interrupted: .interrupted
    case .completed: .completed
    case .gone: .gone
    case .abandoned: .abandoned
    }
  }

  var createdAt: Date {
    switch self {
    case .pending(_, let createdAt), .interrupted(_, let createdAt, _, _),
      .completed(_, _, _, let createdAt, _),
      .gone(_, let createdAt, _, _),
      .abandoned(_, let createdAt, _, _):
      createdAt
    }
  }

  var isTerminal: Bool { state != .pending && state != .interrupted }
  var endsWait: Bool { state != .pending }
}

nonisolated struct AgentDispatchBinding: Codable, Equatable, Sendable {
  let surfaceID: UUID
  let target: TabTarget
  let evidenceEpoch: UUID

  nonisolated enum Purpose: String, Codable, Sendable {
    case dispatch
    case workflowStep
  }

  struct Submission: Codable, Equatable, Sendable {
    let assignment: Int
    let outcome: DispatchCompletionOutcome
    let facts: TaskFacts
    let body: String
    var returnBody: String?
    var report: MissionReportEvidence?
    var reportIssue: MissionReportIssue?
  }

  /// The folder of the Mission, when the task is its brief.
  var briefWorktree: String? { task?.isBrief == true ? target.worktree.path : nil }

  struct Move: Codable, Equatable, Sendable {
    let fromAssignment: Int
    let submission: Int?
    let destination: String
  }

  struct Assignment: Codable, Equatable, Sendable {
    var giver: String
    let body: String
    var assignment: Int
    var assignedAt: Date?
    var giverAgentID: String?
    var notify: Bool?
    var submissions: [Submission]?
    var decision: TaskDecision?
    var gateAcceptance: TaskGateReview.Decision?
    var serves: String?
    var lastMove: Move?
    /// The Mission of this task (docs-ai 103.029).
    var mission: String?
    /// The parent of the Mission gave it to the lead. Only a `result` report submits it.
    var isBrief: Bool?
    /// The Mission that sent this assignment. The person can act in place of the giver.
    var sourceMissionID: String?

    var current: Submission? { submissions?.last.flatMap { $0.assignment == assignment ? $0 : nil } }
    var number: Int? { current == nil ? nil : submissions?.count }
    /// The submissions that the giver sent back, also with a move. A submission can also be replaced with
    /// no return, so the submission number does not give this count.
    var returns: Int { submissions?.count { $0.returnBody != nil } ?? 0 }
    /// The receiver of the notices about this task. Nil for a giver without a record.
    var giverID: String? {
      giverAgentID ?? (giver == TaskParty.person.stored ? CoordinationStore.personID : nil)
    }

    /// A brief cannot move, so only a return or a new task in its Mission ends an assignment.
    func isVoidResult(of old: Int) -> Bool {
      guard isBrief == true, old < assignment, let result = submissions?.last(where: { $0.assignment == old }) else {
        return false
      }
      return result.returnBody == nil
    }
  }

  var task: Assignment?
  var purpose: Purpose = .dispatch
  /// The agent record of the pane when the dispatch bound (docs-ai 103 A6a). Nil for a pane without a
  /// record, and for a binding from before A6a.
  var agentID: String?

  enum CodingKeys: String, CodingKey {
    case surfaceID
    case target
    case evidenceEpoch
    case task
    case purpose
    case agentID = "agent_id"
  }
}

extension AgentDispatchBinding {
  nonisolated init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    surfaceID = try values.decode(UUID.self, forKey: .surfaceID)
    target = try values.decode(TabTarget.self, forKey: .target)
    evidenceEpoch = try values.decode(UUID.self, forKey: .evidenceEpoch)
    // A3 recorded the caller, which can be the same for either purpose.
    task = try values.decodeIfPresent(Assignment.self, forKey: .task)
    purpose = try values.decodeIfPresent(Purpose.self, forKey: .purpose) ?? .dispatch
    agentID = try values.decodeIfPresent(String.self, forKey: .agentID)
  }

  /// The binding in another pane: `pane` gives the surface, the target, the evidence epoch, and the agent. The
  /// purpose and the task stay. The task keeps everything else (giver, body, submissions, return reasons,
  /// decision) and gets the next assignment, assigned at `time`, so an answer to the old assignment is refused
  /// (A4b) and evidence from before the move cannot settle the new one.
  nonisolated func moved(to pane: AgentDispatchBinding, at time: Date) -> AgentDispatchBinding {
    var task = task
    task?.assignment += 1
    task?.assignedAt = time
    return AgentDispatchBinding(
      surfaceID: pane.surfaceID, target: pane.target, evidenceEpoch: pane.evidenceEpoch,
      task: task, purpose: purpose, agentID: pane.agentID)
  }
}

nonisolated struct AgentDispatchSnapshot: Equatable, Sendable {
  let record: AgentDispatchRecord
  let binding: AgentDispatchBinding?

  var interruptionCause: DispatchInterruptionCause? {
    if case .interrupted(_, _, _, let cause) = record { return cause }
    return nil
  }
}

extension AgentDispatchSnapshot {
  func payload(using formatter: ISO8601DateFormatter) -> DispatchRecordPayload {
    switch record {
    case .interrupted(let id, let createdAt, let interruptedAt, _):
      return .interrupted(
        DispatchInterruptedRecord(
          id: id, createdAt: formatter.string(from: createdAt),
          interruptedAt: formatter.string(from: interruptedAt)))
    case .pending(let id, let createdAt):
      return .pending(DispatchPendingRecord(id: id, createdAt: formatter.string(from: createdAt)))
    case .completed(let id, let outcome, let summary, let createdAt, let completedAt):
      return .completed(
        DispatchCompletedRecord(
          id: id,
          outcome: outcome,
          summary: summary,
          createdAt: formatter.string(from: createdAt),
          completedAt: formatter.string(from: completedAt)
        ))
    case .gone(let id, let createdAt, let goneAt, let reason):
      return .gone(
        DispatchGoneRecord(
          id: id,
          createdAt: formatter.string(from: createdAt),
          goneAt: formatter.string(from: goneAt),
          reason: reason
        ))
    case .abandoned(let id, let createdAt, let abandonedAt, let reason):
      return .abandoned(
        DispatchAbandonedRecord(
          id: id,
          createdAt: formatter.string(from: createdAt),
          abandonedAt: formatter.string(from: abandonedAt),
          reason: reason
        ))
    }
  }
}

nonisolated struct AgentDispatchMutationResult: Equatable, Sendable {
  let snapshot: AgentDispatchSnapshot
  let replayed: Bool
}

nonisolated enum AgentDispatchTerminalEvidence: Equatable, Sendable {
  case turnEnded
  case sessionEnd
  case needsInput
}

nonisolated enum AgentDispatchObservation: Equatable, Sendable {
  case snapshot(AgentDispatchSnapshot)
  case changed(AgentDispatchSnapshot)
  case needsInput(AgentDispatchSnapshot)
  case incomplete(AgentDispatchSnapshot)
  case storageFailed(AgentDispatchSnapshot, DispatchGoneReason?)

  var snapshot: AgentDispatchSnapshot {
    switch self {
    case .snapshot(let value), .changed(let value), .needsInput(let value), .incomplete(let value),
      .storageFailed(let value, _):
      value
    }
  }
}

nonisolated enum AgentDispatchStoreError: Error, Equatable, Sendable {
  case storageFailed
  case parentRequired, invalidParent, inboxRequired
  case capacityExceeded
  case notFound
  case bindingMissing
  case alreadyBound
  case sourceMismatch
  case alreadyCompleted
  case alreadyTerminal
  /// The surface already holds a pending record for this purpose; a second one would let two assignments
  /// race for the same receipt.
  case surfacePending
}

typealias AgentDispatchObservationStream = AsyncStream<AgentDispatchObservation>

/// What `agents resume` did with the interrupted dispatches of an agent (docs-ai 103 A6a). A dispatch that is
/// not resumable, or that changed meanwhile, is in neither list.
nonisolated struct AgentDispatchResumption: Equatable, Sendable {
  var moved: [String] = []
  var assignments: [InboxItem.TaskVersion] = []
  /// Still not in the new pane, because the store failed.
  var failed: [String] = []
  /// False when the store could not list the dispatches, or the new pane was not found.
  var isListComplete = true

  var isComplete: Bool { failed.isEmpty && isListComplete }
}

@MainActor
final class AgentDispatchStore {
  private struct Entry {
    var snapshot: AgentDispatchSnapshot
    var prompt: String?
    var serves: String?
    var noticeRecipient: String?
    var missionTask: MissionTask?
    var activeEvidence: AgentDispatchTerminalEvidence?
    // Rebinding can precede the roster, the final retry and admission to the pane's queue.
    var awaitingResumedAssignment: Int?
    var subscribers: [UUID: AgentDispatchObservationStream.Continuation] = [:]
  }

  private enum CandidateKind {
    case incomplete
    case gone(DispatchGoneReason)
    /// The pane closed, or the launch of the bound agent ended while the pane stays (docs-ai 103 A6a).
    case lost(DispatchInterruptionCause)

    var isSignalEvidence: Bool {
      if case .lost = self { return false }
      return true
    }
  }

  enum WorkflowSettlement {
    case delivered(String)
    case abandoned(String)
  }

  private struct DeferredSettlement {
    let record: AgentDispatchRecord
    let actor: String
    let identity: CoordinationEventActor?
    var retry: Task<Void, Never>?

    var goneReason: DispatchGoneReason? {
      if case .gone(_, _, _, let reason) = record { return reason }
      return nil
    }

    var releasesPane: Bool { goneReason == nil && record.state != .interrupted }

    var closedPane: Bool {
      switch record {
      case .gone(_, _, _, .surfaceClosed), .interrupted(_, _, _, .paneClosed): true
      default: false
      }
    }
  }

  private var deferred: [String: DeferredSettlement] = [:]

  private struct Candidate {
    let token: UUID
    var kind: CandidateKind
    let task: Task<Void, Never>
    /// The launch of the bound agent ended after its session end. The candidate then rests on that fact, so
    /// the evidence of a new process in the pane does not cancel it.
    var isLaunchEnded = false

    var isSignalEvidence: Bool { kind.isSignalEvidence && !isLaunchEnded }
  }

  var offerNotice: (TaskNotice) -> Void = { _ in }
  var liveAgentID: (UUID) -> String? = { _ in nil }
  private var fallbackReasons: [String: String] = [:]
  let coordination: CoordinationStore?
  let pendingWrites = CoordinationPendingWrites()
  /// Another app process owns the store of this data folder.
  private(set) var isStoreOccupied = false
  private let capacity: Int
  private let now: @MainActor () -> Date
  private let makeID: @MainActor () -> String
  private let coalescingClock: any Clock<Duration>
  private var entries: [String: Entry] = [:]
  private var issuanceOrder: [String] = []
  private var candidates: [String: Candidate] = [:]
  var refreshEvidence: @MainActor (UUID) -> Void = { _ in }
  /// True when the agent record of this ID has a runtime that can resume and a known session (A6a).
  var canResumeAgent: @MainActor (String) -> Bool = { _ in false }

  init(
    coordination: CoordinationStore? = nil,
    capacity: Int = 256,
    now: @escaping @MainActor () -> Date = Date.init,
    makeID: @escaping @MainActor () -> String = { UUID().uuidString },
    coalescingClock: any Clock<Duration> = ContinuousClock()
  ) {
    self.coordination = coordination
    self.capacity = max(1, capacity)
    self.now = now
    self.makeID = makeID
    self.coalescingClock = coalescingClock
    coordination?.didResumeGiver = { [weak self] ids, giver in
      // Refresh cached bindings synchronously after commit, before any reader can use the old pane.
      guard let self else { return }
      for id in ids {
        guard let snapshot = entries[id]?.snapshot, var binding = snapshot.binding else { continue }
        binding.task?.giver = giver
        entries[id]?.snapshot = AgentDispatchSnapshot(record: snapshot.record, binding: binding)
      }
    }
  }

  static func live(baseDirectory: URL) -> AgentDispatchStore {
    do {
      return AgentDispatchStore(coordination: try CoordinationStore(baseDirectory: baseDirectory))
    } catch CoordinationStore.Failure.occupied {
      appLogger.warning("Another Prowl instance owns coordination. Dispatch receipts are in memory only.")
      let store = AgentDispatchStore()
      store.isStoreOccupied = true
      return store
    } catch {
      appLogger.warning("Cannot open coordination storage. Dispatch receipts are in memory only.", error: error)
    }
    return AgentDispatchStore()
  }

  private func persist(_ write: (CoordinationStore) throws -> Void) throws {
    guard let coordination else { return }
    do {
      try write(coordination)
    } catch let refusal as MissionRefusal {
      throw refusal
    } catch {
      appLogger.warning("Could not persist the dispatch transition.", error: error)
      throw AgentDispatchStoreError.storageFailed
    }
  }

  private var reserved: Set<String> = []

  private func taskID() throws -> String {
    while true {
      let id = "j" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
      guard reserved.insert(id).inserted else { continue }
      var used = false
      try persist { used = try $0.hasIssued(id) }
      if !used { return id }
    }
  }

  private func parentTask(_ requested: String?) throws -> String? {
    let actor = CoordinationStore.actor
    guard actor.hasPrefix("pane:"), let pane = UUID(uuidString: String(actor.dropFirst(5))) else {
      if requested != nil { throw AgentDispatchStoreError.invalidParent }
      return nil
    }
    let held = pendingDispatches(surfaceID: pane).filter { $0.binding?.task != nil }
    if let requested {
      guard held.contains(where: { $0.record.id == requested }) else { throw AgentDispatchStoreError.invalidParent }
      return requested
    }
    guard held.count <= 1 else { throw AgentDispatchStoreError.parentRequired }
    return held.first?.record.id
  }

  /// A task inside a Mission. Its giver is not always the caller, and the caller does not choose what it serves.
  struct MissionTask: Equatable {
    let missionID: String
    var isBrief = false
    let giver: TaskParty
    /// Nil when the giver is the person, who has no inbox.
    let giverAgentID: String?
    var serves: String?
    var sourceMissionID: String?
  }

  func issue(_ mission: MissionTask, body: String) throws -> AgentDispatchSnapshot {
    guard coordination != nil else { throw AgentDispatchStoreError.storageFailed }
    let id = try taskID()
    let snapshot = AgentDispatchSnapshot(record: .pending(id: id, createdAt: now()), binding: nil)
    entries[id] = Entry(snapshot: snapshot, prompt: body, missionTask: mission, activeEvidence: nil)
    issuanceOrder.append(id)
    return snapshot
  }

  func issue(taskBody: String? = nil, serves: String? = nil, notify: Bool = false) throws -> AgentDispatchSnapshot {
    var recipient: String?
    if notify {
      let actor = CoordinationStore.actor
      guard taskBody != nil, actor.hasPrefix("pane:"), let pane = UUID(uuidString: String(actor.dropFirst(5))),
        let owner = coordination?.inboxOwner(at: pane)
      else { throw AgentDispatchStoreError.inboxRequired }
      recipient = owner
    }
    let parent = try taskBody == nil ? nil : parentTask(serves)
    if coordination == nil && entries.count >= capacity {
      guard let terminalID = issuanceOrder.first(where: { entries[$0]?.snapshot.record.isTerminal == true }) else {
        throw AgentDispatchStoreError.capacityExceeded
      }
      remove(dispatchID: terminalID)
    }

    let dispatchID = try taskBody == nil ? makeID() : taskID()
    precondition(entries[dispatchID] == nil, "Dispatch id generator returned a duplicate id")
    let snapshot = AgentDispatchSnapshot(
      record: .pending(id: dispatchID, createdAt: now()),
      binding: nil
    )
    entries[dispatchID] = Entry(
      snapshot: snapshot, prompt: taskBody, serves: parent, noticeRecipient: recipient, activeEvidence: nil)
    issuanceOrder.append(dispatchID)
    return snapshot
  }

  func cancelIssuance(dispatchID: String) {
    guard let entry = entries[dispatchID], entry.snapshot.record.state == .pending else { return }
    remove(dispatchID: dispatchID)
    if let binding = entry.snapshot.binding {
      coordination?.cancel(id: dispatchID, body: binding.task?.body, pendingWrites: pendingWrites)
    }
  }

  func bind(dispatchID: String, binding: AgentDispatchBinding) throws {
    guard var entry = entries[dispatchID] else { throw AgentDispatchStoreError.notFound }
    let machine = CoordinationMachine(snapshot: entry.snapshot)
    var binding = binding
    if let task = entry.snapshot.binding?.task {
      binding.task = task
    } else if let mission = entry.missionTask {
      // Reminders and the wait for a decision follow only a task with notices.
      binding.task = .init(
        giver: mission.giver.stored, body: UUID().uuidString, assignment: 1, giverAgentID: mission.giverAgentID,
        notify: true, serves: mission.serves, mission: mission.missionID, isBrief: mission.isBrief ? true : nil,
        sourceMissionID: mission.sourceMissionID)
    } else if entry.prompt != nil {
      guard binding.purpose == .dispatch else { throw AgentDispatchStoreError.sourceMismatch }
      let giver = CoordinationStore.actor
      let pane = giver.hasPrefix("pane:") ? UUID(uuidString: String(giver.dropFirst(5))) : nil
      binding.task = .init(
        giver: giver, body: UUID().uuidString, assignment: 1,
        giverAgentID: entry.noticeRecipient ?? pane.flatMap(liveAgentID),
        notify: entry.noticeRecipient == nil ? nil : true,
        serves: entry.serves)
    }
    let occupied = binding.task == nil && pendingSnapshot(surfaceID: binding.surfaceID, purpose: binding.purpose) != nil
    guard case .bind(let binding) = try machine.apply(.bind(binding, occupied: occupied), at: now()) else { return }
    if let mission = binding.task?.mission { try coordination?.admitTask(in: mission) }
    // A later step can be the first use of this pane after the disk recovers.
    for (id, settlement) in deferred
    where settlement.releasesPane && settlement.retry == nil
      && entries[id]?.snapshot.binding?.surfaceID == binding.surfaceID
    {
      retrySettlement(id, remaining: 0)
    }
    try persist {
      try $0.bind(id: dispatchID, created: entry.snapshot.record.createdAt, binding: binding, prompt: entry.prompt)
    }
    if coordination != nil { entry.prompt = nil }
    entry.snapshot = AgentDispatchSnapshot(record: entry.snapshot.record, binding: binding)
    entries[dispatchID] = entry
  }

  /// The log of a Mission shows these. A lock must not stop the delivery or the read.
  func recordTaskEvent(_ kind: String, of id: String, actor: String) {
    guard let coordination else { return }
    let time = now()
    pendingWrites.save(id: kind + ":" + UUID().uuidString, onFailure: "Could not record the event of a task.") {
      [weak self] in
      guard let void = try coordination.missionTaskEvent(kind, id: id, actor: actor, at: time), let self else { return }
      adopt(void.brief)
      if let notice = void.notice { offerNotice(notice) }
    }
  }

  func snapshot(dispatchID: String) -> AgentDispatchSnapshot? {
    try? lookup(dispatchID)
  }

  /// Historical targets are immutable receipt data. Never put them back in the live pane index.
  private func lookup(_ id: String) throws -> AgentDispatchSnapshot? {
    if let entry = entries[id] { return entry.snapshot }
    do {
      return try coordination?.dispatch(id: id)
    } catch {
      appLogger.warning("Could not read a stored dispatch.", error: error)
      throw AgentDispatchStoreError.storageFailed
    }
  }

  func pendingDispatches(surfaceID: UUID) -> [AgentDispatchSnapshot] {
    issuanceOrder.compactMap { id in
      guard let item = entries[id]?.snapshot, item.record.state == .pending,
        item.binding?.surfaceID == surfaceID, item.binding?.purpose == .dispatch
      else { return nil }
      return item
    }
  }

  func ownedTask(id: String, caller: UUID) throws -> AgentDispatchSnapshot {
    guard let item = try lookup(id), let binding = item.binding,
      binding.purpose == .dispatch, binding.task != nil
    else { throw AgentDispatchStoreError.notFound }
    guard binding.surfaceID == caller else { throw AgentDispatchStoreError.sourceMismatch }
    return item
  }

  /// The task that `party` can read: it holds the task or decides about it.
  func readableTask(id: String, party: TaskParty) throws -> AgentDispatchSnapshot {
    guard let item = try lookup(id), let binding = item.binding, binding.purpose == .dispatch, let task = binding.task
    else { throw AgentDispatchStoreError.notFound }
    if party == .person, task.mission != nil, try coordination?.latestGate(id) != nil { return item }
    guard try party == .pane(binding.surfaceID) || party.decides(on: task) || isAsked(party, about: id) else {
      throw AgentDispatchStoreError.sourceMismatch
    }
    return item
  }

  /// The giver reached the return limit, and the agent of `party` got the question.
  private func isAsked(_ party: TaskParty, about id: String) throws -> Bool {
    guard let coordination, case .pane(let pane) = party else { return false }
    let agent = coordination.inboxOwner(at: pane)
    return try coordination.returnQuestions(about: id).contains { $0.receiver == agent }
  }

  /// The person answers such a question only in the app, and only the one that the app showed.
  private func isPersonAsked(about id: String, inApp subject: NeedsYouDecision.Subject?) throws -> Bool {
    let questions = try coordination?.returnQuestions(about: id).filter { $0.receiver == CoordinationStore.personID }
    let ids = questions?.map(\.id) ?? []
    switch subject {
    case .question(let question):
      guard ids.contains(question) else { throw TaskReviewFailure.stale }
      return true
    case .result: return false
    case nil:
      guard ids.isEmpty else { throw TaskReviewFailure.onlyInApp }
      return false
    }
  }

  func taskBody(id: String, party: TaskParty) throws -> String {
    try prompt(for: readableTask(id: id, party: party))
  }

  func taskBody(id: String, caller: UUID) throws -> String {
    try taskBody(id: id, party: .pane(caller))
  }

  func prompt(for item: AgentDispatchSnapshot) throws -> String {
    if let prompt = entries[item.record.id]?.prompt { return prompt }
    guard let name = item.binding?.task?.body, let coordination else { throw AgentDispatchStoreError.storageFailed }
    return try coordination.readBody(name)
  }

  func returnReason(_ snapshot: AgentDispatchSnapshot) throws -> String? {
    guard let name = snapshot.binding?.task?.submissions?.last?.returnBody else { return nil }
    if let coordination { return try coordination.readBody(name) }
    return fallbackReasons[snapshot.record.id]
  }

  struct TaskReviewResult: Sendable {
    let snapshot: AgentDispatchSnapshot
    let replayed: Bool
    let prompt: String
    let reason: String?
    /// The return limit is reached, so the party above decides. The task did not change.
    var question: QuestionReceipt?
  }

  func reviewTask(
    _ input: TaskInput, caller: UUID,
    moveTarget: (String) throws -> AgentDispatchBinding = { _ in throw TaskReviewFailure.invalidTarget },
    checkReturn: (AgentDispatchBinding) throws -> Void = { _ in throw TaskReviewFailure.holderGone }
  ) throws -> TaskReviewResult {
    try reviewTask(input, party: .pane(caller), moveTarget: moveTarget, checkReturn: checkReturn)
  }

  /// `subject` is what the person answers in the app. No command can give it. `holderPane` finds the pane where the
  /// holder of a returned task is now. `actor` is the name in the events, when it says more than the party.
  func reviewTask(
    _ input: TaskInput, party: TaskParty, sender: String? = nil, actor: String? = nil,
    inApp subject: NeedsYouDecision.Subject? = nil,
    measured: TaskFacts? = nil,
    moveTarget: (String) throws -> AgentDispatchBinding = { _ in throw TaskReviewFailure.invalidTarget },
    holderPane: (AgentDispatchBinding) -> AgentDispatchBinding = { $0 },
    checkReturn: (AgentDispatchBinding) throws -> Void = { _ in throw TaskReviewFailure.holderGone }
  ) throws -> TaskReviewResult {
    guard deferred[input.id]?.releasesPane != true else { throw AgentDispatchStoreError.storageFailed }
    let isAsked =
      try party == .person
      ? isPersonAsked(about: input.id, inApp: subject) : self.isAsked(party, about: input.id)
    guard let current = try isAsked ? lookup(input.id) : readableTask(id: input.id, party: party) else {
      throw AgentDispatchStoreError.notFound
    }
    let gate = try checkedGate(input, current: current, party: party, isAsked: isAsked)
    let previousReason = try returnReason(current)
    let decision: TaskChange?
    do {
      decision = try CoordinationMachine(snapshot: current).review(
        input, caller: party, isAsked: isAsked, previousReason: previousReason, at: now(), moveTarget: moveTarget)
    } catch TaskReviewFailure.limit {
      return try askAboutReturn(of: current, input, party: party, sender: sender)
    }
    // An evicted receipt may still have a readable summary but no readable prompt.
    // Resolve the response text before making any decision visible or queueing work.
    let prompt = try prompt(for: current)
    guard var change = decision else {
      return .init(snapshot: current, replayed: true, prompt: prompt, reason: previousReason)
    }
    if change.kind == "returned", let binding = change.snapshot.binding {
      var currentHolder = holderPane(binding)
      if binding.task?.mission != nil {
        if case .pane(let pane) = party {
          currentHolder.task?.sourceMissionID = try coordination?.missionPlace(at: pane)?.party.membership?.missionID
        } else {
          currentHolder.task?.sourceMissionID = nil
        }
      }
      change.snapshot = .init(record: change.snapshot.record, binding: currentHolder)
    }
    if change.snapshot.record.state == .pending, let binding = change.snapshot.binding {
      try checkReturn(binding)
    }
    if change.kind == "accepted", let task = current.binding?.task, task.isBrief == true, let mission = task.mission {
      let open = try coordination?.openWorkItems(of: mission) ?? []
      guard open.isEmpty else { throw MissionReportFailure.unsettled(open) }
    }
    let agentID: String? = if case .pane(let pane) = party { liveAgentID(pane) } else { nil }
    if change.kind == "accepted", let gate, gate.workflow == MissionStartInput.reviewLoop,
      let coordination, var binding = change.snapshot.binding
    {
      let actor = agentID ?? coordination.inboxOwner(for: party.stored)
      binding.task?.gateAcceptance = try coordination.acceptance(
        gate, actor: actor ?? party.stored, reason: input.reason, at: measured)
      change.snapshot = .init(record: change.snapshot.record, binding: binding)
    }
    let answer = isAsked ? ReturnAnswer(change, by: agentID, sender: sender ?? party.stored, reason: input.reason) : nil
    let result = try applyTaskChange(
      change, from: current, actor: actor ?? party.stored, agentID: agentID, prompt: prompt, answer: answer)
    return .init(
      snapshot: result.snapshot, replayed: false, prompt: prompt,
      reason: change.snapshot.record.state == .pending ? change.body?.text ?? previousReason : previousReason)
  }

  private func checkedGate(
    _ input: TaskInput, current: AgentDispatchSnapshot, party: TaskParty, isAsked: Bool
  ) throws -> GateAttempt? {
    let gate = try input.submission.flatMap { number in
      try current.binding?.task?.mission.flatMap { _ in try coordination?.latestGate(input.id, submission: number) }
    }
    if let gate, gate.isOpen {
      guard isAsked || current.binding?.task.map(party.decides(on:)) == true else {
        throw AgentDispatchStoreError.sourceMismatch
      }
      throw TaskReviewFailure.gateOpen(gate)
    }
    guard input.attempt == gate?.attempt else { throw TaskReviewFailure.stale }
    return gate
  }

  /// The third return goes to the party above the giver, as a question does.
  private func askAboutReturn(
    of current: AgentDispatchSnapshot, _ input: TaskInput, party: TaskParty, sender: String?
  ) throws -> TaskReviewResult {
    guard case .pane(let pane) = party, current.binding?.task?.mission != nil, let coordination,
      let giver = coordination.inboxOwner(at: pane)
    else { throw TaskReviewFailure.limit }
    let asked = try coordination.returnQuestions(about: input.id).first { $0.asker == giver }?.receipt
    let question =
      try asked
      ?? coordination.askAboutReturn(
        of: current, by: giver, sender: sender ?? party.stored, reason: input.reason)
    return .init(
      snapshot: current, replayed: asked != nil, prompt: try prompt(for: current), reason: try returnReason(current),
      question: question)
  }

  private func applyTaskChange(
    _ change: TaskChange, from current: AgentDispatchSnapshot, actor: String, agentID: String?,
    sender: String? = nil, prompt: String? = nil, answer: ReturnAnswer? = nil
  ) throws
    -> AgentDispatchMutationResult
  {
    let id = current.record.id
    // The binding names the recipient. Another agent or a shell may now be using the caller's pane.
    let gate = try coordination?.gateForSubmission(change)
    let notice =
      gate == nil
      ? current.binding.flatMap {
        change.notice(previous: $0, sender: sender ?? actor, senderAgentID: agentID)
      } : nil
    try persist {
      try $0.applyTaskChange(
        change, from: current.record.state, actor: actor, agentID: agentID, notice: notice, answer: answer, gate: gate)
    }
    if coordination == nil, change.snapshot.record.state == .pending, let body = change.body {
      fallbackReasons[id] = body.text
    }
    adopt(change.snapshot, prompt: prompt)
    if let notice, coordination != nil { offerNotice(notice) }
    if gate != nil { coordination?.gatesChanged() }
    return .init(snapshot: change.snapshot, replayed: false)
  }

  /// Closes the Missions in the store and shows the end of their tasks.
  @discardableResult
  func closeMissions(_ ids: [String], by closer: MissionParent, actor: String) throws -> [ReleasedMerge] {
    var closure = MissionClosure()
    try persist { closure = try $0.closeMissions(ids, by: closer, actor: actor) }
    for snapshot in closure.cancelled { adopt(snapshot) }
    closure.notices.forEach(offerNotice)
    return closure.blockedMerges
  }

  @discardableResult
  func closeIdleMission(_ id: String, activity: UUID, cause: MissionAutomaticClose) throws -> [ReleasedMerge] {
    guard let coordination else { throw AgentDispatchStoreError.storageFailed }
    let closure = try coordination.closeMissions([id], actor: "app", automatic: (activity, cause))
    if let merged = closure.merged { adopt(merged) }
    closure.notices.forEach(offerNotice)
    return closure.blockedMerges
  }

  /// The person gives a Mission whose parent is gone to a different agent.
  func adoptMission(_ id: String, by agentID: String, actor: String) throws {
    var adoption: MissionAdoption?
    try persist { adoption = try $0.adoptMission(id, by: agentID, actor: actor) }
    guard let adoption else { return }
    // The tasks have no new state, so nobody waits for this change.
    for task in adoption.tasks where entries[task.record.id] != nil { entries[task.record.id]?.snapshot = task }
    offerNotice(adoption.notice)
  }

  /// Shows a task change that the store saved.
  private func adopt(_ snapshot: AgentDispatchSnapshot, prompt: String? = nil) {
    let id = snapshot.record.id
    // A move can reactivate a detached receipt, including one evicted by a later answer.
    if snapshot.record.state == .pending {
      if entries[id] == nil { entries[id] = Entry(snapshot: snapshot, prompt: prompt) }
      if !issuanceOrder.contains(id) { issuanceOrder.append(id) }
    }
    guard var entry = entries[id] else { return }
    cancelCandidate(dispatchID: id)
    entry.activeEvidence = nil
    entry.snapshot = snapshot
    entries[id] = entry
    if snapshot.record.isTerminal {
      publishTerminal(snapshot, dispatchID: id)
    } else {
      publish(.changed(snapshot), dispatchID: id)
    }
  }

  func canMeasureFacts(for id: String) -> Bool {
    // An answer already inside the close grace period must win without waiting for Git.
    candidates[id] == nil && deferred[id] == nil
  }

  struct TaskSubmitter {
    let pane: UUID
    let agentID: String?
    let label: String?
  }

  func submitter(in pane: UUID, label: String? = nil) -> TaskSubmitter {
    TaskSubmitter(pane: pane, agentID: liveAgentID(pane) ?? coordination?.inboxOwner(at: pane), label: label)
  }

  func answerTask(
    id: String, caller: UUID, assignment: Int, outcome: DispatchCompletionOutcome, summary: String,
    facts: TaskFacts = .init()
  )
    throws -> AgentDispatchMutationResult
  {
    try answerTask(
      id: id, submitter: submitter(in: caller), assignment: assignment, outcome: outcome, summary: summary, facts: facts
    )
  }

  func answerTask(
    id: String, submitter: TaskSubmitter, assignment: Int, outcome: DispatchCompletionOutcome, summary: String,
    facts: TaskFacts = .init(), isReport: Bool = false, isForced: Bool = false,
    checkout: TaskFactReader.Reading? = nil, humanInput: UUID? = nil
  ) throws -> AgentDispatchMutationResult {
    let caller = submitter.pane
    guard deferred[id]?.releasesPane != true else { throw AgentDispatchStoreError.storageFailed }
    let item = try ownedTask(id: id, caller: caller)
    guard (item.binding?.task?.isBrief == true) == isReport else { throw TaskReviewFailure.brief }
    let effect = try CoordinationMachine(snapshot: item).apply(.answer(caller, assignment, outcome, summary), at: now())
    guard case .settle(let record) = effect, var binding = item.binding, var task = binding.task else {
      return .init(snapshot: item, replayed: true)
    }
    var facts = facts
    if let mission = task.mission, let coordination {
      if isReport {
        let open = try coordination.openWorkItems(of: mission)
        guard open.isEmpty || isForced else { throw MissionReportFailure.openWork(open) }
        if !open.isEmpty { facts.openWork = open }
      }
      // A fact that cannot be read does not stop a submission.
      facts.working = try? coordination.workingMembers(of: mission, except: item.binding?.agentID)
    }
    let name = UUID().uuidString
    var submission = AgentDispatchBinding.Submission(assignment: assignment, outcome: outcome, facts: facts, body: name)
    if isReport, let checkout, let humanInput {
      try? coordination?.captureReportEvidence(
        for: id, task: task, submission: &submission,
        checkout: checkout, humanInput: humanInput)
    }
    task.submissions = (task.submissions ?? []) + [submission]
    binding.task = task
    let change = TaskChange(snapshot: .init(record: record, binding: binding), kind: "completed", body: (name, summary))
    let result = try applyTaskChange(
      change, from: item, actor: TaskParty.pane(caller).stored, agentID: submitter.agentID, sender: submitter.label)
    if let report = submission.report { coordination?.reportSubmitted(report.mission) }
    return result
  }

  /// A step and an ordinary dispatch can share a pane, never a receipt.
  func pendingSnapshot(
    surfaceID: UUID, purpose: AgentDispatchBinding.Purpose = .dispatch
  ) -> AgentDispatchSnapshot? {
    guard
      let id = issuanceOrder.first(where: { id in
        guard let snapshot = entries[id]?.snapshot, let binding = snapshot.binding else { return false }
        return snapshot.record.state == .pending && binding.surfaceID == surfaceID && binding.purpose == purpose
      })
    else { return nil }
    return entries[id]?.snapshot
  }

  /// Completes the caller pane's current pending record. Without one, the pane's most
  /// recently issued record answers instead so an identical retry replays its receipt and
  /// a conflicting one is rejected exactly as an id-addressed completion would be.
  func complete(
    surfaceID: UUID,
    outcome: DispatchCompletionOutcome,
    summary: String
  ) throws -> AgentDispatchMutationResult {
    let pending = pendingDispatches(surfaceID: surfaceID)
    guard pending.count <= 1 else { throw AgentDispatchStoreError.sourceMismatch }
    guard let dispatchID = pending.first?.record.id ?? latestDispatchID(surfaceID: surfaceID)
    else { throw AgentDispatchStoreError.notFound }
    return try complete(dispatchID: dispatchID, outcome: outcome, summary: summary, callerSurfaceID: surfaceID)
  }

  private func latestDispatchID(surfaceID: UUID) -> String? {
    issuanceOrder.last {
      guard let binding = entries[$0]?.snapshot.binding else { return false }
      return binding.surfaceID == surfaceID && binding.purpose == .dispatch
    }
  }

  func complete(
    dispatchID: String,
    outcome: DispatchCompletionOutcome,
    summary: String,
    callerSurfaceID: UUID
  ) throws -> AgentDispatchMutationResult {
    guard deferred[dispatchID]?.releasesPane != true else { throw AgentDispatchStoreError.storageFailed }
    guard let current = entries[dispatchID]?.snapshot else { throw AgentDispatchStoreError.notFound }
    guard current.binding?.purpose != .workflowStep else { throw AgentDispatchStoreError.sourceMismatch }
    return try settle(
      current, event: .complete(callerSurfaceID, outcome, summary),
      actor: "pane:" + callerSurfaceID.uuidString)
  }

  func abandon(dispatchID: String, reason: String) throws -> AgentDispatchMutationResult {
    guard deferred[dispatchID]?.releasesPane != true else { throw AgentDispatchStoreError.storageFailed }
    guard let current = try lookup(dispatchID) else { throw AgentDispatchStoreError.notFound }
    if current.record.state == .pending, current.binding?.purpose == .workflowStep {
      throw AgentDispatchStoreError.sourceMismatch
    }
    return try settle(current, event: .abandon(reason), actor: CoordinationStore.actor)
  }

  private func settle(
    _ current: AgentDispatchSnapshot, event: CoordinationMachine.Event, actor: String
  ) throws -> AgentDispatchMutationResult {
    let effect = try CoordinationMachine(snapshot: current).apply(event, at: now())
    switch effect {
    case .bind, .rebind:
      preconditionFailure("Binding is handled before delivery")
    case .replay:
      return AgentDispatchMutationResult(snapshot: current, replayed: true)
    case .settle(let record):
      try persist { try $0.settle(record, actor: actor) }
      let snapshot = AgentDispatchSnapshot(record: record, binding: current.binding)
      if var entry = entries[record.id] {
        cancelCandidate(dispatchID: record.id)
        entry.activeEvidence = nil
        entry.snapshot = snapshot
        entries[record.id] = entry
        publishTerminal(snapshot, dispatchID: record.id)
      }
      return AgentDispatchMutationResult(snapshot: snapshot, replayed: false)
    }
  }

  func observe(dispatchID: String) throws -> AgentDispatchObservationStream {
    if let settlement = deferred[dispatchID], settlement.retry == nil {
      retrySettlement(dispatchID, remaining: 0)
      if deferred[dispatchID] != nil { throw AgentDispatchStoreError.storageFailed }
    }
    refreshEvidence(dispatchID: dispatchID)
    guard let initial = try lookup(dispatchID) else { throw AgentDispatchStoreError.notFound }
    if initial.record.endsWait {
      return AgentDispatchObservationStream { continuation in
        continuation.yield(.snapshot(initial))
        continuation.finish()
      }
    }

    guard var entry = entries[dispatchID] else { throw AgentDispatchStoreError.notFound }
    let subscriberID = UUID()
    var captured: AgentDispatchObservationStream.Continuation?
    let stream = AgentDispatchObservationStream { captured = $0 }
    guard let continuation = captured else { return stream }
    continuation.onTermination = { @Sendable [weak self] _ in
      Task { @MainActor [weak self] in
        self?.removeSubscriber(subscriberID, dispatchID: dispatchID)
      }
    }
    entry.subscribers[subscriberID] = continuation
    entries[dispatchID] = entry
    switch entry.activeEvidence {
    case .needsInput:
      continuation.yield(.needsInput(initial))
    case .turnEnded:
      continuation.yield(.incomplete(initial))
    case .sessionEnd, nil:
      continuation.yield(.snapshot(initial))
    }
    return stream
  }

  func subscriberCount(dispatchID: String) -> Int {
    entries[dispatchID]?.subscribers.count ?? 0
  }

  /// Stream buffers can outlive the evidence that enqueued their events. Re-read
  /// the authoritative level so invalidation or a receipt wins before wait exits.
  func revalidate(_ event: AgentDispatchObservation) -> AgentDispatchObservation {
    let dispatchID = event.snapshot.record.id
    if event.snapshot.record.isTerminal, event.snapshot.binding?.task != nil {
      return event
    }
    refreshEvidence(dispatchID: dispatchID)
    guard let entry = entries[dispatchID] else {
      return .changed(snapshot(dispatchID: dispatchID) ?? event.snapshot)
    }
    if entry.snapshot.record.isTerminal { return .snapshot(entry.snapshot) }
    if let settlement = deferred[dispatchID] {
      return settlement.retry == nil ? .storageFailed(entry.snapshot, settlement.goneReason) : .snapshot(entry.snapshot)
    }
    switch entry.activeEvidence {
    case .needsInput: return .needsInput(entry.snapshot)
    case .turnEnded: return .incomplete(entry.snapshot)
    case .sessionEnd, nil: return .snapshot(entry.snapshot)
    }
  }

  func invalidateEvidence(surfaceID: UUID, evidenceEpoch: UUID) {
    let dispatchIDs = entries.compactMap { dispatchID, entry in
      entry.snapshot.record.state == .pending
        && entry.snapshot.binding?.surfaceID == surfaceID
        && entry.snapshot.binding?.evidenceEpoch == evidenceEpoch
        ? dispatchID : nil
    }
    for dispatchID in dispatchIDs {
      if candidates[dispatchID]?.isSignalEvidence == true { cancelCandidate(dispatchID: dispatchID) }
      entries[dispatchID]?.activeEvidence = nil
    }
  }

  private func refreshEvidence(dispatchID: String) {
    guard deferred[dispatchID] == nil, let snapshot = entries[dispatchID]?.snapshot,
      snapshot.record.state == .pending, let binding = snapshot.binding
    else { return }
    refreshEvidence(binding.surfaceID)
  }

  func noteTerminalEvidence(dispatchID: String, evidence: AgentDispatchTerminalEvidence) {
    guard deferred[dispatchID] == nil, entries[dispatchID]?.snapshot.record.state == .pending else { return }
    switch evidence {
    case .needsInput:
      cancelIncompleteCandidate(dispatchID: dispatchID)
      entries[dispatchID]?.activeEvidence = .needsInput
      if let snapshot = entries[dispatchID]?.snapshot {
        publish(.needsInput(snapshot), dispatchID: dispatchID)
      }
    case .turnEnded:
      scheduleCandidate(dispatchID: dispatchID, kind: .incomplete)
    case .sessionEnd:
      entries[dispatchID]?.activeEvidence = nil
      scheduleCandidate(dispatchID: dispatchID, kind: .gone(.sessionEnd))
    }
  }

  func noteActivity(surfaceID: UUID, evidenceEpoch: UUID) {
    let dispatchIDs = entries.compactMap { dispatchID, entry in
      entry.snapshot.record.state == .pending
        && entry.snapshot.binding?.surfaceID == surfaceID
        && entry.snapshot.binding?.evidenceEpoch == evidenceEpoch
        ? dispatchID : nil
    }
    for dispatchID in dispatchIDs {
      cancelIncompleteCandidate(dispatchID: dispatchID)
      entries[dispatchID]?.activeEvidence = nil
    }
  }

  func noteTerminalEvidence(
    surfaceID: UUID,
    evidenceEpoch: UUID,
    evidence: AgentDispatchTerminalEvidence,
    observedAt: Date? = nil
  ) {
    let dispatchIDs = entries.compactMap { dispatchID, entry in
      entry.snapshot.record.state == .pending
        && entry.snapshot.binding?.surfaceID == surfaceID
        && entry.snapshot.binding?.evidenceEpoch == evidenceEpoch
        // A replayed hook can predate the dispatch; it cannot settle work issued after it.
        && observedAt.map { $0 >= (entry.snapshot.binding?.task?.assignedAt ?? entry.snapshot.record.createdAt) }
          ?? true
        ? dispatchID : nil
    }
    for dispatchID in dispatchIDs {
      noteTerminalEvidence(dispatchID: dispatchID, evidence: evidence)
    }
  }

  // Only live bindings can own a queued pointer. Never load a historical receipt here.
  func isPendingTask(_ id: String, assignment: Int? = nil) -> Bool {
    guard let snapshot = entries[id]?.snapshot, snapshot.binding?.task != nil else { return false }
    if let assignment, snapshot.binding?.task?.assignment != assignment { return false }
    return snapshot.record.state == .pending && deferred[id] == nil
  }

  func awaitsResumedPointer(_ id: String, assignment: Int) -> Bool {
    entries[id]?.awaitingResumedAssignment == assignment
  }

  func submittedResumedPointer(_ id: String, assignment: Int) {
    guard awaitsResumedPointer(id, assignment: assignment) else { return }
    entries[id]?.awaitingResumedAssignment = nil
  }

  func dropPointer(id: String, cause: String) {
    guard isPendingTask(id), let snapshot = entries[id]?.snapshot else { return }
    if cause == HeldMessageQueue.unconfirmedCause {
      settleAutomatically(
        snapshot, event: .abandon("Task pointer submission was not confirmed. Check the pane before retrying."),
        actor: cause)
      return
    }
    // Losing the pane drops the queued line, not the work of a Mission member. Allow the same
    // completion window as for an assignment that reached the pane before it closed.
    if snapshot.binding?.task?.mission != nil,
      cause == HeldMessageQueue.paneClosedCause || cause == HeldMessageQueue.agentGoneCause
    {
      scheduleCandidate(
        dispatchID: id, kind: .lost(cause == HeldMessageQueue.paneClosedCause ? .paneClosed : .agentGone))
      return
    }
    let reason: DispatchGoneReason = cause == HeldMessageQueue.paneClosedCause ? .surfaceClosed : .sessionEnd
    settleAutomatically(snapshot, event: .gone(reason), actor: cause)
  }

  func surfaceClosed(surfaceID: UUID) {
    for id in issuanceOrder where deferred[id] == nil && entries[id]?.snapshot.binding?.surfaceID == surfaceID {
      if entries[id]?.snapshot.record.state == .pending {
        scheduleCandidate(dispatchID: id, kind: .lost(.paneClosed))
      } else if coordination != nil {
        remove(dispatchID: id)
      }
    }
  }

  /// An undo brought the pane back before the loss of its tasks settled. The agent did not stop, so each task keeps
  /// its assignment and only follows the new evidence of the pane. A workflow already knows about the loss.
  /// Returns the assignments of an earlier undo or resume whose line the agent did not get before the close.
  func surfaceRestored(_ pane: AgentDispatchBinding) -> [InboxItem.TaskVersion] {
    var undelivered: [InboxItem.TaskVersion] = []
    for id in issuanceOrder where deferred[id] == nil {
      guard let snapshot = entries[id]?.snapshot, snapshot.record.state == .pending, let binding = snapshot.binding,
        binding.purpose == .dispatch, binding.surfaceID == pane.surfaceID, binding.agentID == pane.agentID
      else { continue }
      cancelCandidate(dispatchID: id)
      entries[id]?.snapshot = AgentDispatchSnapshot(
        record: snapshot.record,
        binding: AgentDispatchBinding(
          surfaceID: pane.surfaceID, target: pane.target, evidenceEpoch: pane.evidenceEpoch, task: binding.task,
          purpose: binding.purpose, agentID: binding.agentID))
      if let task = binding.task, awaitsResumedPointer(id, assignment: task.assignment) {
        undelivered.append(.init(id: id, assignment: task.assignment, submission: nil))
      }
    }
    return undelivered
  }

  /// The launch of the agent `agentID` ended and its pane stays (A6a). Only the dispatches that this agent got
  /// settle, after the same completion window as a close; a later agent in the pane keeps its own.
  func agentEnded(agentID: String) {
    for id in issuanceOrder where deferred[id] == nil {
      guard let snapshot = entries[id]?.snapshot, snapshot.record.state == .pending,
        snapshot.binding?.agentID == agentID
      else { continue }
      scheduleCandidate(dispatchID: id, kind: .lost(.agentGone))
    }
  }

  private func scheduleCandidate(dispatchID: String, kind: CandidateKind) {
    if var existing = candidates[dispatchID] {
      switch (existing.kind, kind) {
      case (_, .lost(.paneClosed)), (.incomplete, .gone), (.incomplete, .lost):
        existing.kind = kind
        candidates[dispatchID] = existing
      case (.gone, .lost(.agentGone)):
        existing.isLaunchEnded = true
        candidates[dispatchID] = existing
      default:
        break
      }
      return
    }

    let token = UUID()
    let clock = coalescingClock
    let task = Task { @MainActor [weak self] in
      do {
        try await clock.sleep(for: .milliseconds(300))
      } catch {
        return
      }
      self?.commitCandidate(dispatchID: dispatchID, token: token)
    }
    candidates[dispatchID] = Candidate(token: token, kind: kind, task: task)
  }

  private func commitCandidate(dispatchID: String, token: UUID) {
    if candidates[dispatchID]?.isSignalEvidence == true {
      refreshEvidence(dispatchID: dispatchID)
    }
    guard let candidate = candidates[dispatchID], candidate.token == token else { return }
    candidates.removeValue(forKey: dispatchID)
    guard var entry = entries[dispatchID] else { return }
    guard entry.snapshot.record.state == .pending else { return }

    switch candidate.kind {
    case .incomplete:
      entry.activeEvidence = .turnEnded
      entries[dispatchID] = entry
      publish(.incomplete(entry.snapshot), dispatchID: dispatchID)
    case .gone(.sessionEnd) where isResumable(entry.snapshot):
      // A matching session end is an exit of the agent too: a resumable one is interrupted (A6a).
      settleAutomatically(
        entry.snapshot, event: .interrupt(.agentGone), actor: DispatchInterruptionCause.agentGone.rawValue)
    case .gone(let reason):
      settleAutomatically(entry.snapshot, event: .gone(reason), actor: "app." + reason.rawValue)
    case .lost(let cause):
      settleLost(entry.snapshot, cause: cause)
    }
  }

  /// A3 settles a lost dispatch `gone`. A6a interrupts a plain dispatch whose agent can resume, so that
  /// `agents resume` can make it pending again. A workflow step is never resumed.
  private func settleLost(_ snapshot: AgentDispatchSnapshot, cause: DispatchInterruptionCause) {
    if isResumable(snapshot) {
      settleAutomatically(snapshot, event: .interrupt(cause), actor: cause.rawValue)
    } else if cause == .paneClosed {
      settleAutomatically(
        snapshot, event: .gone(.surfaceClosed), actor: "app." + DispatchGoneReason.surfaceClosed.rawValue)
    } else {
      // As for the dropped pointer of an agent that is gone (A4b).
      settleAutomatically(snapshot, event: .gone(.sessionEnd), actor: cause.rawValue)
    }
  }

  private func isResumable(_ snapshot: AgentDispatchSnapshot) -> Bool {
    guard snapshot.binding?.purpose == .dispatch, let agentID = snapshot.binding?.agentID else { return false }
    return canResumeAgent(agentID)
  }

  /// A fresh conversation in the same process invalidates answers from the old assignment.
  /// A settlement that already won the race owns its version until its write finishes.
  func renewals(in pane: UUID, for agent: String, at time: Date) -> [AgentDispatchSnapshot] {
    pendingDispatches(surfaceID: pane).compactMap { snapshot in
      guard deferred[snapshot.record.id] == nil, let binding = snapshot.binding,
        binding.agentID == agent, binding.task != nil
      else { return nil }
      return AgentDispatchSnapshot(record: snapshot.record, binding: binding.moved(to: binding, at: time))
    }
  }

  /// Publish only after the session and all its assignments committed together.
  func didRenew(_ renewals: [AgentDispatchSnapshot]) -> [InboxItem.TaskVersion] {
    renewals.compactMap { snapshot in
      let id = snapshot.record.id
      guard let task = snapshot.binding?.task else { return nil }
      cancelCandidate(dispatchID: id)
      entries[id]?.snapshot = snapshot
      entries[id]?.activeEvidence = nil
      entries[id]?.awaitingResumedAssignment = task.assignment
      return .init(id: id, assignment: task.assignment, submission: nil)
    }
  }

  /// Moves a dispatch to another pane in one write (A6a resume). The machine checks
  /// `event` against the current snapshot, so a dispatch that changed meanwhile stays as it is.
  @discardableResult
  func rebind(dispatchID: String, _ event: CoordinationMachine.Event, actor: String) throws -> AgentDispatchSnapshot {
    guard deferred[dispatchID] == nil else { throw AgentDispatchStoreError.storageFailed }
    guard let current = try lookup(dispatchID) else { throw AgentDispatchStoreError.notFound }
    let time = now()
    guard
      case .rebind(let record, let binding, let kind) = try CoordinationMachine(snapshot: current).apply(
        event, at: time)
    else { throw AgentDispatchStoreError.sourceMismatch }
    try persist {
      try $0.rebind(id: dispatchID, from: current.record.state, to: binding, kind: kind, actor: actor, at: time)
    }
    let snapshot = AgentDispatchSnapshot(record: record, binding: binding)
    cancelCandidate(dispatchID: dispatchID)
    var entry = entries[dispatchID] ?? Entry(snapshot: snapshot, prompt: nil, activeEvidence: nil)
    entry.snapshot = snapshot
    entry.activeEvidence = nil
    entry.awaitingResumedAssignment = binding.task?.assignment
    entries[dispatchID] = entry
    if !issuanceOrder.contains(dispatchID) { issuanceOrder.append(dispatchID) }
    return snapshot
  }

  /// `agents resume` started the agent `pane.agentID` again in `pane` (A6a). Each plain dispatch that is still
  /// interrupted and still names that agent becomes pending there, oldest first. After an undo (`isSamePane`) it is
  /// the pane that lost them.
  @discardableResult
  func resumeDispatches(
    to pane: AgentDispatchBinding, isSamePane: Bool = false, actor: String
  ) -> AgentDispatchResumption {
    var result = AgentDispatchResumption()
    guard let agentID = pane.agentID else { return result }
    var ids: [String] = []
    do {
      ids = try coordination?.interruptedDispatches(agentID: agentID) ?? []
    } catch {
      appLogger.warning("Could not read the interrupted dispatches of a resumed agent.", error: error)
      result.isListComplete = false
    }
    for id in issuanceOrder where !ids.contains(id) {
      guard let snapshot = entries[id]?.snapshot, snapshot.binding?.agentID == agentID else { continue }
      let canLose = isSamePane || snapshot.binding?.surfaceID != pane.surfaceID
      if snapshot.record.state == .interrupted {
        ids.append(id)
      } else if canLose, deferred[id]?.record.state == .interrupted {
        // The store did not take the interruption. Try once more: only a stored one can move.
        if isSamePane || deferred[id]?.retry == nil { retrySettlement(id, remaining: 0) }
        if deferred[id] == nil { ids.append(id) } else { result.failed.append(id) }
      }
    }
    for id in ids {
      do {
        let snapshot = try rebind(dispatchID: id, .resume(pane), actor: actor)
        result.moved.append(id)
        if let task = snapshot.binding?.task {
          result.assignments.append(.init(id: id, assignment: task.assignment, submission: nil))
        }
      } catch AgentDispatchStoreError.sourceMismatch, AgentDispatchStoreError.alreadyTerminal {
        // A workflow step, or a dispatch that changed since the query.
      } catch {
        appLogger.warning("Could not resume an interrupted dispatch.", error: error)
        result.failed.append(id)
      }
    }
    return result
  }

  /// True while a lost dispatch that the agent held or gave is not settled yet: its completion window is open, or the
  /// store tries again. The digest of a giver that comes back has only the settled ones. False after the
  /// last try, so a failing store does not hold a resume.
  func isSettlingLoss(agentID: String) -> Bool {
    entries.contains { id, entry in
      guard entry.snapshot.record.state == .pending, let binding = entry.snapshot.binding,
        binding.agentID == agentID || binding.task?.giverAgentID == agentID
      else { return false }
      if deferred[id]?.retry != nil { return true }
      switch candidates[id]?.kind {
      case .gone, .lost: return true
      case .incomplete, nil: return false
      }
    }
  }

  /// The run machine already accepted delivery or cancellation. It will not repeat this effect.
  func settleWorkflow(dispatchID: String, result: WorkflowSettlement) {
    guard let snapshot = entries[dispatchID]?.snapshot, let binding = snapshot.binding,
      snapshot.record.state == .pending, deferred[dispatchID]?.releasesPane != true
    else { return }
    switch result {
    case .delivered(let summary):
      settleAutomatically(
        snapshot, event: .complete(binding.surfaceID, .succeeded, summary),
        actor: "pane:" + binding.surfaceID.uuidString)
    case .abandoned(let reason):
      settleAutomatically(snapshot, event: .abandon(reason), actor: CoordinationStore.actor)
    }
  }

  private func settleAutomatically(
    _ snapshot: AgentDispatchSnapshot, event: CoordinationMachine.Event, actor: String
  ) {
    guard case .settle(let record) = try? CoordinationMachine(snapshot: snapshot).apply(event, at: now()) else {
      return
    }
    cancelCandidate(dispatchID: record.id)
    deferred[record.id] = DeferredSettlement(
      record: record, actor: actor, identity: coordination?.eventIdentity(actor))
    retrySettlement(record.id, remaining: 2)
  }

  private func retrySettlement(_ id: String, remaining: Int) {
    guard var settlement = deferred[id], var entry = entries[id], entry.snapshot.record.state == .pending else {
      return
    }
    do {
      try CoordinationStore.$eventActor.withValue(settlement.identity) {
        try persist { try $0.settle(settlement.record, actor: settlement.actor) }
      }
    } catch {
      // Keep the uncommitted result private. A delivered workflow step no longer owns its pane.
      if settlement.releasesPane { issuanceOrder.removeAll { $0 == id } }
      entry.activeEvidence = nil
      entries[id] = entry
      if remaining > 0 {
        let clock = coalescingClock
        settlement.retry = Task { @MainActor [weak self] in
          do { try await clock.sleep(for: .milliseconds(300)) } catch { return }
          self?.retrySettlement(id, remaining: remaining - 1)
        }
      } else {
        settlement.retry = nil
        publish(.storageFailed(entry.snapshot, settlement.goneReason), dispatchID: id)
      }
      deferred[id] = settlement
      return
    }
    entry.snapshot = AgentDispatchSnapshot(record: settlement.record, binding: entry.snapshot.binding)
    entry.activeEvidence = nil
    entries[id] = entry
    publishTerminal(entry.snapshot, dispatchID: id)
    if coordination != nil, settlement.closedPane {
      remove(dispatchID: id)
    }
  }

  private func publish(_ event: AgentDispatchObservation, dispatchID: String) {
    guard let subscribers = entries[dispatchID]?.subscribers else { return }
    for continuation in subscribers.values {
      continuation.yield(event)
    }
  }

  private func publishTerminal(_ snapshot: AgentDispatchSnapshot, dispatchID: String) {
    guard var entry = entries[dispatchID] else { return }
    // Only the latest receipt per purpose on a live pane is needed for id-less retries.
    let detached = !issuanceOrder.contains(dispatchID)
    if coordination != nil, !detached, let surfaceID = snapshot.binding?.surfaceID {
      let older = issuanceOrder.filter {
        $0 != dispatchID && entries[$0]?.snapshot.binding?.surfaceID == surfaceID
          && entries[$0]?.snapshot.binding?.purpose == snapshot.binding?.purpose
          && entries[$0]?.snapshot.record.isTerminal == true
      }
      for id in older { remove(dispatchID: id) }
    }
    deferred.removeValue(forKey: dispatchID)?.retry?.cancel()
    let subscribers = entry.subscribers.values
    entry.subscribers.removeAll()
    entries[dispatchID] = entry
    for continuation in subscribers {
      continuation.yield(.changed(snapshot))
      continuation.finish()
    }
    if detached { remove(dispatchID: dispatchID) }
  }

  private func cancelCandidate(dispatchID: String) {
    candidates.removeValue(forKey: dispatchID)?.task.cancel()
    deferred.removeValue(forKey: dispatchID)?.retry?.cancel()
  }

  private func cancelIncompleteCandidate(dispatchID: String) {
    guard let candidate = candidates[dispatchID], case .incomplete = candidate.kind else { return }
    candidates.removeValue(forKey: dispatchID)?.task.cancel()
  }

  private func removeSubscriber(_ subscriberID: UUID, dispatchID: String) {
    guard var entry = entries[dispatchID] else { return }
    entry.subscribers.removeValue(forKey: subscriberID)
    entries[dispatchID] = entry
  }

  private func remove(dispatchID: String) {
    fallbackReasons.removeValue(forKey: dispatchID)
    cancelCandidate(dispatchID: dispatchID)
    if let entry = entries.removeValue(forKey: dispatchID) {
      for continuation in entry.subscribers.values {
        continuation.finish()
      }
    }
    issuanceOrder.removeAll { $0 == dispatchID }
  }
}
