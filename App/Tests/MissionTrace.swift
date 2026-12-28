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
      #expect(log.count > seen || step[0] == "type", "\(step)")
      seen = log.count
    }
    #expect(seen >= count)
    try trace.checkRestart(events: Array(events.prefix(seen)))
  }
}

@MainActor
private final class MissionTracePlayer {
  struct Task {
    let holder: String
    let giver: UUID
    var assignment = 1
    var submissions = 0
  }

  let team: MissionTeamFixture
  let parent: UUID
  var mission = ""
  var ids: [String: String] = [:]
  /// The briefs that a report opened. They have no text of the person.
  var opened: Set<String> = []
  var tasks: [String: Task] = [:]

  init(role: String) throws {
    team = try MissionTeamFixture()
    parent = role == "person" ? team.person : try team.openAgent(role)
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
    case "accept", "return":
      let (id, task) = (try #require(ids[step[1]]), try #require(tasks[step[1]]))
      try await team.decide(
        step[0] == "accept" ? .accept : .return, id, assignment: task.assignment, submission: task.submissions,
        from: task.giver)
      guard step[0] == "return" else { return }
      tasks[step[1]]?.assignment += 1
      try await read(step[1])
    default: Issue.record("Unexpected step \(step)")
    }
  }

  private func add(_ alias: String, _ id: String, holder: String, giver: UUID) async throws {
    ids[alias] = id
    tasks[alias] = Task(holder: holder, giver: giver)
    try await read(alias)
  }

  private func read(_ alias: String) async throws {
    let (id, task) = (try #require(ids[alias]), try #require(tasks[alias]))
    let payload = try await team.read(id, from: team.pane(of: task.holder, in: mission))
    #expect(payload.assignment == task.assignment)
    #expect((payload.prompt == "Do " + alias) == !opened.contains(alias))
  }

  private func submit(_ alias: String, isReport: Bool) async throws {
    if isReport {
      let payload = try await team.report("Done " + alias, from: team.pane(of: "lead", in: mission))
      // The person typed the work, so the report opened the brief.
      if tasks[alias] == nil {
        opened.insert(alias)
        (ids[alias], tasks[alias]) = (payload.task, Task(holder: "lead", giver: parent))
      }
      #expect(payload.task == ids[alias] && payload.assignment == tasks[alias]?.assignment)
    } else {
      let (id, task) = (try #require(ids[alias]), try #require(tasks[alias]))
      let input = TaskInput(action: .done, id: id, assignment: task.assignment, summary: "Done " + alias)
      #expect(await team.run(input, from: try team.pane(of: task.holder, in: mission)).error == nil)
    }
    tasks[alias]?.submissions += 1
  }

  /// No member survives. A submission and a decision stay, and only a pending task becomes interrupted.
  func checkRestart(events: [[String]]) throws {
    let before = try team.tasks(mission)
    let state = try #require(try team.store.mission(id: mission)?.state)
    for _ in 0..<2 {
      try team.restart()
      #expect(try log().prefix(events.count) == events[...])
      #expect(try team.store.mission(id: mission)?.state == (state == .completed ? .completed : .interrupted))
      #expect(try team.store.missionMembers(of: mission).allSatisfy { $0.state == .gone })
      let after = try team.tasks(mission)
      #expect(after.map(\.id) == before.map(\.id))
      for (old, new) in zip(before, after) {
        #expect(new.state == (old.state == .pending ? .interrupted : old.state))
        #expect(new.submission == old.submission && new.decision == old.decision)
      }
    }
  }
}
