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
  let version: Int
  let roles: [String]
  let scripts: [String: [String: [[String]]]]
  let steps: [[String]]
  let events: [[String]]
  let receipts: [String: String]

  static func files() throws -> [URL] {
    let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appending(path: "Fixtures/Coordination")
    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      .filter { $0.pathExtension == "json" }
    let names = Set(files.map { $0.deletingPathExtension().lastPathComponent })
    try #require(
      names.isSuperset(of: [
        "delivery-states", "two-workers", "message-states", "two-tasks", "task-and-workflow", "adjudicate",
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
  let bindings: [String: AgentDispatchBinding]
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
  var waits: Set<String> = []
  var tick = 0
  var recovered = false

  init(_ scenario: Scenario, launch: (String) -> AgentDispatchBinding) {
    self.scenario = scenario
    bindings = scenario.roles.reduce(into: [:]) { $0[$1] = launch($1) }
    for role in scenario.roles { states[role] = "idle" }
  }

  func open() throws {
    store = AgentDispatchStore(
      coordination: try CoordinationStore(baseDirectory: root),
      now: { [unowned self] in Date(timeIntervalSinceReferenceDate: Double(tick)) },
      coalescingClock: YieldingClock())
    messages = ScenarioMessages(store: try #require(store?.coordination), bindings: bindings)
  }

  func check() throws {
    let store = try #require(store)
    let database = try #require(store.coordination)
    #expect(Set(ids.values).count == ids.count)
    if !recovered { #expect(events == Array(scenario.events.prefix(events.count))) }
    #expect(try database.heldMessages().map(\.id) == held.compactMap { messageIDs[$0] })
    for (alias, id) in ids {
      let role = try #require(owners[alias])
      let row = try #require(try database.dispatch(id: id))
      let binding = try #require(bindings[role])
      #expect(row.binding == assignments[alias])
      #expect(store.snapshot(dispatchID: id) == row)
      let pending =
        row.binding?.purpose == .workflowStep
        ? store.pendingSnapshot(surfaceID: binding.surfaceID, purpose: .workflowStep)
        : store.pendingDispatches(surfaceID: binding.surfaceID).first { $0.record.id == id }
      if let receipt = receipts[alias] {
        #expect(receipt == row)
        #expect(pending == nil)
      } else if recovered {
        #expect(row.record.state == .interrupted)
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
    let expected = try events.map { pair in
      if pair[0].hasPrefix("message.") {
        return [pair[0], try #require(messageIDs[pair[1]])]
      }
      return ["dispatch." + pair[0], try #require(ids[pair[1]])]
    }
    #expect(rows == expected)
  }

  func wait(_ alias: String) async throws {
    let store = try #require(store)
    let role = try #require(owners[alias])
    let id = try #require(ids[alias])
    let handler = AgentWaitCommandHandler(
      observeDispatch: { key in
        do { return .success(try store.observe(dispatchID: key)) } catch { return .failure(.notFound) }
      },
      revalidateDispatch: { store.revalidate($0) })
    let response = await handler.handle(
      envelope: .init(output: .json, command: .agentsWait(.init(mode: .dispatch, dispatchID: id, timeoutSeconds: 1))))
    if receipts[alias] == nil {
      #expect(response.error?.code == CLIErrorCode.dispatchInterrupted)
      let details = try #require(response.error?.details).decode(as: AgentWaitErrorDetails.self)
      guard case .dispatch(let value) = details else { throw Failure.malformed([alias]) }
      #expect(value.record.id == id)
      #expect(value.record.state == .interrupted)
      #expect(value.target == bindings[role]?.target)
    } else {
      let result = try #require(response.data).decode(as: AgentWaitCommandPayload.self)
      guard case .dispatch(let value) = result else { throw Failure.malformed([alias]) }
      #expect(value.receipt.id == id)
      guard case .completed(_, _, let summary, _, _) = receipts[alias]?.record else { throw Failure.malformed([alias]) }
      #expect(value.receipt.summary == summary)
      #expect(value.target == bindings[role]?.target)
    }
    waits.insert(alias)
  }

  private func performTask(_ action: [String], as role: String, store: AgentDispatchStore) async throws {
    switch (action.first, action.count) {
    case ("dispatch", 4), ("hold", 4), ("workflow", 2):
      let alias = action[1]
      let workflow = action[0] == "workflow"
      let target = workflow ? role : action[2]
      var binding = try #require(bindings[target])
      try #require(ids[alias] == nil)
      if workflow { binding.purpose = .workflowStep }
      let id = try store.issue(taskBody: workflow ? nil : action[3]).record.id
      let actor = bindings[role].map { "pane:" + $0.surfaceID.uuidString } ?? role
      try CoordinationStore.$actor.withValue(actor) { try store.bind(dispatchID: id, binding: binding) }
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
      let version = try #require(assignments[alias]?.task?.assignment)
      let result = try store.answerTask(
        id: id, caller: binding.surfaceID, assignment: version,
        outcome: .succeeded, summary: summary, facts: .init(head: "fixture", changedFiles: 1))
      #expect(result.snapshot.binding?.task?.number == version)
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
          states[action[2]] = "working"
          #expect(data.target == bindings[action[2]]?.target)
        }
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
          #expect(data.decision == .accepted && data.submission == 2)
          #expect(data.replayed == (action[0] == "repeat-accept"))
          if action[0] == "accept" { events.append(["accepted", alias]) }
          receipts[alias] = row
        }
      }
      assignments[alias]?.task = row.binding?.task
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
      let binding = try #require(bindings[role])
      store.surfaceClosed(surfaceID: binding.surfaceID)
      states[role] = nil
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
    case ("oversize", 2):
      let messages = try #require(messages)
      let response = try await messages.send(String(repeating: "x", count: 4001), to: action[1], states: states)
      #expect(response.error?.code == CLIErrorCode.invalidArgument)
      #expect(messages.lines.isEmpty)
    case ("close", 2):
      let target = try #require(bindings[action[1]])
      store.surfaceClosed(surfaceID: target.surfaceID)
      states[action[1]] = nil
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
      if receipts[alias] == nil {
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
    queue = HeldMessageQueue(store: store, clock: TestClock())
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
    deliver: { [unowned self] target, text, _, isLive in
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
