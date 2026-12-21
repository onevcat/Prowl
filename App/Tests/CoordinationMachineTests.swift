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
    try #require(names.isSuperset(of: ["delivery-states", "two-workers"]))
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
  }

  func check() throws {
    let store = try #require(store)
    let database = try #require(store.coordination)
    #expect(Set(ids.values).count == ids.count)
    if !recovered { #expect(events == Array(scenario.events.prefix(events.count))) }
    var owners = Set<UUID>()
    for (role, id) in ids {
      let row = try #require(try database.dispatch(id: id))
      let binding = try #require(bindings[role])
      #expect(row.binding == binding)
      #expect(store.snapshot(dispatchID: id) == row)
      let pending = store.pendingSnapshot(surfaceID: binding.surfaceID)
      if let receipt = receipts[role] {
        #expect(receipt == row)
        #expect(pending == nil)
      } else if recovered {
        #expect(row.record.state == .interrupted)
        #expect(pending == nil)
        #expect(row.record.endsWait)
      } else {
        #expect(row.record.state == .pending)
        #expect(owners.insert(binding.surfaceID).inserted)
        #expect(pending == row)
      }
    }
  }

  func closeAndCheckLog() throws {
    store = nil
    let database = try CoordinationDatabase(directory: root.appending(path: "state"))
    let rows = try database.run("SELECT kind, record_id FROM events ORDER BY sequence")
    let expected = try events.map { pair in ["dispatch." + pair[0], try #require(ids[pair[1]])] }
    #expect(rows == expected)
  }

  func wait(_ role: String) async throws {
    let store = try #require(store)
    let id = try #require(ids[role])
    let handler = AgentWaitCommandHandler(
      observeDispatch: { key in
        do { return .success(try store.observe(dispatchID: key)) } catch { return .failure(.notFound) }
      },
      revalidateDispatch: { store.revalidate($0) })
    let response = await handler.handle(
      envelope: .init(output: .json, command: .agentsWait(.init(mode: .dispatch, dispatchID: id, timeoutSeconds: 1))))
    if receipts[role] == nil {
      #expect(response.error?.code == CLIErrorCode.dispatchInterrupted)
      let details = try #require(response.error?.details).decode(as: AgentWaitErrorDetails.self)
      guard case .dispatch(let value) = details else { throw Failure.malformed([role]) }
      #expect(value.record.id == id)
      #expect(value.record.state == .interrupted)
      #expect(value.target == bindings[role]?.target)
    } else {
      let result = try #require(response.data).decode(as: AgentWaitCommandPayload.self)
      guard case .dispatch(let value) = result else { throw Failure.malformed([role]) }
      #expect(value.receipt.id == id)
      #expect(value.receipt.summary == scenario.receipts[role])
      #expect(value.target == bindings[role]?.target)
    }
    waits.insert(role)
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
    case ("reject", 3):
      #expect(states[action[1]] == action[2])
      #expect(["permission", "draft"].contains(action[2]))
      #expect(ids[action[1]] == nil)
    case ("dispatch", 3):
      let target = action[1]
      let binding = try #require(bindings[target])
      try #require(states[target] == "idle")
      try #require(ids[target] == nil)
      let id = try store.issue().record.id
      try CoordinationStore.$actor.withValue(role) { try store.bind(dispatchID: id, binding: binding) }
      ids[target] = id
      events.append(["bound", target])
      try check()
      let input = try #require(scenario.scripts[target]?["[Prowl] " + action[2]])
      try #require(input == [["state", "working"]])
      try await perform(input[0], as: target)
    case ("complete", 2):
      try #require(states[role] == "working")
      let binding = try #require(bindings[role])
      let result = try store.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: action[1])
      #expect(!result.replayed)
      #expect(action[1] == scenario.receipts[role])
      receipts[role] = result.snapshot
      events.append(["completed", role])
      try check()
      let replay = try store.complete(surfaceID: binding.surfaceID, outcome: .succeeded, summary: action[1])
      #expect(replay.replayed)
      #expect(result.snapshot == replay.snapshot)
    case ("wait", 2):
      try #require(receipts[action[1]] != nil)
      try await wait(action[1])
    default:
      throw Failure.malformed(action)
    }
    try check()
  }

  func play(quitAfter: Int?) async throws {
    defer {
      store = nil
      try? FileManager.default.removeItem(at: root)
    }
    try #require(scenario.version == 1)
    try #require(bindings.count == scenario.roles.count)
    try open()
    for step in scenario.steps {
      guard step.count == 2, let actions = scenario.scripts[step[0]]?[step[1]] else {
        throw Failure.malformed(step)
      }
      try #require(!actions.isEmpty)
      try #require(actions.filter { ["dispatch", "complete"].contains($0.first ?? "") }.count <= 1)
      for action in actions {
        try await perform(action, as: step[0])
      }
      if events.count == quitAfter { break }
    }
    #expect(events == Array(scenario.events.prefix(quitAfter ?? scenario.events.count)))
    if quitAfter == nil {
      #expect(waits == Set(scenario.receipts.keys))
      #expect(Set(receipts.keys) == waits)
    }
    try closeAndCheckLog()
    recovered = true
    try open()
    try check()
    for event in scenario.events.prefix(events.count) where event.first == "bound" {
      try #require(event.count == 2)
      let role = event[1]
      if receipts[role] == nil {
        events.append(["interrupted", role])
        let id = try #require(ids[role])
        #expect(store?.snapshot(dispatchID: id)?.record.state == .interrupted)
      }
      try await wait(role)
      try check()
    }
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
