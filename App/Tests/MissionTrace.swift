import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// Replays a team without panes. The names of the events are those of `prowl mission log`.
@MainActor
enum MissionTrace {
  /// Stops at the end of the step that makes event `count`, then restarts.
  static func play(role: String, steps: [[String]], events: [[String]], count: Int) async throws {
    let trace = try MissionTracePlayer(role: role)
    var seen = 0
    for step in steps where seen < count {
      try await trace.play(step)
      let log = try trace.log()
      #expect(log == Array(events.prefix(log.count)), "\(step)")
      #expect((log.count > seen) != MissionTracePlayer.silentSteps.contains(step[0]), "\(step)")
      seen = log.count
    }
    #expect(seen >= count)
    try trace.checkRestart(events: Array(events.prefix(seen)))
  }
}

@MainActor
private final class MissionTracePlayer {
  struct HeldTask {
    let holder: String
    let giver: UUID
    var assignment = 1
    var submissions = 0
  }

  /// The Mission log has no event for these steps.
  static let silentSteps: Set = [
    "type", "end", "ask", "reply", "forward", "message", "read", "refused", "refuse-accept", "stale", "abandon",
    "limit",
  ]

  let team: MissionTeamFixture
  let parent: UUID
  var mission = ""
  var ids: [String: String] = [:]
  /// The briefs that a report opened. They have no text of the person.
  var opened: Set<String> = []
  var tasks: [String: HeldTask] = [:]
  /// The agents that ask and answer each question.
  var questions: [String: (asker: String, receiver: String)] = [:]
  /// The members in a turn. The lead is always in one.
  var working: Set<UUID> = []

  init(role: String) throws {
    team = try MissionTeamFixture()
    parent = role == "person" ? team.person : try team.openAgent(role)
    team.store.memberActivity = { [weak self] in .init(isWorking: self?.working.contains($0) == true) }
  }

  func log() throws -> [[String]] {
    try team.store.missionEvents(of: mission, after: 0, limit: 1_000).map { event in
      let alias = event.task.map { id in ids.first { $0.value == id }?.key ?? id } ?? event.member ?? "mission"
      return [event.kind.replacingOccurrences(of: "dispatch.", with: ""), alias]
    }
  }

  func play(_ step: [String]) async throws {
    switch step[0] {
    case "start":
      let payload = try await team.start(
        from: parent, place: step[2] == "new" ? .new(.init(repository: "repo")) : .current,
        brief: step[3].isEmpty ? nil : "Do " + step[3])
      mission = payload.mission.id
      if let brief = payload.brief { try await add(step[3], brief, holder: "lead", giver: parent) }
    case "assign":
      let lead = try team.pane(of: "lead", in: mission)
      let payload = try await team.assign(step[2], "Do " + step[1], from: lead)
      try await add(step[1], payload.task, holder: payload.member, giver: lead)
    case "type": break
    case "done", "report":
      try await submit(step[1], isReport: step[0] == "report")
      if step[0] == "report", parent != team.person {
        // The result withdraws the questions of the lead about the brief.
        #expect(try team.store.needsYou().isEmpty)
      }
    case "force":
      let payload = try await sendResult(force: true).get(MissionReportPayload.self)
      #expect(payload.task == ids[step[1]] && openWork(payload.openWork) == step.dropFirst(2).sorted())
      tasks[step[1]]?.submissions += 1
    case "accept", "return":
      let (id, task) = (try #require(ids[step[1]]), try #require(tasks[step[1]]))
      try await team.decide(
        step[0] == "accept" ? .accept : .return, id, assignment: task.assignment, submission: task.submissions,
        from: step.count > 2 ? parent : task.giver)
      // A decision of the parent answers the question of the lead.
      if step.count > 2 { try receive(.reply, by: "lead") }
      guard step[0] == "return" else { return }
      tasks[step[1]]?.assignment += 1
      try await read(step[1])
    case "progress":
      #expect(await team.run(.message(.init(kind: .progress, text: "Half")), from: try pane("lead")).ok)
      #expect(try team.store.unreadInbox(for: "parent").allSatisfy { !$0.wake })
    case "end":
      working.remove(try pane(step[1]))
      try team.store.turnEnded(for: agent(step[1]))
      // The party that passed a question up owes no answer.
      #expect(try team.store.unreadInbox(for: agent(step[1])).allSatisfy { !$0.wake })
    default: try await playSilent(step)
    }
  }

  private func playSilent(_ step: [String]) async throws {
    switch step[0] {
    case "ask", "reply", "forward", "limit": try await playQuestion(step)
    case "message":
      let message = Command.message(.init(pane: try pane(step[2]).uuidString, text: "Look"))
      #expect(await team.run(message, from: try pane("lead")).ok)
      ids[step[1]] = try team.store.unreadInbox(for: agent(step[2])).last { $0.kind == .message }?.id
      tasks[step[1]] = HeldTask(holder: step[2], giver: try pane("lead"))
      working.insert(try pane(step[2]))
    case "read":
      let reader = try agent(try #require(tasks[step[1]]?.holder))
      _ = try team.store.readInbox(id: try #require(ids[step[1]]), for: reader)
    case "refused":
      try expectOpenWork(step.dropFirst(), await sendResult())
    case "refuse-accept", "stale", "abandon":
      let task = try #require(tasks[step[1]])
      let before = try team.tasks(mission)
      let id = try #require(ids[step[1]])
      if step[0] == "abandon" {
        let abandon = Command.agentsDispatchAbandon(.init(dispatchID: id, reason: "Stop"))
        #expect(await team.run(abandon, from: try pane(step[2])).error?.code == CLIErrorCode.missionBoundary)
      } else {
        let input = TaskInput(action: .accept, id: id, assignment: task.assignment, submission: task.submissions)
        let response = await team.run(input, from: task.giver)
        if step[0] == "stale" {
          #expect(response.error?.code == CLIErrorCode.taskStaleAssignment)
          // The next result answers the new assignment.
          tasks[step[1]]?.assignment += 1
        } else {
          try expectOpenWork(step.dropFirst(2), response)
        }
      }
      #expect(try team.tasks(mission) == before)
    default: Issue.record("Unexpected step \(step)")
    }
  }

  private func playQuestion(_ step: [String]) async throws {
    let lead = try pane("lead")
    switch step[0] {
    case "ask":
      #expect(await team.run(.message(.init(kind: .question, text: "Which one?")), from: lead).ok)
      ids[step[1]] = try receive(.question, by: "parent").id
    case "reply":
      let id = try #require(ids[step[1]])
      #expect(await team.run(.reply(.init(id: id, text: "Blue")), from: parent).ok)
      #expect(try receive(.reply, by: "lead").question?.id == id)
    case "forward":
      let id = try #require(ids[step[1]])
      #expect(await team.run(.message(.init(question: .forward(id: id))), from: parent).ok)
      ids[step[2]] = try #require(try team.store.needsYou().first).id
      #expect(try team.store.needsYou().count == 1)
    default:
      let (id, task) = (try #require(ids[step[1]]), try #require(tasks[step[1]]))
      let input = TaskInput(
        action: .return, id: id, assignment: task.assignment, submission: task.submissions, reason: "Add a test")
      let needsYou = try team.store.needsYou()
      let asked = try await team.run(input, from: lead).get(TaskReadPayload.self)
      #expect(asked.assignment == task.assignment && asked.awaitingDecision == true)
      let item = try receive(.question, by: "parent")
      #expect(item.id == asked.question?.id && item.questionKind == .returnLimit)
      #expect(try team.store.needsYou() == needsYou)
      ids[step[2]] = item.id
    }
  }

  private func pane(_ role: String) throws -> UUID { role == "parent" ? parent : try team.pane(of: role, in: mission) }

  private func agent(_ role: String) throws -> String {
    guard role != "parent" else { return role }
    return try #require(try team.store.missionMembers(of: mission).first { $0.name == role }?.agentID)
  }

  /// Reads the only new item of this kind.
  @discardableResult
  private func receive(_ kind: InboxItem.Kind, by role: String) throws -> InboxItem {
    let items = try team.store.unreadInbox(for: agent(role)).filter { $0.kind == kind }
    try #require(items.count == 1 && items[0].wake, "\(items)")
    _ = try team.store.readInbox(id: items[0].id, for: agent(role))
    return items[0]
  }

  /// The time passes, so a report that waits for the end of a turn gets its answer.
  private func sendResult(force: Bool = false) async throws -> CommandResponse {
    let lead = try pane("lead")
    let sent = Task {
      await team.run(
        .report(.init(kind: .result, outcome: .succeeded, summary: "Done", force: force)), from: lead)
    }
    await team.clock.advance(by: MissionOpenWork.turnTimeout)
    return await sent.value
  }

  private func expectOpenWork(_ names: ArraySlice<String>, _ response: CommandResponse) throws {
    #expect(response.error?.code == CLIErrorCode.missionOpenWork)
    let items = try response.error?.details?.decode(as: [String: [MissionOpenWorkItem]].self)["open_work"]
    #expect(openWork(items) == names.sorted())
  }

  private func openWork(_ items: [MissionOpenWorkItem]?) -> [String]? {
    items?.map { item in
      "\(item.kind.rawValue) " + (item.member ?? ids.first { $0.value == item.id }?.key ?? item.id ?? "")
    }.sorted()
  }

  private func add(_ alias: String, _ id: String, holder: String, giver: UUID) async throws {
    ids[alias] = id
    tasks[alias] = HeldTask(holder: holder, giver: giver)
    try await read(alias)
  }

  private func read(_ alias: String) async throws {
    let (id, task) = (try #require(ids[alias]), try #require(tasks[alias]))
    let payload = try await team.read(id, from: team.pane(of: task.holder, in: mission))
    #expect(payload.assignment == task.assignment)
    #expect((payload.prompt == "Do " + alias) == !opened.contains(alias))
    if task.holder != "lead" { working.insert(try pane(task.holder)) }
  }

  private func submit(_ alias: String, isReport: Bool) async throws {
    if isReport {
      let payload = try await team.report("Done " + alias, from: team.pane(of: "lead", in: mission))
      // The person typed the work, so the report opened the brief.
      if tasks[alias] == nil {
        opened.insert(alias)
        (ids[alias], tasks[alias]) = (payload.task, HeldTask(holder: "lead", giver: parent))
      }
      #expect(payload.task == ids[alias] && payload.assignment == tasks[alias]?.assignment)
    } else {
      let (id, task) = (try #require(ids[alias]), try #require(tasks[alias]))
      let input = TaskInput(action: .done, id: id, assignment: task.assignment, summary: "Done " + alias)
      #expect(await team.run(input, from: try team.pane(of: task.holder, in: mission)).error == nil)
      working.remove(try pane(task.holder))
    }
    tasks[alias]?.submissions += 1
  }

  /// No member survives. A submission and a decision stay, and only a pending task becomes interrupted.
  func checkRestart(events: [[String]]) throws {
    let before = try team.tasks(mission)
    let state = try #require(try team.store.mission(id: mission)?.state)
    let needsYou = try team.store.needsYou()
    for _ in 0..<2 {
      try team.restart()
      #expect(try log().prefix(events.count) == events[...])
      #expect(try team.store.mission(id: mission)?.state == (state == .completed ? .completed : .interrupted))
      #expect(try team.store.missionMembers(of: mission).allSatisfy { $0.state == .gone })
      #expect(try team.store.needsYou() == needsYou)
      let after = try team.tasks(mission)
      #expect(after.map(\.id) == before.map(\.id))
      for (old, new) in zip(before, after) {
        #expect(new.state == (old.state == .pending ? .interrupted : old.state))
        #expect(new.submission == old.submission && new.decision == old.decision)
      }
    }
  }
}
