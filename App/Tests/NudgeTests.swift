import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// Agents that share one store. Each item arrives at once.
@MainActor
private struct NudgeFixture {
  let storage: CoordinationStore
  let store: AgentDispatchStore
  private let panes: [String: UUID]

  init(_ root: URL, agents: [String]) throws {
    storage = try CoordinationStore(baseDirectory: root)
    store = AgentDispatchStore(coordination: storage)
    panes = agents.reduce(into: [:]) { $0[$1] = UUID() }
    for (name, pane) in panes { storage.locateInbox(agentID: name, at: pane) }
    store.liveAgentID = { [weak storage] in storage?.inboxOwner(at: $0) }
  }

  func pane(_ name: String) throws -> UUID { try #require(panes[name]) }

  func give(_ giver: String, to holder: String, serves: String? = nil, notify: Bool = true) throws -> String {
    var binding = TaskAdjudicationTests.binding(holder, surfaceID: try pane(holder))
    binding.agentID = holder
    return try CoordinationStore.$actor.withValue("pane:" + pane(giver).uuidString) {
      let id = try store.issue(taskBody: "Review", serves: serves, notify: notify).record.id
      try store.bind(dispatchID: id, binding: binding)
      return id
    }
  }

  func finish(_ id: String, by holder: String) throws {
    _ = try store.answerTask(id: id, caller: pane(holder), assignment: 1, outcome: .succeeded, summary: "Done")
  }

  /// The items that the end of a turn made.
  func endTurn(
    _ agent: String, _ end: AgentTurnEnd = .finished, hasBackgroundWork: Bool = false,
    except waiting: Set<String> = []
  ) throws -> [TaskNotice] {
    var notices: [TaskNotice] = []
    storage.offerQuestion = { notices.append($0) }
    defer { storage.offerQuestion = { _ in } }
    try storage.turnEnded(for: agent, end, hasBackgroundWork: hasBackgroundWork, except: waiting)
    for notice in notices { try storage.markInboxDelivered(id: notice.item.id, for: notice.recipient) }
    return notices
  }

  func events(_ prefix: String) throws -> [[String]] {
    try storage.database.run(
      "SELECT kind, record_id FROM events WHERE kind LIKE ? ORDER BY sequence", [prefix + "%"])
  }
}

/// Plays the `nudges` scenario up to `count` events, then opens the store again.
@MainActor
enum NudgeTrace {
  static func play(roles: [String], steps: [[String]], events: [[String]], count: Int) throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var expected: [[String]] = []
    var ids: [String: String] = [:]
    var parties: [String: (giver: String, holder: String)] = [:]
    func log(_ storage: CoordinationStore) throws -> [[String]] {
      try storage.database.run(
        """
        SELECT kind, record_id FROM events WHERE kind LIKE 'task.%' OR kind LIKE 'question.%'
          OR kind IN ('dispatch.bound', 'dispatch.completed', 'dispatch.accepted') ORDER BY sequence
        """)
    }
    do {
      let agents = try NudgeFixture(root, agents: roles)
      for step in steps where expected.count < count {
        let start = expected.count
        switch step[0] {
        case "give":
          ids[step[1]] = try agents.give(step[2], to: step[3], serves: ids[step[4]])
          parties[step[1]] = (step[2], step[3])
          expected.append(["dispatch.bound", step[1]])
        case "submit":
          try agents.finish(#require(ids[step[1]]), by: #require(parties[step[1]]).holder)
          expected.append(["dispatch.completed", step[1]])
        case "accept":
          let input = TaskInput(action: .accept, id: try #require(ids[step[1]]), assignment: 1, submission: 1)
          _ = try agents.store.reviewTask(input, caller: agents.pane(#require(parties[step[1]]).giver))
          expected.append(["dispatch.accepted", step[1]])
        case "ask":
          ids[step[1]] = step[1]
          _ = try agents.storage.ask(
            id: step[1], from: (agents.pane(step[2]), step[2]), to: step[3], taskID: ids[step[4]], text: "Why?")
          expected.append(["question.asked", step[1]])
        case "message":
          let item = InboxItem(id: step[1], kind: .message, sender: step[2], wake: true)
          try agents.storage.enqueueInbox(item, for: step[3], body: "Hello")
        case "end":
          _ = try agents.endTurn(
            step[1], step[2] == "error" ? .failed : .finished, hasBackgroundWork: step[2] == "shell")
          expected += step.dropFirst(3).map { $0.components(separatedBy: " ") }
        default: Issue.record("Unexpected step \(step)")
        }
        #expect(
          expected[start...].map { [$0[0].replacingOccurrences(of: "dispatch.", with: ""), $0[1]] }
            == Array(events[start..<min(expected.count, events.count)]), "\(step)")
        #expect(try log(agents.storage) == expected.map { [$0[0], ids[$0[1]] ?? ""] }, "\(step)")
      }
      #expect(expected.count >= count)
    }
    let storage = try CoordinationStore(baseDirectory: root)
    #expect(try log(storage) == expected.map { [$0[0], ids[$0[1]] ?? ""] })
    // A restart interrupts the held tasks. Only the owner of an open question or submission owes a step.
    for role in roles where role != "top" { try storage.turnEnded(for: role) }
    #expect(try log(storage).dropFirst(expected.count).allSatisfy { $0[0] != "task.turn_failed" })
  }
}

/// `top` gives tasks to `lead`, and `lead` gives tasks to `a` and `b`.
@MainActor
struct NudgeTests {
  private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  private let agents: NudgeFixture
  private var storage: CoordinationStore { agents.storage }

  init() throws {
    agents = try NudgeFixture(root, agents: ["top", "lead", "a", "b"])
  }

  private func summary(_ notices: [TaskNotice]) -> [String] {
    notices.map { "\($0.recipient) \($0.item.kind.rawValue) \($0.item.task?.id ?? $0.item.question?.id ?? "")" }
  }

  @Test func aHeldTaskGetsOneNudgeAndThenOneReport() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let task = try agents.give("top", to: "lead")
    let nudge = try agents.endTurn("lead")
    #expect(summary(nudge) == ["lead reminder \(task)"])
    #expect(nudge.first?.body.contains("prowl task done \(task) --assignment 1") == true)
    #expect(try agents.endTurn("lead", .interrupted).isEmpty)
    let report = try agents.endTurn("lead")
    #expect(summary(report) == ["top no_action \(task)"])
    #expect(report.first?.item.task == .init(id: task, assignment: 1, submission: nil))
    #expect(report.first?.body.contains("prowl task cancel \(task) --assignment 1") == true)
    #expect(report.first?.body.contains("prowl task move \(task) --assignment 1 --to <pane>\n") == true)
    #expect(try agents.endTurn("lead").isEmpty)
    #expect(try agents.events("task.") == [["task.nudged", task], ["task.no_action", task]])

    #expect(try storage.unreadInbox(for: "lead").count == 1)
    #expect(try storage.unreadInbox(for: "top", forDelivery: true).count == 1)
    try agents.finish(task, by: "lead")
    #expect(try storage.unreadInbox(for: "lead").isEmpty)
    #expect(try storage.unreadInbox(for: "top", forDelivery: true).map(\.kind) == [.submission])
  }

  @Test func aNudgeThatDidNotArriveMakesNoReport() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    _ = try agents.give("top", to: "lead")
    try storage.turnEnded(for: "lead")
    try storage.turnEnded(for: "lead")
    #expect(try storage.unreadInbox(for: "lead").map(\.kind) == [.reminder])
    #expect(try storage.unreadInbox(for: "top").isEmpty)
  }

  @Test func aReturnedTaskStartsTheRuleAgain() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let task = try agents.give("lead", to: "a")
    _ = try agents.endTurn("a")
    try agents.finish(task, by: "a")
    #expect(try agents.endTurn("a").isEmpty)
    let redo = TaskInput(action: .return, id: task, assignment: 1, submission: 1, reason: "redo")
    _ = try agents.store.reviewTask(redo, caller: agents.pane("lead"), checkReturn: { _ in })
    let second = try agents.endTurn("a")
    #expect(summary(second) == ["a reminder \(task)"])
    #expect(second.first?.item.task?.assignment == 2)
  }

  @Test func aTaskWithoutNotifyGetsNoNudgeButExcusesItsParent() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let parent = try agents.give("top", to: "lead")
    let child = try agents.give("lead", to: "a", serves: parent, notify: false)
    for _ in 0..<2 { #expect(try agents.endTurn("a").isEmpty) }
    #expect(try agents.endTurn("lead").isEmpty)
    try agents.finish(child, by: "a")
    #expect(summary(try agents.endTurn("lead")) == ["lead reminder \(parent)"])
  }

  @Test func aSubmissionGetsANudgeWhileADifferentWorkerExcusesTheParent() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let parent = try agents.give("top", to: "lead")
    let first = try agents.give("lead", to: "a", serves: parent)
    _ = try agents.give("lead", to: "b", serves: parent)
    #expect(try agents.endTurn("lead").isEmpty)
    try agents.finish(first, by: "a")
    // A background job excuses only held tasks.
    let nudge = try agents.endTurn("lead", hasBackgroundWork: true)
    #expect(summary(nudge) == ["lead reminder \(first)"])
    #expect(nudge.first?.item.task?.submission == 1)
    #expect(nudge.first?.body.contains("prowl task accept \(first) --assignment 1 --submission 1") == true)
    let report = try agents.endTurn("lead")
    #expect(summary(report) == ["top no_action \(parent)"])
    #expect(report.first?.body.contains("submission of task \(first)") == true)
    #expect(try agents.endTurn("lead").isEmpty)
  }

  /// The report waited behind a draft of `top` while `lead` accepted the work.
  @Test func aReportDoesNotWakeAfterTheDecision() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let parent = try agents.give("top", to: "lead")
    let first = try agents.give("lead", to: "a", serves: parent)
    _ = try agents.give("lead", to: "b", serves: parent)
    try agents.finish(first, by: "a")
    let reminder = try #require(try agents.endTurn("lead").first)
    let current = try #require(try storage.readInbox(id: reminder.item.id, for: "lead"))
    #expect(current.body == reminder.body && current.item.historical == nil)
    let report = try #require(try agents.endTurn("lead").first?.item)
    #expect(report.task == .init(id: parent, assignment: 1, submission: nil))
    #expect(report.undecided == .init(id: first, assignment: 1, submission: 1))
    #expect(try storage.unreadInbox(for: "top", forDelivery: true).map(\.id) == [report.id])
    let accept = TaskInput(action: .accept, id: first, assignment: 1, submission: 1)
    _ = try agents.store.reviewTask(accept, caller: agents.pane("lead"))
    let stale = try #require(try storage.readInbox(id: reminder.item.id, for: "lead"))
    #expect(stale.item.historical == true && stale.body.contains("Done"))
    #expect(!stale.body.contains("prowl task accept"))
    #expect(try storage.unreadInbox(for: "top", forDelivery: true).isEmpty)
    #expect(try storage.unreadInbox(for: "top").map(\.id) == [report.id])
    #expect(try storage.readInbox(id: report.id, for: "top")?.item.state == .read)
  }

  /// A person started `lead`, so no agent is above it.
  @Test func aSubmissionWithNoPartyAboveEndsWithNoNotice() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let task = try agents.give("lead", to: "a")
    try agents.finish(task, by: "a")
    #expect(summary(try agents.endTurn("lead")) == ["lead reminder \(task)"])
    for _ in 0..<2 { #expect(try agents.endTurn("lead").isEmpty) }
    #expect(try agents.events("task.") == [["task.nudged", task], ["task.no_action", task]])
    for name in ["top", "a", "b"] { #expect(try storage.unreadInbox(for: name).isEmpty) }
  }

  @Test func onlyTheTaskWithoutDelegatedWorkGetsANudge() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try agents.give("top", to: "lead")
    let second = try agents.give("top", to: "lead")
    _ = try agents.give("lead", to: "a", serves: first)
    #expect(summary(try agents.endTurn("lead")) == ["lead reminder \(second)"])
  }

  @Test func anOpenQuestionExcusesItsTaskAndItsSubmission() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let held = try agents.give("top", to: "lead")
    let given = try agents.give("lead", to: "a")
    try agents.finish(given, by: "a")
    #expect(try agents.endTurn("lead").count == 2)
    for (id, task) in [("q1", held), ("q2", given)] {
      _ = try storage.ask(id: id, from: (agents.pane("lead"), "Lead"), to: "b", taskID: task, text: "Why?")
    }
    for _ in 0..<2 { #expect(try agents.endTurn("lead").isEmpty) }
    // The receiver owes the answers now.
    #expect(summary(try agents.endTurn("b")) == ["b reminder q1", "b reminder q2"])
    // `given` serves `held`, so q2 excuses both. Thus q2 ends first.
    _ = try storage.replyToQuestion(id: "q2", by: "b", sender: "B", text: "Because")
    #expect(summary(try agents.endTurn("lead")) == ["lead reminder \(given)"])
    #expect(summary(try agents.endTurn("b")) == ["lead no_answer q1"])
    #expect(summary(try agents.endTurn("lead")) == ["lead reminder \(held)"])
    #expect(summary(try agents.endTurn("lead")) == ["top no_action \(held)"])
  }

  /// `lead` cannot finish its task before it gets the answer about the work that serves it.
  @Test func anOpenQuestionAboutASubmissionExcusesTheTaskThatItServes() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let parent = try agents.give("top", to: "lead")
    let other = try agents.give("top", to: "lead")
    let given = try agents.give("lead", to: "a", serves: parent)
    try agents.finish(given, by: "a")
    _ = try storage.ask(id: "q", from: (agents.pane("lead"), "Lead"), to: "top", taskID: given, text: "Why?")
    #expect(summary(try agents.endTurn("lead")) == ["lead reminder \(other)"])
    #expect(summary(try agents.endTurn("lead")) == ["top no_action \(other)"])
    #expect(try agents.endTurn("lead", .failed).map(\.item.task?.id) == [other])

    _ = try storage.replyToQuestion(id: "q", by: "top", sender: "Top", text: "Because")
    #expect(summary(try agents.endTurn("lead")) == ["lead reminder \(given)", "lead reminder \(parent)"])
  }

  /// Only the agent that asked waits for the answer.
  @Test func aQuestionOfADifferentAgentDoesNotExcuseTheParent() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let parent = try agents.give("top", to: "lead")
    let given = try agents.give("lead", to: "a", serves: parent)
    try agents.finish(given, by: "a")
    _ = try storage.ask(id: "q", from: (agents.pane("a"), "A"), to: "b", taskID: given, text: "Why?")
    #expect(summary(try agents.endTurn("lead")) == ["lead reminder \(given)", "lead reminder \(parent)"])
  }

  @Test func aBackgroundJobExcusesHeldTasksUntilItEnds() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let task = try agents.give("top", to: "lead")
    for _ in 0..<2 { #expect(try agents.endTurn("lead", hasBackgroundWork: true).isEmpty) }
    #expect(summary(try agents.endTurn("lead")) == ["lead reminder \(task)"])
    #expect(try agents.endTurn("lead", hasBackgroundWork: true).isEmpty)
    #expect(summary(try agents.endTurn("lead")) == ["lead reminder \(task)"])
    #expect(summary(try agents.endTurn("lead")) == ["top no_action \(task)"])
  }

  /// A person stopped the job, or it ended with no new turn. Nothing else would wake the agent.
  @Test func anAgentThatSettlesGetsOnlyTheFirstNudgeForItsWork() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let task = try agents.give("top", to: "lead")
    let given = try agents.give("lead", to: "a")
    #expect(try agents.endTurn("lead", hasBackgroundWork: true).isEmpty)
    try agents.finish(given, by: "a")
    _ = try storage.ask(id: "q", from: (agents.pane("b"), "B"), to: "lead", taskID: nil, text: "Why?")
    #expect(summary(try agents.endTurn("lead", .settled)) == ["lead reminder \(given)", "lead reminder \(task)"])
    // No turn ran after the nudges.
    #expect(try agents.endTurn("lead", .settled).isEmpty)
    #expect(summary(try agents.endTurn("lead")) == ["lead reminder q", "top no_action \(task)"])
  }

  /// The runtime starts one more turn for an item that the agent did not see.
  @Test func aTurnWithAnUnseenItemMovesOnlyTheOtherQuestions() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    _ = try agents.give("top", to: "lead")
    try agents.finish(try agents.give("lead", to: "a"), by: "a")
    for id in ["q1", "q2"] {
      _ = try storage.ask(id: id, from: (agents.pane("b"), "B"), to: "lead", taskID: nil, text: "Why?")
    }
    #expect(summary(try agents.endTurn("lead", except: ["q2"])) == ["lead reminder q1"])
    #expect(try agents.events("task.").isEmpty)
    #expect(try agents.endTurn("lead").count == 4)
  }

  @Test func anExcuseStartsTheRuleAgainAlsoWithAnUnseenItem() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let task = try agents.give("top", to: "lead")
    _ = try agents.endTurn("lead")
    #expect(try agents.endTurn("lead", hasBackgroundWork: true, except: ["m"]).isEmpty)
    // A person stopped the job.
    #expect(summary(try agents.endTurn("lead", .settled)) == ["lead reminder \(task)"])
    // The wait for an answer starts and ends while an item is unread.
    _ = try storage.ask(id: "q", from: (agents.pane("lead"), "Lead"), to: "b", taskID: task, text: "Why?")
    #expect(try agents.endTurn("lead", except: ["m"]).isEmpty)
    _ = try storage.replyToQuestion(id: "q", by: "b", sender: "B", text: "Because")
    #expect(try agents.endTurn("lead", except: ["m"]).isEmpty)
    #expect(summary(try agents.endTurn("lead")) == ["lead reminder \(task)"])
    #expect(summary(try agents.endTurn("lead")) == ["top no_action \(task)"])
  }

  /// A person has a draft in the pane, so the line of an item waits in the queue.
  @Test func anExcuseStartsTheRuleAgainAlsoWithALineOnItsWay() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    _ = try agents.give("top", to: "lead")
    let pane = try hookedPane("lead")
    pane.hook("1")
    await pane.queue.flushAll()
    pane.queue.attempt = { _ in .hold }
    let item = InboxItem(id: "m", kind: .message, sender: "Top", wake: true)
    try storage.enqueueInbox(item, for: "lead", body: "Hello")
    pane.queue.offerNotice(.init(recipient: "lead", item: item, body: "Hello"))
    pane.hook("2", hasJob: true)
    pane.queue.attempt = { _ in .delivered }
    await pane.queue.flushAll()
    pane.hook("3")
    #expect(try agents.events("task.").map { $0[0] } == ["task.nudged", "task.nudged"])
  }

  /// The display settles before Prowl gets the hook of the turn that follows the job.
  @Test func theTurnAfterAJobDoesNotCountBeforeTheNudgeArrives() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    _ = try agents.give("top", to: "lead")
    let pane = try hookedPane("lead")
    pane.display(.working)
    pane.hook("1", hasJob: true)
    #expect(try agents.events("task.").isEmpty)
    let started = Date.now
    pane.display(.done)
    pane.hook("2", startedAt: started)
    #expect(try agents.events("task.").map { $0[0] } == ["task.nudged"])
    await pane.queue.flushAll()
    // The same hook after the nudge arrived is also too old.
    pane.hook("3", startedAt: started)
    #expect(try agents.events("task.").map { $0[0] } == ["task.nudged"])
    pane.display(.working)
    pane.hook("4")
    #expect(try agents.events("task.").map { $0[0] } == ["task.nudged", "task.no_action"])
  }

  @Test func aRuntimeErrorUsesNoNudgeAndMakesOneReport() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let task = try agents.give("top", to: "lead")
    let other = try agents.give("lead", to: "a")
    try agents.finish(other, by: "a")
    #expect(try agents.endTurn("lead", .failed, hasBackgroundWork: true).isEmpty)
    let report = try agents.endTurn("lead", .failed)
    #expect(summary(report) == ["top no_action \(task)"])
    #expect(report.first?.body.contains("error") == true)
    #expect(try agents.endTurn("lead", .failed).isEmpty)
    #expect(summary(try agents.endTurn("lead")) == ["lead reminder \(other)", "lead reminder \(task)"])
    #expect(summary(try agents.endTurn("lead", .failed)) == ["top no_action \(task)"])
    #expect(summary(try agents.endTurn("lead")) == ["top no_action \(task)"])
    #expect(try agents.endTurn("lead").isEmpty)
    #expect(summary(try agents.endTurn("lead", .failed)) == ["top no_action \(task)"])
  }

  @Test func aPlainMessageChangesNothing() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let task = try agents.give("top", to: "lead")
    _ = try agents.endTurn("lead")
    let item = InboxItem(id: "m", kind: .message, sender: "Top", wake: true)
    try storage.enqueueInbox(item, for: "lead", body: "Hello")
    try storage.enqueueInbox(
      InboxItem(id: "n", kind: .message, sender: "Lead", wake: true), for: "top", body: "Wait")
    #expect(summary(try agents.endTurn("lead")) == ["top no_action \(task)"])
  }

  /// The signals of a runtime with a hook. Items reach the agent at once.
  private struct HookedPane {
    let queue: HeldMessageQueue
    let target: String

    func display(_ state: AgentDisplayState) {
      queue.targetChanged(target, state: state, hookCountsTurns: true)
    }

    func hook(_ id: String, startedAt: Date = .now, hasJob: Bool = false) {
      let turn = AgentTurnTracker.Turn(
        session: "s", id: id, hookStartedAt: startedAt, hasBackgroundWork: hasJob)
      queue.hookEndedTurn(target, turn: turn, end: .finished)
    }
  }

  private func hookedPane(_ agent: String) throws -> HookedPane {
    let queue = queue()
    queue.attempt = { _ in .delivered }
    return .init(queue: queue, target: try agents.pane(agent).uuidString)
  }

  private func queue() -> HeldMessageQueue {
    let queue = HeldMessageQueue(store: storage, clock: TestClock(), collect: {})
    storage.offerQuestion = { [weak queue] in queue?.offerNotice($0) }
    return queue
  }

  @Test func oneLineNamesAllObligationsOfATurn() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    _ = try agents.give("top", to: "lead")
    try agents.finish(try agents.give("lead", to: "a"), by: "a")
    let queue = queue()
    let target = try agents.pane("lead").uuidString
    var lines: [String] = []
    queue.attempt = {
      lines.append($0.text)
      return .delivered
    }
    func turn() {
      queue.targetChanged(target, state: .working)
      queue.targetChanged(target, state: .done)
    }
    turn()
    // This turn ends before the line arrives, so it does not count.
    turn()
    await queue.flushAll()
    let nudges = try storage.unreadInbox(for: "lead").filter { $0.kind == .reminder }
    #expect(nudges.count == 2 && lines == [InboxPointer.line(nudges.map(\.id))])
    turn()
    #expect(try storage.unreadInbox(for: "top").map(\.kind) == [.noAction])
  }

  /// The hook and the display both report the end of one turn, in either order.
  @Test(arguments: [false, true]) func oneTurnCountsOnce(displayFirst: Bool) async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    _ = try agents.give("top", to: "lead")
    let pane = try hookedPane("lead")
    for (id, expected) in [("1", ["task.nudged"]), ("2", ["task.nudged", "task.no_action"])] {
      pane.display(.working)
      if !displayFirst { pane.hook(id) }
      pane.display(.done)
      if displayFirst { pane.hook(id) }
      await pane.queue.flushAll()
      #expect(try agents.events("task.").map { $0[0] } == expected)
    }
  }
}
