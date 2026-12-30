import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

struct CoordinationMachineTests {
  @Test func receiptIsImmutableAndOnlyItsOwnerCanSubmit() throws {
    let now = Date(timeIntervalSinceReferenceDate: 1)
    let binding = fixtureBinding("one")
    let reservation = AgentDispatchSnapshot(record: .pending(id: "d", createdAt: now), binding: nil)
    let machine = CoordinationMachine(snapshot: reservation)
    let bind = CoordinationMachine.Event.bind(binding, occupied: false)
    #expect(throws: AgentDispatchStoreError.surfacePending) {
      try machine.apply(.bind(binding, occupied: true), at: now)
    }
    let bound = try machine.apply(bind, at: now)
    #expect(bound == .bind(binding))
    let owner = CoordinationMachine(snapshot: .init(record: reservation.record, binding: binding))
    #expect(try owner.apply(bind, at: now) == .replay)
    #expect(throws: AgentDispatchStoreError.sourceMismatch) {
      try owner.apply(.complete(UUID(), .succeeded, "ok"), at: now)
    }
    let complete = CoordinationMachine.Event.complete(binding.surfaceID, .succeeded, "ok")
    guard case .settle(let record) = try owner.apply(complete, at: now) else {
      Issue.record("Expected a new receipt")
      return
    }
    let finished = CoordinationMachine(snapshot: .init(record: record, binding: binding))
    #expect(try finished.apply(complete, at: now.addingTimeInterval(1)) == .replay)
    #expect(throws: AgentDispatchStoreError.alreadyCompleted) {
      try finished.apply(.complete(binding.surfaceID, .failed, "other"), at: now)
    }
    #expect(throws: AgentDispatchStoreError.alreadyTerminal) {
      try finished.apply(.abandon("cancel"), at: now)
    }
  }

  /// A6a: a lost dispatch of a resumable agent is interrupted, and `agents resume` makes it pending in the new
  /// pane of the same agent at the next assignment.
  @Test func interruptAndResumeMoveOnlyAPlainDispatchOfTheSameAgent() throws {
    let now = Date(timeIntervalSinceReferenceDate: 1)
    var old = fixtureBinding("old")
    old.agentID = "A"
    old.task = .init(giver: "cli:1", body: "body", assignment: 1)
    var pane = fixtureBinding("new")
    pane.agentID = "A"
    let pending = AgentDispatchSnapshot(record: .pending(id: "d", createdAt: now), binding: old)
    guard case .settle(let record) = try CoordinationMachine(snapshot: pending).apply(.interrupt(.paneClosed), at: now)
    else {
      Issue.record("Expected an interruption")
      return
    }
    #expect(record == .interrupted(id: "d", createdAt: now, interruptedAt: now, cause: .paneClosed))
    #expect(throws: AgentDispatchStoreError.alreadyTerminal) {
      try CoordinationMachine(snapshot: pending).apply(.resume(pane), at: now)
    }
    let interrupted = CoordinationMachine(snapshot: .init(record: record, binding: old))
    #expect(throws: AgentDispatchStoreError.alreadyTerminal) { try interrupted.apply(.interrupt(.agentGone), at: now) }
    let moved = try interrupted.apply(.resume(pane), at: now)
    let expected = AgentDispatchBinding(
      surfaceID: pane.surfaceID, target: pane.target, evidenceEpoch: pane.evidenceEpoch,
      task: .init(giver: "cli:1", body: "body", assignment: 2, assignedAt: now), agentID: "A")
    #expect(moved == .rebind(.pending(id: "d", createdAt: now), expected, kind: "dispatch.resumed"))

    // Another agent, no agent, and a workflow step are not resumed.
    var other = pane
    other.agentID = "B"
    #expect(throws: AgentDispatchStoreError.sourceMismatch) { try interrupted.apply(.resume(other), at: now) }
    var unowned = old
    unowned.agentID = nil
    var step = old
    step.purpose = .workflowStep
    step.task = nil
    for binding in [unowned, step] {
      #expect(throws: AgentDispatchStoreError.sourceMismatch) {
        try CoordinationMachine(snapshot: .init(record: record, binding: binding)).apply(.resume(pane), at: now)
      }
    }
  }

  func fixtureBinding(_ name: String) -> AgentDispatchBinding {
    AgentDispatchBinding(
      surfaceID: UUID(),
      target: TabTarget(
        worktree: TabTargetWorktree(id: "wt", name: "main", path: "/repo", rootPath: "/repo", kind: "git"),
        tab: TabTargetTab(id: name, title: name, selected: true),
        pane: TabTargetPane(id: name, title: name, cwd: "/repo", focused: true)),
      evidenceEpoch: UUID())
  }
}

private struct Scenario: Decodable {
  let trace: String?
  let deliveryStops: [String]?
  let version: Int
  let roles: [String]
  let scripts: [String: [String: [[String]]]]
  let steps: [[String]]
  let events: [[String]]
  let summary: [String]?
  let receipts: [String: String]

  static func files() throws -> [URL] {
    let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appending(path: "Fixtures/Coordination")
    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      .filter { $0.pathExtension == "json" }
    let names = Set(files.map { $0.deletingPathExtension().lastPathComponent })
    try #require(
      names.isSuperset(of: [
        "delivery-states", "two-workers", "message-states", "two-tasks", "task-and-workflow", "resume",
        "adjudicate", "inbox-states", "questions", "nudges", "adhoc-mission", "manual-start",
        "reports", "forced-result", "boundaries", "member-sessions", "merged-while-working", "close-reopen",
        "restart-tree", "pause", "message-loop", "blocked-member", "person-decides",
      ]))
    return files.sorted { $0.lastPathComponent < $1.lastPathComponent }
  }
}

@MainActor
private final class CoordinationHarness {
  enum Failure: Error {
    case malformed([String])
  }

  let scenario: Scenario
  let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  /// The current pane of each role. Only Profile launches have a durable agent record.
  var bindings: [String: AgentDispatchBinding]
  var store: AgentDispatchStore?
  var states: [String: String] = [:]
  var ids: [String: String] = [:]
  var expectedLines: [String: String] = [:]
  var assignments: [String: AgentDispatchBinding] = [:]
  var owners: [String: String] = [:]
  var messages: ScenarioMessages?
  var messageIDs: [String: String] = [:]
  var held: [String] = []
  var receipts: [String: AgentDispatchSnapshot] = [:]
  var events: [[String]] = []
  /// The current notice of each task, and all of them in the order of the store.
  var notices: [String: TaskNotice] = [:]
  var noticeLog: [(alias: String, notice: TaskNotice)] = []
  var waits: Set<String> = []
  /// Interrupted dispatches and the cause that a wait reports.
  var interrupted: [String: DispatchInterruptionCause] = [:]
  var launch: (String) -> AgentDispatchBinding
  var tick = 0
  var recovered = false

  init(_ scenario: Scenario, launch: @escaping (String) -> AgentDispatchBinding) {
    self.scenario = scenario
    self.launch = launch
    bindings = scenario.roles.reduce(into: [:]) { roles, role in
      var binding = launch(role)
      binding.agentID = scenario.trace == "inline" ? nil : "agent-" + role
      roles[role] = binding
    }
    for role in scenario.roles { states[role] = "idle" }
  }

  func open() throws {
    store = AgentDispatchStore(
      coordination: try CoordinationStore(baseDirectory: root),
      now: { [unowned self] in Date(timeIntervalSinceReferenceDate: Double(tick)) },
      coalescingClock: YieldingClock())
    store?.canResumeAgent = { $0.hasPrefix("agent-") }
    let database = try #require(store?.coordination)
    messages = ScenarioMessages(store: database, bindings: bindings)
    guard !recovered else { return }
    store?.liveAgentID = { [unowned self] pane in
      bindings.first { states[$0.key] != nil && $0.value.surfaceID == pane }?.value.agentID
    }
    store?.offerNotice = { [unowned self] notice in
      if let alias = ids.first(where: { $0.value == notice.item.task?.id })?.key {
        notices[alias] = notice
        noticeLog.append((alias, notice))
      }
    }
  }

  func check() throws {
    let store = try #require(store)
    let database = try #require(store.coordination)
    #expect(Set(ids.values).count == ids.count)
    if !recovered { #expect(events == Array(scenario.events.prefix(events.count))) }
    #expect(try database.heldMessages().map(\.id) == held.compactMap { messageIDs[$0] })
    for (alias, id) in ids {
      let row = try #require(try database.dispatch(id: id))
      let binding = try #require(assignments[alias])
      #expect(row.binding == assignments[alias])
      #expect(store.snapshot(dispatchID: id) == row)
      let pending =
        row.binding?.purpose == .workflowStep
        ? store.pendingSnapshot(surfaceID: binding.surfaceID, purpose: .workflowStep)
        : store.pendingDispatches(surfaceID: binding.surfaceID).first { $0.record.id == id }
      if let receipt = receipts[alias] {
        #expect(receipt == row)
        #expect(pending == nil)
      } else if recovered || interrupted[alias] != nil {
        #expect(row.interruptionCause == interrupted[alias] ?? .restart)
        #expect(pending == nil)
        #expect(row.record.endsWait)
      } else {
        #expect(row.record.state == .pending)
        #expect(pending == row)
      }
    }
  }

  func closeAndCheckLog() throws {
    messages = nil
    store = nil
    let database = try CoordinationDatabase(directory: root.appending(path: "state"))
    let rows = try database.run("SELECT kind, record_id FROM events ORDER BY sequence")
    var expected: [[String]] = []
    var remaining = noticeLog[...]
    var current: [String: String] = [:]
    for pair in events {
      let alias = pair[1]
      if pair[0].hasPrefix("inbox.") {
        expected.append([pair[0], try #require(current[alias])])
        continue
      }
      if pair[0].hasPrefix("message.") {
        expected.append([pair[0], try #require(messageIDs[alias])])
        continue
      }
      expected.append(["dispatch." + pair[0], try #require(ids[alias])])
      if let (owner, notice) = remaining.first, owner == alias,
        pair[0] == (notice.item.kind == .submission ? "completed" : notice.item.kind.rawValue)
      {
        remaining.removeFirst()
        current[alias] = notice.item.id
        expected.append(["inbox.queued", notice.item.id])
      }
    }
    #expect(remaining.isEmpty)
    #expect(rows == expected)
  }

  func wait(_ alias: String) async throws {
    let response = try await waitTask(alias).value
    try checkWait(alias, response)
    waits.insert(alias)
  }

  /// A wait that a loss must end at once, long before its timeout.
  func waitTask(_ alias: String, timeout: Int = 1) throws -> Task<CommandResponse, Never> {
    let store = try #require(store)
    let id = try #require(ids[alias])
    return Task {
      let handler = AgentWaitCommandHandler(
        observeDispatch: { key in
          do { return .success(try store.observe(dispatchID: key)) } catch { return .failure(.notFound) }
        },
        revalidateDispatch: { store.revalidate($0) })
      return await handler.handle(
        envelope: .init(
          output: .json, command: .agentsWait(.init(mode: .dispatch, dispatchID: id, timeoutSeconds: timeout))))
    }
  }

  func checkWait(_ alias: String, _ response: CommandResponse) throws {
    let id = try #require(ids[alias])
    let binding = try #require(assignments[alias])
    if receipts[alias] == nil {
      #expect(response.error?.code == CLIErrorCode.dispatchInterrupted)
      let details = try #require(response.error?.details).decode(as: AgentWaitErrorDetails.self)
      guard case .dispatch(let value) = details else { throw Failure.malformed([alias]) }
      #expect(value.record.id == id)
      #expect(value.record.state == .interrupted)
      #expect(value.cause == interrupted[alias] ?? .restart)
      #expect(value.agentID == binding.agentID)
      #expect(value.target == binding.target)
    } else {
      let result = try #require(response.data).decode(as: AgentWaitCommandPayload.self)
      guard case .dispatch(let value) = result else { throw Failure.malformed([alias]) }
      #expect(value.receipt.id == id)
      guard case .completed(_, _, let summary, _, _) = receipts[alias]?.record else { throw Failure.malformed([alias]) }
      #expect(value.receipt.summary == summary)
      #expect(value.target == binding.target)
    }
  }

  /// The pane of `role` closes, or its agent exits while the pane stays. Its pending plain dispatches become
  /// interrupted, and a wait on each returns at once.
  func lose(_ role: String, closing: Bool) async throws {
    let store = try #require(store)
    let binding = try #require(bindings[role])
    let lost = ids.keys.sorted().filter { alias in
      owners[alias] == role && receipts[alias] == nil && interrupted[alias] == nil
    }
    let waiting = try lost.map { try waitTask($0, timeout: 600) }
    await waitUntil { lost.allSatisfy { store.subscriberCount(dispatchID: ids[$0] ?? "") == 1 } }
    if closing {
      store.surfaceClosed(surfaceID: binding.surfaceID)
    } else {
      store.agentEnded(agentID: try #require(binding.agentID))
    }
    for (alias, task) in zip(lost, waiting) {
      interrupted[alias] = closing ? .paneClosed : .agentGone
      events.append(["interrupted", alias])
      try checkWait(alias, await task.value)
    }
  }

  /// `agents resume` of the agent of `role`: a new pane hosts it, and its interrupted dispatches move there.
  func resume(_ role: String) throws {
    let store = try #require(store)
    let old = try #require(bindings[role])
    var pane = launch(role)
    pane.agentID = old.agentID
    bindings[role] = pane
    let resumption = store.resumeDispatches(to: pane, actor: "driver")
    let moved = resumption.moved
    let expected = ids.keys.filter { owners[$0] == role && interrupted[$0] != nil }
    #expect(resumption.isComplete && Set(moved) == Set(expected.compactMap { ids[$0] }))
    for alias in expected.sorted(by: { (ids[$0] ?? "") < (ids[$1] ?? "") }) {
      let id = try #require(ids[alias])
      let snapshot = try #require(store.snapshot(dispatchID: id))
      let movedAt = Date(timeIntervalSinceReferenceDate: Double(tick))
      #expect(snapshot.binding == assignments[alias]?.moved(to: pane, at: movedAt))
      assignments[alias] = snapshot.binding
      interrupted[alias] = nil
    }
    for id in moved {
      guard let alias = ids.first(where: { $0.value == id })?.key else { continue }
      events.append(["resumed", alias])
    }
    states[role] = "idle"
    messages = ScenarioMessages(store: try #require(store.coordination), bindings: bindings)
  }

  private func performTask(_ action: [String], as role: String, store: AgentDispatchStore) async throws {
    switch (action.first, action.count) {
    case ("notify", 4), ("dispatch", 4), ("hold", 4), ("workflow", 2):
      let alias = action[1]
      let workflow = action[0] == "workflow"
      let target = workflow ? role : action[2]
      var binding = try #require(bindings[target])
      try #require(ids[alias] == nil)
      if workflow { binding.purpose = .workflowStep }
      let notify = action[0] == "notify"
      if notify, let lead = bindings[role], let agentID = lead.agentID {
        store.coordination?.locateInbox(agentID: agentID, at: lead.surfaceID)
      }
      let actor = bindings[role].map { "pane:" + $0.surfaceID.uuidString } ?? role
      let id = try CoordinationStore.$actor.withValue(actor) {
        let id = try store.issue(taskBody: workflow ? nil : action[3], notify: notify).record.id
        try store.bind(dispatchID: id, binding: binding)
        return id
      }
      ids[alias] = id
      owners[alias] = target
      assignments[alias] = store.snapshot(dispatchID: id)?.binding
      events.append(["bound", alias])
      try check()
      if workflow {
        #expect(throws: AgentDispatchStoreError.notFound) { try store.ownedTask(id: id, caller: binding.surfaceID) }
      } else if action[0] == "hold" {
        try #require(states[target] == action[3])
        let messages = try #require(messages)
        try messages.hold(id: id, target: target, store: store, states: states)
        await messages.queue.flushAll()
        #expect(messages.lines.isEmpty)
      } else {
        try #require(["idle", "working"].contains(states[target] ?? ""))
        #expect(try store.taskBody(id: id, caller: binding.surfaceID) == action[3])
        let input = try #require(scenario.scripts[target]?["[Prowl] Task"])
        try #require(input == [["state", "working"]])
        try await perform(input[0], as: target)
      }
    case ("resume", 2):
      let messages = try #require(messages)
      messages.states = states
      await messages.queue.flushAll()
      let id = try #require(ids[action[1]])
      try #require(messages.lines.count == 1)
      let (owner, line) = messages.lines.removeFirst()
      #expect(owner == role && line == AgentDispatchPrompt.pointer(id: id))
      states[role] = "working"
    case ("legacy", 2):
      let pane = try #require(bindings[role]?.surfaceID)
      let error = TaskCommandHandler.legacyRefusal(store: store, caller: pane)
      #expect(error?.code == "TASK_ID_REQUIRED")
      let id = try #require(ids[action[1]])
      #expect(error?.message.contains(id) == true)
      #expect(throws: AgentDispatchStoreError.sourceMismatch) {
        try store.complete(surfaceID: pane, outcome: .succeeded, summary: "ambiguous")
      }
    case ("deliver", 2):
      let alias = action[1]
      let id = try #require(ids[alias])
      try #require(owners[alias] == role && assignments[alias]?.purpose == .workflowStep)
      let summary = try #require(scenario.receipts[alias])
      store.settleWorkflow(dispatchID: id, result: .delivered(summary))
      let receipt: AgentDispatchSnapshot = try #require(store.snapshot(dispatchID: id))
      receipts[alias] = receipt
      events.append(["completed", alias])
    case ("complete", 3), ("replay", 2):
      let alias = action[1]
      let id = try #require(ids[alias])
      try #require(owners[alias] == role)
      try #require(states[role] == "working")
      let binding = try #require(bindings[role])
      let summary = action.count == 3 ? action[2] : try #require(scenario.receipts[alias])
      // A resume moved the task to the current pane of the role, at the next assignment.
      try #require(assignments[alias]?.surfaceID == binding.surfaceID)
      let version = try #require(assignments[alias]?.task?.assignment)
      // Submissions count answers, not assignments: a resume adds an assignment and no submission.
      let submitted = assignments[alias]?.task?.submissions?.count ?? 0
      let result = try store.answerTask(
        id: id, caller: binding.surfaceID, assignment: version,
        outcome: .succeeded, summary: summary, facts: .init(head: "fixture", changedFiles: 1))
      #expect(result.snapshot.binding?.task?.number == (action[0] == "replay" ? submitted : submitted + 1))
      assignments[alias]?.task = result.snapshot.binding?.task
      #expect(result.snapshot.record.id == id)
      if action[0] == "replay" {
        #expect(result.replayed && result.snapshot == receipts[alias])
      } else {
        #expect(!result.replayed)
        #expect(result.snapshot.binding?.task?.current?.facts.changedFiles == 1)
        receipts[alias] = result.snapshot
        events.append(["completed", alias])
      }
    default: throw Failure.malformed(action)
    }
  }

  private func review(_ action: [String], as role: String, store: AgentDispatchStore) async throws {
    let alias = action[1]
    let id = try #require(ids[alias])
    let caller = try #require(bindings[role]?.surfaceID)
    let task = try #require(assignments[alias]?.task)
    // The pointer is already durable in the task. A scheduled flush must not own the
    // database when this trace immediately simulates a restart.
    let queue = HeldMessageQueue(store: nil)
    var lines: [String] = []
    queue.attempt = { message in
      lines.append(message.text)
      return .delivered
    }
    let handler = TaskCommandHandler(
      store: store,
      resolveCaller: { _ in .init(worktreeID: "wt", surfaceID: caller) },
      queue: queue,
      moveTarget: { [bindings] pane in
        try #require(bindings.values.first { $0.surfaceID.uuidString == pane })
      },
      available: { [bindings, states] target in
        bindings.contains { states[$0.key] != nil && $0.value.surfaceID == target.surfaceID }
      })
    let command: TaskInput
    switch action[0] {
    case "inspect": command = .init(action: .read, id: id)
    case "move", "move-to-giver":
      let target = try #require(bindings[action[0] == "move" ? action[2] : role])
      command = .init(
        action: .move, id: id, assignment: task.assignment, submission: task.number,
        destination: target.surfaceID.uuidString)
    case "holder-gone":
      command = .init(action: .return, id: id, assignment: task.assignment, submission: task.number, reason: "revise")
    case "return":
      command = .init(action: .return, id: id, assignment: task.assignment, submission: task.number, reason: action[2])
    case "stale": command = .init(action: .accept, id: id, assignment: 1, submission: 1)
    default: command = .init(action: .accept, id: id, assignment: task.assignment, submission: task.number)
    }
    let response = await handler.handle(
      envelope: .init(output: .json, command: .task(command)), context: .init(callerProcessID: 1))
    switch action[0] {
    case "move-to-giver":
      #expect(response.error?.code == CLIErrorCode.invalidArgument)
      #expect(store.snapshot(dispatchID: id)?.binding?.task == task)
      #expect(lines.isEmpty)
    case "holder-gone": #expect(response.error?.code == CLIErrorCode.taskHolderGone)
    case "unauthorized": #expect(response.error?.code == CLIErrorCode.dispatchSourceMismatch)
    case "stale": #expect(response.error?.code == CLIErrorCode.taskStaleAssignment)
    default:
      let data = try #require(response.data).decode(as: TaskReadPayload.self)
      let row = try #require(store.snapshot(dispatchID: id))
      #expect(data.id == id)
      if action[0] == "return" || action[0] == "move" {
        let moving = action[0] == "move"
        if moving {
          let former = try #require(assignments[alias]?.surfaceID)
          #expect(throws: AgentDispatchStoreError.sourceMismatch) {
            try store.answerTask(id: id, caller: former, assignment: 1, outcome: .succeeded, summary: "late")
          }
          owners[alias] = action[2]
          assignments[alias] = bindings[action[2]]
          #expect(data.target == bindings[action[2]]?.target)
        }
        states[try #require(owners[alias])] = "working"
        #expect(data.status == .delivered && data.queueReason == nil)
        #expect(data.assignment == 2 && data.submission == nil)
        #expect(data.reason == (moving ? "Reassigned by the giver." : action[2]))
        await queue.flushAll()
        #expect(lines == [AgentDispatchPrompt.pointer(id: id, assignment: 2)])
        receipts.removeValue(forKey: alias)
        events.append([moving ? "moved" : "returned", alias])
      } else {
        #expect(data.facts == TaskFacts(head: "fixture", changedFiles: 1))
        #expect(data.submission == task.number)
        if action[0] != "inspect" {
          #expect(data.decision == .accepted)
          #expect(data.replayed == (action[0] == "repeat-accept"))
          if action[0] == "accept" { events.append(["accepted", alias]) }
          receipts[alias] = row
        }
      }
      assignments[alias]?.task = row.binding?.task
    }
  }

  private func performNotice(_ action: [String], as role: String, store: AgentDispatchStore) async throws {
    switch (action.first, action.count) {
    case ("notice", 2) where role == "driver":
      let notice = try #require(notices[action[1]])
      let queue = try #require(messages?.queue)
      var lines: [String] = []
      queue.attempt = {
        lines.append($0.text)
        return .delivered
      }
      queue.offerNotice(notice)
      await queue.flushAll()
      #expect(lines == [InboxPointer.line([notice.item.id])])
      events.append(["inbox.delivered", action[1]])
    case ("read-notice", 2):
      let alias = action[1]
      let notice = try #require(notices[alias])
      let database = try #require(store.coordination)
      let agent = try #require(bindings[role]?.agentID)
      #expect(notice.recipient == agent)
      let item = try #require(try database.unreadInbox(for: agent).first)
      #expect(item.id == notice.item.id && item.task?.id == ids[alias])
      #expect(item.state == (item.wake ? .delivered : .queued))
      let receipt = try #require(try database.readInbox(id: item.id, for: agent))
      #expect(receipt.body == notice.body)
      events.append(["inbox.read", alias])
    default: throw Failure.malformed(action)
    }
  }

  func perform(_ action: [String], as role: String) async throws {
    tick += 1
    let store = try #require(store)
    switch (action.first, action.count) {
    case ("state", 2):
      guard ["idle", "working", "permission", "error", "done", "background"].contains(action[1]) else {
        throw Failure.malformed(action)
      }
      states[role] = action[1]
    case ("draft", 2):
      states[role] = "draft"
    case ("exit", 1):
      // The stub exits without a session end; its pane stays with a shell.
      try await lose(role, closing: false)
      states[role] = nil
    case ("close", 2) where role == "driver":
      try await lose(action[1], closing: true)
      states[action[1]] = nil
    case ("resume", 2) where role == "driver":
      try resume(action[1])
    case ("list", 1):
      #expect(bindings[role] != nil)
    case ("message", 5):
      let alias = action[1]
      let target = action[2]
      try #require(role == "driver" && messageIDs[alias] == nil)
      let messages = try #require(messages)
      let response = try await messages.send(action[3], to: target, states: states)
      let payload = try #require(response.data).decode(as: MessageCommandPayload.self)
      #expect(payload.status.rawValue == action[4])
      #expect(payload.sender == "outside Prowl")
      #expect(payload.deliveryMode == .inline)
      #expect(payload.target.pane.id == messages.targets[target]?.paneID)
      try #require(!messageIDs.values.contains(payload.messageID))
      messageIDs[alias] = payload.messageID
      expectedLines[alias] = "[Prowl] outside Prowl: " + action[3].replacingOccurrences(of: "\n", with: " ⏎ ")
      if payload.status == .queued {
        held.append(alias)
        events.append(["message.held", alias])
        await messages.queue.flushAll()
        #expect(messages.lines.isEmpty)
      } else {
        try checkDelivery(alias, to: target, messages: messages)
      }
    case ("arrives", 2):
      let alias = action[1]
      let messages = try #require(messages)
      try #require(held.first == alias)
      messages.states = states
      await messages.queue.flushAll()
      try checkDelivery(alias, to: role, messages: messages)
      held.removeFirst()
      events.append(["message.delivered", alias])
    case ("notice", 2), ("read-notice", 2):
      try await performNotice(action, as: role, store: store)
    case ("oversize", 2):
      let messages = try #require(messages)
      let response = try await messages.send(String(repeating: "x", count: 4001), to: action[1], states: states)
      #expect(response.error?.code == CLIErrorCode.invalidArgument)
      #expect(messages.lines.isEmpty)
    case ("move", 3), ("holder-gone", 2), ("inspect", 2), ("return", 3), ("accept", 2), ("repeat-accept", 2),
      ("unauthorized", 2), ("stale", 2), ("move-to-giver", 2):
      try await review(action, as: role, store: store)
    case ("wait", 2):
      try #require(receipts[action[1]] != nil)
      try await wait(action[1])
    default:
      try await performTask(action, as: role, store: store)
    }
    try check()
  }

  func checkDelivery(_ alias: String, to role: String, messages: ScenarioMessages) throws {
    try #require(messages.lines.count == 1)
    let (target, text) = messages.lines.removeFirst()
    #expect(target == role)
    #expect(text == expectedLines[alias])
    let state = try #require(states[role])
    #expect(scenario.scripts[role]?[text] == [["state", state]])
  }

  func play(quitAfter: Int?) async throws {
    defer {
      messages = nil
      store = nil
      try? FileManager.default.removeItem(at: root)
    }
    try #require(scenario.version == 2)
    try #require(bindings.count == scenario.roles.count)
    try open()
    for step in scenario.steps {
      guard step.count == 2, let actions = scenario.scripts[step[0]]?[step[1]] else {
        throw Failure.malformed(step)
      }
      try #require(!actions.isEmpty)
      let before = events.count
      for action in actions {
        try await perform(action, as: step[0])
      }
      try #require(events.count - before <= 1)
      if events.count == quitAfter { break }
    }
    #expect(events == Array(scenario.events.prefix(quitAfter ?? scenario.events.count)))
    if quitAfter == nil {
      #expect(waits == Set(scenario.receipts.keys))
      #expect(Set(receipts.keys) == waits)
      for (alias, receipt) in receipts {
        guard case .completed(_, _, let text, _, _) = receipt.record else { throw Failure.malformed([alias]) }
        #expect(text == scenario.receipts[alias])
      }
    }
    try closeAndCheckLog()
    recovered = true
    try open()
    let prefix = scenario.events.prefix(events.count)
    let dropped = held
    held.removeAll()
    try check()
    for event in prefix where event.first == "bound" {
      try #require(event.count == 2)
      let alias = event[1]
      if receipts[alias] == nil, interrupted[alias] == nil {
        interrupted[alias] = .restart
        events.append(["interrupted", alias])
        let id = try #require(ids[alias])
        #expect(store?.snapshot(dispatchID: id)?.record.state == .interrupted)
      }
      try await wait(alias)
      try check()
    }
    for alias in dropped { events.append(["message.dropped", alias]) }
    try closeAndCheckLog()
  }
}

extension CoordinationMachineTests {
  @MainActor
  @Test func replayAndRestartAfterEveryWrite() async throws {
    for file in try Scenario.files() {
      let scenario = try JSONDecoder().decode(Scenario.self, from: Data(contentsOf: file))
      try #require(!scenario.events.isEmpty)
      if scenario.trace == "questions" {
        for count in 1...scenario.events.count {
          let trace = QuestionTrace(worker: fixtureBinding("worker"))
          try await trace.play(steps: scenario.steps, events: Array(scenario.events.prefix(count)))
        }
        continue
      }
      if scenario.trace == "nudges" {
        for count in 1...scenario.events.count {
          try NudgeTrace.play(roles: scenario.roles, steps: scenario.steps, events: scenario.events, count: count)
        }
        continue
      }
      if scenario.trace == "mission" {
        for count in 1...scenario.events.count {
          try await MissionTrace.play(
            role: #require(scenario.roles.first), steps: scenario.steps, events: scenario.events, count: count,
            summary: scenario.summary)
        }
        continue
      }
      #if DEBUG
        if let stops = scenario.deliveryStops {
          try await InboxTrace(scenario, binding: fixtureBinding("worker")).play(prefix: nil)
          for prefix in 1...scenario.events.count {
            try await InboxTrace(scenario, binding: fixtureBinding("worker")).play(prefix: prefix)
          }
          for name in stops {
            let stage = try #require(InboxCheckpoint.Stage(rawValue: name))
            try await InboxTrace(scenario, binding: fixtureBinding("worker")).play(prefix: 1, stop: stage)
          }
          continue
        }
      #endif
      try await CoordinationHarness(scenario, launch: fixtureBinding).play(quitAfter: nil)
      for prefix in 1...scenario.events.count {
        try await CoordinationHarness(scenario, launch: fixtureBinding).play(quitAfter: prefix)
      }
    }
  }
}

/// Only input readiness and the physical paste are fakes. The handler and queue share
/// the same store as dispatches. A trace advances the queue explicitly on an answer.
@MainActor
private final class ScenarioMessages {
  let queue: HeldMessageQueue
  let targets: [String: TabResolvedTarget]
  var states: [String: String] = [:]
  var lines: [(String, String)] = []

  init(store: CoordinationStore, bindings: [String: AgentDispatchBinding]) {
    queue = HeldMessageQueue(store: store, clock: TestClock(), collect: {})
    targets = bindings.mapValues { binding in
      TabResolvedTarget(
        worktreeID: "wt", worktreeName: "main", worktreePath: "/repo", worktreeRootPath: "/repo",
        worktreeKind: "git", tabID: UUID().uuidString, tabTitle: "Worker", tabSelected: true,
        paneID: binding.surfaceID.uuidString, paneTitle: "Worker", paneCWD: "/repo", paneFocused: true)
    }
  }

  private func role(_ target: TabResolvedTarget) -> String? {
    targets.first { $0.value.paneID == target.paneID }?.key
  }

  private lazy var handler = MessageCommandHandler(
    queue: queue,
    resolveTarget: { [unowned self] pane in
      guard let target = targets.values.first(where: { $0.paneID == pane }) else {
        return .failure(.notFound("No such pane."))
      }
      return .success(target)
    },
    readiness: { [unowned self] target, _ in
      guard let name = role(target) else { return .gone }
      switch states[name] {
      case "permission": return .blocked(state: "blocked.permission")
      case "draft": return .inputRefused(AgentInputRefusal("draft", details: .init(reason: .draft)))
      case "idle", "working": return .ready
      default: return .noAgent
      }
    },
    deliver: { [unowned self] target, text, paste, isLive in
      paste.didInsert()
      guard isLive() else { return .notSubmitted }
      lines.append((role(target) ?? "", text))
      return .submitted(replacedDraft: nil)
    })

  func hold(id: String, target: String, store: AgentDispatchStore, states: [String: String]) throws {
    self.states = states
    _ = handler
    queue.tasks = store
    let pane = try #require(targets[target]?.paneID)
    try queue.enqueue(
      .init(id: id, sender: "driver", target: pane, text: AgentDispatchPrompt.pointer(id: id), isTask: true))
  }

  func send(_ text: String, to role: String, states: [String: String]) async throws -> CommandResponse {
    self.states = states
    let pane = try #require(targets[role]?.paneID)
    return await handler.handle(envelope: .init(output: .json, command: .message(.init(pane: pane, text: text))))
  }
}

#if DEBUG
  /// Reopen a real store at each write. The keyboard and the pane location on
  /// the second launch stand in for the stub and its confirmed session.
  @MainActor
  private final class InboxTrace {
    let scenario: Scenario
    let binding: AgentDispatchBinding
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var ids: [String: String] = [:]
    var bodies: [String: String] = [:]
    let worker = "worker"

    init(_ scenario: Scenario, binding: AgentDispatchBinding) {
      self.scenario = scenario
      self.binding = binding
    }

    func play(prefix: Int?, stop: InboxCheckpoint.Stage? = nil) async throws {
      defer { try? FileManager.default.removeItem(at: root) }
      let events = Array(scenario.events.prefix(prefix ?? scenario.events.count))
      let stage = stop ?? events.last.flatMap { InboxCheckpoint.Stage(rawValue: String($0[0].dropFirst(6))) }
      let count = events.filter { $0.first == events.last?.first }.count
      let checkpoint = prefix == nil ? nil : stage.map { InboxCheckpoint($0, count: count) }
      try await drive(events, checkpoint: checkpoint)
      let store = try CoordinationStore(baseDirectory: root)
      #expect(store.inboxOwner(at: binding.surfaceID) == nil)
      let unread = try store.unreadInbox(for: worker)
      let pane = UUID()
      let queue = HeldMessageQueue(store: store, clock: TestClock(), collect: {})
      var lines: [String] = []
      queue.attempt = { message in
        lines.append(message.text)
        return .delivered
      }
      try queue.restoreInbox(worker, at: pane, moved: [])
      #expect(store.inboxOwner(at: pane) == worker)
      await queue.flushAll()
      #expect(lines == (unread.isEmpty ? [] : [InboxPointer.line(unread.map(\.id))]))
      for (alias, id) in ids {
        for _ in 0..<2 {
          let result = try #require(try store.readInbox(id: id, for: worker))
          #expect(result.body == bodies[alias])
          #expect(result.item.id == id && result.item.state == .read)
        }
        #expect(
          try store.database.run("SELECT record_id FROM events WHERE kind='inbox.read' AND record_id=?", [id]) == [[id]]
        )
      }
      #expect(try store.unreadInbox(for: worker).isEmpty)
    }

    func drive(_ events: [[String]], checkpoint: InboxCheckpoint?) async throws {
      let store = try CoordinationStore(baseDirectory: root)
      let messages = ScenarioMessages(store: store, bindings: [worker: binding])
      let pane = binding.surfaceID.uuidString
      store.locateInbox(agentID: worker, at: binding.surfaceID)
      messages.queue.checkpoint = checkpoint
      var state = "working"
      for step in scenario.steps {
        switch step[0] {
        case "forge":
          #expect(try store.readInbox(id: step[1], for: worker) == nil)
          messages.queue.targetChanged(pane, state: .working)
        case "message":
          let response = try await messages.send(step[2], to: worker, states: [worker: state])
          let receipt = try #require(response.data).decode(as: MessageCommandPayload.self)
          let alias = step[1]
          ids[alias] = receipt.messageID
          bodies[alias] = step[2]
          #expect(receipt.deliveryMode == .inbox)
          if checkpoint?.paused != true { #expect(receipt.status.rawValue == step[3]) }
          if receipt.status == .delivered {
            #expect(messages.lines.map(\.1) == [InboxPointer.line([receipt.messageID])])
          } else {
            #expect(messages.lines.isEmpty)
          }
        case "permission", "draft": state = step[0]
        case "read":
          let id = try #require(ids[step[1]])
          #expect(try store.readInbox(id: id, for: worker)?.body == bodies[step[1]])
        case "end", "release":
          state = "idle"
          messages.states = [worker: state]
          if step[0] == "end" { messages.queue.targetChanged(pane, state: .done) }
          await messages.queue.flushAll()
          let keys = try step.dropFirst().map { try #require(ids[$0]) }
          #expect(messages.lines.map(\.1) == [InboxPointer.line(keys)])
        default: throw CoordinationHarness.Failure.malformed(step)
        }
        messages.lines.removeAll()
        let rows = try store.database.run("SELECT kind, record_id FROM events ORDER BY sequence")
        let expected = try events.prefix(rows.count).map { pair in [pair[0], try #require(ids[pair[1]])] }
        try #require(rows == expected)
        if rows.count == events.count { return }
      }
      Issue.record("Missing inbox transition")
    }
  }
#endif
