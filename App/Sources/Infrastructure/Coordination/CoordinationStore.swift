import Foundation
import ProwlCLIShared

/// An agent that Prowl started from a Profile (docs-ai 103 A6a). The record outlives its pane
/// and the app; a `gone` record is final.
nonisolated struct AgentRecord: Equatable {
  enum State: String {
    case live
    case gone
  }

  /// Why a record is gone: the row's `detail`.
  enum GoneReason: String {
    case paneClosed = "pane-closed"
    case agentExit = "agent-exit"
    case restart

    /// The actor of the `agent.gone` event, as for the drops of held messages (A2).
    var actor: String {
      switch self {
      case .paneClosed: "app.pane-closed"
      case .agentExit: "app.agent-gone"
      case .restart: "app.restart"
      }
    }
  }

  struct Worktree: Codable, Equatable {
    let id: String
    let path: String
    /// The root of the worktree's repository.
    let root: String
    let branch: String
  }

  let id: String
  let created: Date
  var changed: Date
  var state: State
  /// Nil while the record is live.
  var goneReason: GoneReason?
  let profileID: String
  let runtime: String
  /// The native session ID, saved only when Prowl knows it with `exact` confidence.
  var sessionID: String?
  let worktree: Worktree
  /// The UUID of the pane where the agent ran last.
  let lastPane: String
}

/// The JSON `body` of an `agents` row.
nonisolated private struct AgentRecordBody: Codable {
  let profileID: String
  let runtime: String
  let sessionID: String?
  let worktree: AgentRecord.Worktree
  let lastPane: String

  enum CodingKeys: String, CodingKey {
    case profileID = "profile_id"
    case runtime
    case sessionID = "session_id"
    case worktree
    case lastPane = "last_pane"
  }
}

/// The store is not observable, and a resumed agent gets its new pane some time after that pane opens.
@MainActor
@Observable
private final class AgentPaneChanges {
  var count = 0
}

/// The data folder, not the socket, identifies the owner. Only the owner performs recovery.
@MainActor
final class CoordinationStore {
  nonisolated enum Failure: Error, Equatable {
    case occupied
    case database
    case invalidRecord
  }

  struct HeldMessage: Equatable {
    let id: String
    /// The sender as the delivered line names it.
    let sender: String
    /// The pane UUID.
    let target: String
    let text: String
    var isTask = false
    var assignment: Int = 1
    /// Inbox entries carry a pointer only. Their bodies and delivery states live in inbox_items.
    var recipient: String?
    var isReminder = false
    var hasNudge = false
    /// A child pause can start a turn, but it must not trip the parent Mission's breaker.
    var countsAsWake = true
    var isRedelivery = false
    /// The agent started a moment ago, so its pane can have no detected agent yet.
    var waitsForAgent = false
    var recovery: AgentRecovery?
  }

  /// How a held message leaves the store. A dropped message is never delivered; the event's
  /// actor names the cause (`app.restart`, `app.pane-closed`, `app.agent-gone`, `app.unconfirmed`).
  enum HeldMessageExit: Equatable {
    case delivered
    case dropped(cause: String)
  }

  @TaskLocal static var actor = "app"
  @TaskLocal static var eventActor: CoordinationEventActor?
  var profileNameOfAgent: (String) -> String? = { _ in nil }
  let database: CoordinationDatabase
  let storage: WorkflowHistoryStorage
  private let bodies: URL
  var pauses = MissionPauses()
  var inputBatch: (pane: UUID, end: ContinuousClock.Instant)?
  var pendingActivity: Set<String> = []
  var gateWaiters: [UUID: (mission: String, signal: AsyncStream<Void>.Continuation)] = [:]
  var isResumingGateMember: (String) -> Bool = { _ in false }
  var pendingGateResults: [UUID: WorkflowHistoryIndex] = [:]
  var pendingGateProgress: [UUID: WorkflowRunRecord.Status] = [:]
  var gatesChanged: () -> Void = {}
  var gateReleased: (UUID) -> Void = { _ in }
  var cancelGateRun: (UUID) -> Void = { _ in }
  var pausesChanged: () -> Void = {}
  var missionListChanged: () -> Void = {}
  var didResumeGiver: ([String], String) -> Void = { _, _ in }
  /// The name of an agent as `prowl agents` shows it. Only the app knows it.
  var agentName: (AgentRecord) -> String? = { _ in nil }
  var mergeReasons: [String: MissionMergeNotice] = [:]
  var showsMergeReason: (MissionWorktree) -> Bool = { _ in true }
  var reportSubmitted: (String) -> Void = { _ in }
  var offerQuestion: (TaskNotice) -> Void = { _ in }
  var reconsiderMerge: (ReleasedMerge) -> Void = { _ in }
  /// The last check before a Mission uses a worktree. It runs in the same step as the registration.
  var worktreeRefusal: (MissionWorktree) -> MissionRefusal? = { _ in nil }
  /// The last check of a new task in a Mission. A throw refuses the task before anything is written.
  var willAssign: (_ missionID: String) throws -> Void = { _ in }
  var memberActivity: (_ pane: UUID) -> MemberActivity = { _ in .init() }
  /// A dismissed prompt stops being actionable even if its history has not been saved yet.
  var retiringPermissionNotices: Set<String> = []
  private var cancelledDispatches: Set<String> = []
  // Never reconstruct a live recipient from a pane saved by a previous process.
  private var inboxOwners: [UUID: String] = [:]
  private let paneChanges = AgentPaneChanges()

  func locateInbox(agentID: String, at pane: UUID?) {
    inboxOwners = inboxOwners.filter { $0.value != agentID }
    if let pane { inboxOwners[pane] = agentID }
    paneChanges.count += 1
  }

  /// The pane of the agent, or its last one. A view that reads it draws again when the agent gets a different pane.
  func lastPane(of agentID: String) -> UUID? {
    _ = paneChanges.count
    return inboxPane(for: agentID) ?? (try? agent(id: agentID)).flatMap { UUID(uuidString: $0.lastPane) }
  }

  func inboxPane(for agentID: String) -> UUID? {
    inboxOwners.first { $0.value == agentID }?.key
  }

  func inboxOwner(at pane: UUID) -> String? {
    inboxOwners[pane]
  }

  /// The workflow runs that this launch marked as interrupted.
  private(set) var interruptedRuns: [UUID] = []
  /// The panes of workflow roles that the last quit ended, with the Mission of each. Their rows are gone, and the
  /// recovery of a gate needs the member that started the run.
  var interruptedWorkflowPanes: [(missionID: String, pane: MissionWorkflowPane)] = []
  /// The Missions that a `mission resume` starts now.
  var resumingMissions: Set<String> = []
  /// The agents that this launch found live: they stopped when the previous app process ended.
  private(set) var stoppedAgents: [String] = []

  init(baseDirectory: URL) throws {
    storage = WorkflowHistoryStorage(baseURL: baseDirectory)
    let directory = storage.baseURL.appending(path: "state")
    try storage.prepare(directory)
    database = try CoordinationDatabase(directory: directory)
    bodies = directory.appending(path: "coordination-bodies")
    try storage.prepare(bodies)
    try database.migrate()
    try restorePauses()
    try interruptPending()
    try dropHeldMessages()
    stoppedAgents = try retireLiveAgents()
    interruptedRuns = try interruptWorkflowRuns()
    try interruptMissions()
    _ = try collectFinishedGates()
    database.waitForLocks(CoordinationDatabase.writeWait)
  }

  private func interruptPending() throws {
    let rows = try database.run("SELECT id FROM dispatches WHERE state = 'pending' ORDER BY rowid")
    guard !rows.isEmpty else { return }
    let time = Date()
    try database.transaction {
      try database.run(
        "UPDATE dispatches SET state = 'interrupted', changed = ? WHERE state = 'pending'",
        [String(time.timeIntervalSinceReferenceDate)])
      for row in rows {
        try event("dispatch.interrupted", id: row[0], actor: "app.restart", at: time)
      }
    }
  }

  /// A restored pane is a new surface, so no held message can find its target again (A2).
  private func dropHeldMessages() throws {
    let rows = try database.run("SELECT id, body FROM held_messages ORDER BY rowid")
    guard !rows.isEmpty else { return }
    let time = Date()
    try database.transaction {
      try database.run("DELETE FROM held_messages")
      for row in rows {
        try event("message.dropped", id: row[0], actor: "app.restart", at: time)
      }
    }
    for name in rows.map({ $0[1] }) where UUID(uuidString: name) != nil {
      let url = bodies.appending(path: name)
      guard (try? storage.validate(url, allowMissing: true)) != nil else { continue }
      try? FileManager.default.removeItem(at: url)
    }
  }

  /// No agent survives a quit, and a restored pane is a new surface (A6a).
  private func retireLiveAgents() throws -> [String] {
    let rows = try database.run("SELECT id FROM agents WHERE state = 'live' ORDER BY rowid")
    guard !rows.isEmpty else { return [] }
    let time = Date()
    try database.transaction {
      try database.run(
        "UPDATE agents SET state = 'gone', detail = ?, changed = ? WHERE state = 'live'",
        [AgentRecord.GoneReason.restart.rawValue, String(time.timeIntervalSinceReferenceDate)])
      for row in rows {
        try event("agent.gone", id: row[0], actor: AgentRecord.GoneReason.restart.actor, at: time)
      }
    }
    return rows.map { $0[0] }
  }

  func event(
    _ kind: String, id: String, actor: String, at time: Date = Date(), history: CoordinatorEventDetail? = nil
  ) throws {
    let identity = try encodedEventActor(actor)
    let rows = try database.run(
      "INSERT INTO events(time, actor, kind, record_id, actor_agent) VALUES (?, ?, ?, ?, ?) RETURNING sequence",
      [String(time.timeIntervalSinceReferenceDate), actor, kind, id, identity])
    guard let sequence = rows.first?.first else { throw Failure.database }
    try recordCoordinatorEvent(kind, id: id, sequence: sequence, detail: history)
  }

  func lastEvent() throws -> Int {
    guard let value = try database.run("SELECT coalesce(max(sequence), 0) FROM events").first?.first,
      let sequence = Int(value)
    else { throw Failure.invalidRecord }
    return sequence
  }

  func events(after sequence: Int, limit: Int) throws -> [CoordinationEvent] {
    try database.run(
      """
      SELECT sequence, time, actor, kind, record_id FROM events
      WHERE sequence > CAST(? AS INTEGER) ORDER BY sequence LIMIT CAST(? AS INTEGER)
      """, [String(sequence), String(limit)]
    ).map { row in
      guard let sequence = Int(row[0]), let time = Double(row[1]) else { throw Failure.invalidRecord }
      return CoordinationEvent(
        sequence: sequence,
        time: Self.eventTime(Date(timeIntervalSinceReferenceDate: time)),
        actor: row[2], kind: row[3], recordID: row[4])
    }
  }

  static func eventTime(_ date: Date) -> String {
    Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
  }

  func writeBody(_ text: String, name: String = UUID().uuidString, commit: (String) throws -> Void) throws {
    try stageBody(text, name: name) { try database.transaction { try commit(name) } }
  }

  /// A task and its notice can need two files but must commit in one transaction.
  func stageBody(_ text: String, name: String, commit: () throws -> Void) throws {
    let url = bodies.appending(path: name)
    try storage.validate(url, allowMissing: true)
    try Data(text.utf8).write(to: url, options: .withoutOverwriting)
    do {
      try commit()
    } catch {
      try? FileManager.default.removeItem(at: url)
      throw error
    }
  }

  /// After the commit that no longer has the body.
  func removeBody(_ name: String) {
    guard UUID(uuidString: name) != nil else { return }
    try? FileManager.default.removeItem(at: bodies.appending(path: name))
  }

  func readBody(_ name: String) throws -> String {
    guard UUID(uuidString: name) != nil else { throw Failure.invalidRecord }
    let url = bodies.appending(path: name)
    try storage.validate(url)
    return try String(contentsOf: url, encoding: .utf8)
  }

  func hasIssued(_ id: String) throws -> Bool {
    try !database.run("SELECT 1 FROM events WHERE record_id = ? LIMIT 1", [id]).isEmpty
  }

  func bind(
    id: String, created: Date, binding: AgentDispatchBinding, prompt: String? = nil, isFollowUpBrief: Bool = false
  ) throws {
    guard let target = String(data: try JSONEncoder().encode(binding), encoding: .utf8) else {
      throw Failure.invalidRecord
    }
    let time = String(created.timeIntervalSinceReferenceDate)
    var history: CoordinatorEventDetail?
    func insert() throws {
      try database.run(
        """
        INSERT INTO dispatches(id, created, binding, state, changed, detail, body)
        VALUES (?, ?, ?, 'pending', ?, '', '')
        """,
        [id, time, target, time])
      try event("dispatch.bound", id: id, actor: Self.actor, history: history)
      if let mission = binding.task?.mission {
        // A report about work given directly in the pane can also restart a completed Mission.
        try advanceMission(
          mission, .newTask, actor: Self.actor,
          history: .init(reason: "new_task", noBriefText: isFollowUpBrief ? nil : true))
        try recordProgress(in: mission)
      }
    }
    if let task = binding.task {
      guard let prompt else { throw Failure.invalidRecord }
      // A cancelled delivery can remove the task file. Stage the two files around one transaction.
      func save() throws {
        try writeBody(prompt, name: task.body) { _ in try insert() }
      }
      if isFollowUpBrief, let mission = task.mission, let parent = task.giverAgentID,
        try missionMember(agentID: parent) == nil
      {
        let file = UUID().uuidString
        history = .init(brief: file, missionID: mission)
        try stageBody(prompt, name: file, commit: save)
      } else {
        try save()
      }
    } else {
      try database.transaction(insert)
    }
  }

  /// A failed delivery releases the pane immediately. Neither receipt lookups nor questions
  /// may rediscover the pending row while the database still has it.
  func cancel(id: String, body: String?, pendingWrites: CoordinationPendingWrites) {
    cancelledDispatches.insert(id)
    pendingWrites.save(id: "cancel:" + id, onFailure: "Could not discard an undelivered dispatch.") {
      try self.removeCancelledDispatch(id: id, body: body)
    }
  }

  private func removeCancelledDispatch(id: String, body: String?) throws {
    var withdrawals: [TaskNotice] = []
    try database.transaction {
      let mission = try database.run(
        "SELECT coalesce(json_extract(binding, '$.task.mission'), '') FROM dispatches WHERE id = ?", [id]
      ).first?.first
      try database.run("DELETE FROM dispatches WHERE id = ? AND state = 'pending'", [id])
      try requireChange()
      try event("dispatch.cancelled", id: id, actor: Self.actor)
      if let mission, !mission.isEmpty { try undoMissionTask(in: mission, actor: Self.actor) }
      withdrawals = try withdrawQuestions(taskID: id, actor: Self.actor)
    }
    cancelledDispatches.remove(id)
    withdrawals.forEach(offerQuestion)
    if let body, UUID(uuidString: body) != nil {
      let url = bodies.appending(path: body)
      try storage.validate(url, allowMissing: true)
      try? FileManager.default.removeItem(at: url)
    }
  }

  func requireChange() throws {
    guard try database.run("SELECT changes()") == [["1"]] else { throw Failure.invalidRecord }
  }

  func settle(_ record: AgentDispatchRecord, actor: String) throws {
    var withdrawals: [TaskNotice] = []
    func update(time: Date, detail: String = "", body: String = "") throws {
      let state = record.state.rawValue
      try database.run(
        """
        UPDATE dispatches SET state = ?, changed = ?, detail = ?, body = ?
        WHERE id = ? AND (state = 'pending' OR (state = 'interrupted' AND ? = 'abandoned'))
        """,
        [state, String(time.timeIntervalSinceReferenceDate), detail, body, record.id, state])
      try requireChange()
      try event("dispatch." + state, id: record.id, actor: actor, at: time)
      if record.state != .interrupted {
        withdrawals = try withdrawQuestions(taskID: record.id, actor: actor, submitting: record.state == .completed)
      }
    }
    switch record {
    case .completed(_, let outcome, let summary, _, let completedAt):
      try writeBody(summary) { try update(time: completedAt, detail: outcome.rawValue, body: $0) }
    case .abandoned(_, _, let abandonedAt, let reason):
      try writeBody(reason) { try update(time: abandonedAt, body: $0) }
    case .gone(_, _, let goneAt, let reason):
      try database.transaction { try update(time: goneAt, detail: reason.rawValue) }
    case .interrupted(_, _, let interruptedAt, let cause):
      // The event actor is the cause; `dispatch(id:)` reads it back.
      guard actor == cause.rawValue else { throw Failure.invalidRecord }
      try database.transaction { try update(time: interruptedAt) }
    case .pending:
      throw Failure.invalidRecord
    }
    withdrawals.forEach(offerQuestion)
  }

  /// Moves a dispatch to another pane: `binding` replaces the old binding and the row is pending again
  /// (docs-ai 103 A6a). Only a row that is still in `previous` changes; `kind` names the event.
  func rebind(
    id: String, from previous: DispatchRecordState, to binding: AgentDispatchBinding, kind: String, actor: String,
    at time: Date = Date()
  ) throws {
    guard let text = String(data: try JSONEncoder().encode(binding), encoding: .utf8) else {
      throw Failure.invalidRecord
    }
    try database.transaction {
      try database.run(
        "UPDATE dispatches SET state = 'pending', binding = ?, changed = ? WHERE id = ? AND state = ?",
        [text, String(time.timeIntervalSinceReferenceDate), id, previous.rawValue])
      try requireChange()
      try event(kind, id: id, actor: actor, at: time)
    }
  }

  /// The interrupted dispatches whose binding names the agent record `agentID`, oldest first.
  func interruptedDispatches(agentID: String) throws -> [String] {
    try database.run(
      """
      SELECT id FROM dispatches
      WHERE state = 'interrupted' AND json_extract(binding, '$.agent_id') = ? ORDER BY rowid
      """,
      [agentID]
    ).map { $0[0] }
  }

  struct InterruptedTask: Hashable {
    let id: String
    let assignment: Int
    let agentID: String?
    /// The name of the holder and the command that brings it back, when it is a member of a Mission.
    var member: String?
    var resumeCommand: String?
    /// The name of the holder, when it starts now and continues the task. The giver has nothing to do.
    var startingMember: String?
  }

  /// Shared by the recovery digest and both counts. A workflow step or a legacy task
  /// without a recorded giver cannot be attributed to a pair of agents.
  private static let interruptedTask = """
    state = 'interrupted' AND json_extract(binding, '$.task.giverAgentID') IS NOT NULL
      AND json_extract(binding, '$.task.decision') IS NULL
    """

  /// Group once for the whole list, including agents that have both roles.
  func recoveryTaskCounts() throws -> [String: AgentTaskCounts] {
    let rows = try database.run(
      """
      WITH outstanding(agent, held) AS (
        SELECT json_extract(binding, '$.task.giverAgentID'), 0 FROM dispatches d
        WHERE (\(Self.interruptedTask)) OR (
          (state IN ('pending', 'gone') OR (state = 'completed' AND \(Self.followsTask)))
          AND json_extract(binding, '$.task.decision') IS NULL)
        UNION ALL
        SELECT json_extract(binding, '$.agent_id'), 1 FROM dispatches WHERE \(Self.interruptedTask)
      )
      SELECT agent, COUNT(*) - SUM(held), SUM(held) FROM outstanding
      WHERE agent IS NOT NULL GROUP BY agent
      """)
    var counts: [String: AgentTaskCounts] = [:]
    for row in rows {
      guard let given = Int(row[1]), let held = Int(row[2]) else { throw Failure.invalidRecord }
      counts[row[0]] = AgentTaskCounts(given: given, held: held)
    }
    return counts
  }

  /// An interruption needs the giver's attention even when the giver did not ask for result notifications.
  /// `isResuming` says if an agent with a pane still starts. The store sees only that it has the pane.
  func interruptedTasks(
    givenBy agentID: String, isResuming: (String) -> Bool = { _ in false }
  ) throws -> [InterruptedTask] {
    try database.run(
      """
      SELECT id, json_extract(binding, '$.task.assignment'), COALESCE(json_extract(binding, '$.agent_id'), '')
      FROM dispatches
      WHERE \(Self.interruptedTask) AND json_extract(binding, '$.task.giverAgentID') = ?
      ORDER BY rowid
      """, [agentID]
    ).compactMap { row in
      guard let assignment = Int(row[1]) else { throw Failure.invalidRecord }
      let agentID = row[2].isEmpty ? nil : row[2]
      let member = try agentID.flatMap(missionMember)
      if let member, !member.isAway {
        guard member.state == .starting || agentID.map(isResuming) == true else { return nil }
        return InterruptedTask(id: row[0], assignment: assignment, agentID: agentID, startingMember: member.name)
      }
      return InterruptedTask(
        id: row[0], assignment: assignment, agentID: agentID, member: member?.name,
        resumeCommand: member?.resumeCommand)
    }
  }

  func applyTaskChange(
    _ change: TaskChange, from previous: DispatchRecordState, actor: String, agentID: String?, notice: TaskNotice?,
    answer: ReturnAnswer? = nil, gate: GateAttempt? = nil
  ) throws {
    let record = change.snapshot.record
    guard let task = change.snapshot.binding?.task else { throw Failure.invalidRecord }
    var withdrawals: [TaskNotice] = []
    var replies: [TaskNotice] = []
    let noticeFile = UUID().uuidString
    let answerFile = UUID().uuidString
    func commit() throws {
      try saveTaskChange(change, from: previous, actor: actor)
      if let gate { try enqueueGate(gate) }
      if change.kind == "accepted", task.isBrief == true, let mission = task.mission {
        try advanceMission(mission, .accepted, actor: actor)
      }
      if let answer { replies = try answerReturnQuestions(about: record.id, answer, name: answerFile, actor: actor) }
      withdrawals = try withdrawQuestions(
        taskID: record.id, actor: actor, agentID: agentID, submitting: change.kind == "completed")
      if let notice {
        try insertInbox(notice.item, for: notice.recipient, name: noticeFile, actor: actor)
      }
    }
    func save() throws {
      if let body = change.body {
        try writeBody(body.text, name: body.name) { _ in try commit() }
      } else {
        try database.transaction(commit)
      }
    }
    func saveAnswer() throws {
      if let answer { try stageBody(answer.text, name: answerFile, commit: save) } else { try save() }
    }
    if let notice {
      try stageBody(notice.body, name: noticeFile, commit: saveAnswer)
    } else {
      try saveAnswer()
    }
    (withdrawals + replies).forEach(offerQuestion)
  }

  /// Runs in the transaction of the change. The file of its body must exist.
  func saveTaskChange(_ change: TaskChange, from previous: DispatchRecordState, actor: String) throws {
    let record = change.snapshot.record
    guard let binding = change.snapshot.binding, let task = binding.task,
      let encoded = String(data: try JSONEncoder().encode(binding), encoding: .utf8)
    else { throw Failure.invalidRecord }
    let detail: String
    let body: String
    let time: Date
    switch record {
    case .pending:
      (detail, body, time) = ("", "", task.assignedAt ?? Date())
    case .completed(_, let outcome, _, _, let completed):
      guard let current = task.current else { throw Failure.invalidRecord }
      (detail, body, time) = (outcome.rawValue, current.body, completed)
    case .abandoned(_, _, let cancelled, _):
      guard let name = change.body?.name else { throw Failure.invalidRecord }
      (detail, body, time) = ("", name, cancelled)
    default: throw Failure.invalidRecord
    }
    try database.run(
      """
      UPDATE dispatches SET binding = ?, state = ?, changed = ?, detail = ?, body = ?
      WHERE id = ? AND state = ?
      """,
      [
        encoded, record.state.rawValue, String(time.timeIntervalSinceReferenceDate), detail, body,
        record.id, previous.rawValue,
      ])
    try requireChange()
    try event("dispatch." + change.kind, id: record.id, actor: actor)
    if let mission = task.mission { try recordProgress(in: mission) }
  }

  func dispatch(id: String) throws -> AgentDispatchSnapshot? {
    guard !cancelledDispatches.contains(id) else { return nil }
    guard
      let row = try database.run(
        "SELECT created, binding, state, changed, detail, body FROM dispatches WHERE id = ?", [id]
      ).first
    else { return nil }
    guard let created = Double(row[0]), let changed = Double(row[3]),
      let state = DispatchRecordState(rawValue: row[2])
    else { throw Failure.invalidRecord }
    var binding = try JSONDecoder().decode(AgentDispatchBinding.self, from: Data(row[1].utf8))
    let start = Date(timeIntervalSinceReferenceDate: created)
    let end = Date(timeIntervalSinceReferenceDate: changed)
    let record: AgentDispatchRecord
    switch state {
    case .pending: record = .pending(id: id, createdAt: start)
    case .interrupted:
      let actor = try database.run(
        """
        SELECT actor FROM events WHERE record_id = ? AND kind = 'dispatch.interrupted'
        ORDER BY sequence DESC LIMIT 1
        """,
        [id]
      ).first?.first
      guard let cause = actor.flatMap(DispatchInterruptionCause.init(rawValue:)) else { throw Failure.invalidRecord }
      record = .interrupted(id: id, createdAt: start, interruptedAt: end, cause: cause)
    case .completed:
      guard let outcome = DispatchCompletionOutcome(rawValue: row[4]) else {
        throw Failure.invalidRecord
      }
      // A4b stored one completed answer, before submissions had numbers.
      if let task = binding.task, task.submissions == nil {
        binding.task?.submissions = [.init(assignment: task.assignment, outcome: outcome, facts: .init(), body: row[5])]
      }
      record = .completed(
        id: id, outcome: outcome, summary: try readBody(row[5]), createdAt: start, completedAt: end)
    case .abandoned:
      record = .abandoned(id: id, createdAt: start, abandonedAt: end, reason: try readBody(row[5]))
    case .gone:
      guard let reason = DispatchGoneReason(rawValue: row[4]) else { throw Failure.invalidRecord }
      record = .gone(id: id, createdAt: start, goneAt: end, reason: reason)
    }
    return AgentDispatchSnapshot(record: record, binding: binding)
  }

  func hold(_ message: HeldMessage) throws {
    try writeBody(message.text) { body in
      try database.run(
        "INSERT INTO held_messages(id, sender, target, body) VALUES (?, ?, ?, ?)",
        [message.id, message.sender, message.target, body])
      try event("message.held", id: message.id, actor: Self.actor)
    }
  }

  func heldMessages() throws -> [HeldMessage] {
    try database.run("SELECT id, sender, target, body FROM held_messages ORDER BY rowid").map {
      row in
      try HeldMessage(id: row[0], sender: row[1], target: row[2], text: readBody(row[3]))
    }
  }

  func removeHeldMessage(id: String, exit: HeldMessageExit) throws {
    guard
      let name = try database.run("SELECT body FROM held_messages WHERE id = ?", [id]).first?.first
    else { return }
    guard UUID(uuidString: name) != nil else { throw Failure.invalidRecord }
    try storage.validate(bodies.appending(path: name), allowMissing: true)
    try database.transaction {
      try database.run("DELETE FROM held_messages WHERE id = ?", [id])
      switch exit {
      // Prowl delivers a held line, whoever held it; a retry task inherits the first caller's actor.
      case .delivered: try event("message.delivered", id: id, actor: "app")
      case .dropped(let cause): try event("message.dropped", id: id, actor: cause)
      }
    }
    try? FileManager.default.removeItem(at: bodies.appending(path: name))
  }

  func startAgent(_ record: AgentRecord) throws {
    let body = AgentRecordBody(
      profileID: record.profileID, runtime: record.runtime, sessionID: record.sessionID,
      worktree: record.worktree, lastPane: record.lastPane)
    guard let text = String(data: try JSONEncoder().encode(body), encoding: .utf8) else {
      throw Failure.invalidRecord
    }
    let time = String(record.created.timeIntervalSinceReferenceDate)
    try database.transaction {
      try database.run(
        "INSERT INTO agents(id, created, changed, state, detail, body) VALUES (?, ?, ?, 'live', '', ?)",
        [record.id, time, time, text])
      try event("agent.started", id: record.id, actor: Self.actor, at: record.created)
    }
  }

  /// The detector or a managed hook reports the session, so Prowl is the actor.
  func updateAgentSession(
    id: String, sessionID: String, at time: Date = Date(), renewals: [AgentDispatchSnapshot] = []
  ) throws {
    try database.transaction {
      try database.run(
        "UPDATE agents SET body = json_set(body, '$.session_id', ?), changed = ? WHERE id = ? AND state = 'live'",
        [sessionID, String(time.timeIntervalSinceReferenceDate), id])
      try requireChange()
      try event("agent.session", id: id, actor: "app", at: time)
      try startCoordinator(agentID: id)
      for renewal in renewals {
        guard let binding = renewal.binding, binding.agentID == id, let task = binding.task,
          let text = String(data: try JSONEncoder().encode(binding), encoding: .utf8)
        else { throw Failure.invalidRecord }
        try database.run(
          """
          UPDATE dispatches SET binding = ?, changed = ?
          WHERE id = ? AND state = 'pending' AND json_extract(binding, '$.agent_id') = ?
            AND json_extract(binding, '$.surfaceID') = ?
            AND json_extract(binding, '$.task.assignment') = CAST(? AS INTEGER)
          """,
          [
            text, String(time.timeIntervalSinceReferenceDate), renewal.record.id, id,
            binding.surfaceID.uuidString, String(task.assignment - 1),
          ])
        try requireChange()
        try event("dispatch.renewed", id: renewal.record.id, actor: "app", at: time)
      }
    }
  }

  func retireAgent(id: String, reason: AgentRecord.GoneReason, at time: Date = Date()) throws {
    try database.transaction {
      try database.run(
        "UPDATE agents SET state = 'gone', detail = ?, changed = ? WHERE id = ? AND state = 'live'",
        [reason.rawValue, String(time.timeIntervalSinceReferenceDate), id])
      try requireChange()
      try event("agent.gone", id: id, actor: reason.actor, at: time)
      try endCoordinatorStart(agentID: id, actor: reason.actor)
    }
  }

  /// Newest change first.
  func agents(state: AgentRecord.State) throws -> [AgentRecord] {
    try database.run(
      """
      SELECT id, created, changed, detail, body FROM agents WHERE state = ?
      ORDER BY CAST(changed AS REAL) DESC, rowid DESC
      """,
      [state.rawValue]
    ).map { row in
      guard let created = Double(row[1]), let changed = Double(row[2]) else { throw Failure.invalidRecord }
      let reason = AgentRecord.GoneReason(rawValue: row[3])
      guard (state == .gone) == (reason != nil) else { throw Failure.invalidRecord }
      let body = try JSONDecoder().decode(AgentRecordBody.self, from: Data(row[4].utf8))
      return AgentRecord(
        id: row[0], created: Date(timeIntervalSinceReferenceDate: created),
        changed: Date(timeIntervalSinceReferenceDate: changed), state: state, goneReason: reason,
        profileID: body.profileID, runtime: body.runtime, sessionID: body.sessionID, worktree: body.worktree,
        lastPane: body.lastPane)
    }
  }
}

// MARK: - Agent resume (docs-ai 103 A6a)

extension CoordinationStore {
  /// The record of `id` in either state, or nil when the store has none.
  func agent(id: String) throws -> AgentRecord? {
    guard
      let row = try database.run(
        "SELECT created, changed, state, detail, body FROM agents WHERE id = ?", [id]
      ).first
    else { return nil }
    guard let created = Double(row[0]), let changed = Double(row[1]),
      let state = AgentRecord.State(rawValue: row[2])
    else { throw Failure.invalidRecord }
    let reason = AgentRecord.GoneReason(rawValue: row[3])
    guard (state == .gone) == (reason != nil) else { throw Failure.invalidRecord }
    let body = try JSONDecoder().decode(AgentRecordBody.self, from: Data(row[4].utf8))
    return AgentRecord(
      id: id, created: Date(timeIntervalSinceReferenceDate: created),
      changed: Date(timeIntervalSinceReferenceDate: changed), state: state, goneReason: reason,
      profileID: body.profileID, runtime: body.runtime, sessionID: body.sessionID, worktree: body.worktree,
      lastPane: body.lastPane)
  }

  /// The IDs of the records in either state that start with `prefix`, without regard to case.
  func agentIDs(withPrefix prefix: String) throws -> [String] {
    try database.run(
      "SELECT id FROM agents WHERE substr(id, 1, length(?1)) = ?1 COLLATE NOCASE ORDER BY rowid", [prefix]
    ).map { $0[0] }
  }

  /// A gone record is live again in its new pane. The resume confirms after the call that asked
  /// for it returns to the router, so the caller passes its actor (`pane:`, `cli:`, or `app`).
  /// With `newRuntime` the agent starts a new session, whose ID is not known yet.
  func resumeAgent(
    id: String, lastPane: String, worktree: AgentRecord.Worktree, newRuntime: String? = nil, actor: String,
    at time: Date = Date()
  ) throws {
    guard let worktreeText = String(data: try JSONEncoder().encode(worktree), encoding: .utf8) else {
      throw Failure.invalidRecord
    }
    var transferred: [String] = []
    let giver = "pane:" + lastPane
    try database.transaction {
      try database.run(
        """
        UPDATE agents SET state = 'live', detail = '', changed = ?,
          body = json_set(body, '$.last_pane', ?, '$.worktree', json(?))
        WHERE id = ? AND state = 'gone'
        """,
        [String(time.timeIntervalSinceReferenceDate), lastPane, worktreeText, id])
      try requireChange()
      if let newRuntime {
        try database.run(
          "UPDATE agents SET body = json_set(json_remove(body, '$.session_id'), '$.runtime', ?) WHERE id = ?",
          [newRuntime, id])
      }
      // Only a recorded giver can carry authority to a new pane. Legacy tasks keep their original giver.
      transferred = try database.run(
        """
        UPDATE dispatches SET binding = json_set(binding, '$.task.giver', ?)
        WHERE json_extract(binding, '$.task.giverAgentID') = ?
          AND state != 'abandoned' AND json_extract(binding, '$.task.decision') IS NULL
        RETURNING id
        """, [giver, id]
      ).map { $0[0] }
      try event(newRuntime == nil ? "agent.resumed" : "agent.restarted", id: id, actor: actor, at: time)
    }
    paneChanges.count += 1
    didResumeGiver(transferred, giver)
  }
}
