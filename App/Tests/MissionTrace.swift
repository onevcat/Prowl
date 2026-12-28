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
      #expect(log.count > seen || MissionTracePlayer.silentSteps.contains(step[0]), "\(step)")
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
    var giver: UUID
    /// The name of a member that gave it. The pane of a member can change.
    var givenBy: String?
    var assignment = 1
    var submissions = 0
  }

  /// These steps add no event to the log of the team.
  static let silentSteps: Set = ["type", "allow", "refuse", "shell", "other", "workflow", "fill", "tell", "stays"]

  let team: MissionTeamFixture
  let parent: UUID
  /// An agent in no Mission, the lead of its team, and the shell of a member.
  var others: [String: UUID] = [:]
  var mission = ""
  var ids: [String: String] = [:]
  /// The briefs that a report opened. They have no text of the person.
  var opened: Set<String> = []
  var tasks: [String: Task] = [:]
  /// The messages that a member did not read, by the name of the member.
  var unread: [String: [String]] = [:]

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
      try await add(step[1], #require(payload.task), holder: payload.member, giver: lead)
      tasks[step[1]]?.givenBy = "lead"
    case "type": break
    case "close":
      let pane = try team.pane(of: step[1], in: mission)
      team.close(pane)
      for id in ids.values {
        while team.dispatches.snapshot(dispatchID: id)?.binding?.surfaceID == pane,
          team.dispatches.snapshot(dispatchID: id)?.record.state == .pending
        {
          try await Swift.Task.sleep(for: .milliseconds(20))
        }
      }
    case "resume", "renew":
      try await reopen(step)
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
    case "tell", "stays", "dismiss", "force", "move":
      try await playTeam(step)
    default: try await playBoundary(step)
    }
  }

  /// The lead speaks to a member, dismisses one, or moves a task.
  private func playTeam(_ step: [String]) async throws {
    let lead = try team.pane(of: "lead", in: mission)
    let force = step[0] == "force"
    switch step[0] {
    case "tell":
      let input = MessageInput(pane: try team.pane(of: step[1], in: mission).uuidString, text: "Hello")
      let id = try await team.run(.message(input), from: lead).get(MessageCommandPayload.self).messageID
      unread[step[1], default: []].append(id)
    case "stays":
      let error = await team.run(.dismiss(.init(member: step[1])), from: lead).error
      #expect(error?.code == CLIErrorCode.missionOpenWork)
    case "dismiss", "force":
      let payload = try await team.run(.dismiss(.init(member: step[1], force: force)), from: lead)
        .get(MissionDismissPayload.self)
      #expect(payload.cancelled.isEmpty != force)
      for (alias, task) in tasks where task.holder == step[1] && !force {
        let (id, before) = (try #require(ids[alias]), try team.tasks(mission))
        let input = TaskInput(
          action: .return, id: id, assignment: task.assignment, submission: task.submissions, reason: "Add a test")
        #expect(await team.run(input, from: lead).error != nil)
        #expect(try team.tasks(mission) == before)
      }
    default:
      let (id, task) = (try #require(ids[step[1]]), try #require(tasks[step[1]]))
      let input = TaskInput(
        action: .move, id: id, assignment: task.assignment, submission: task.submissions, destination: step[2])
      _ = try await team.run(input, from: lead).get(TaskReadPayload.self)
      await team.queue.flushAll()
      let holder = try #require(try team.tasks(mission).first { $0.id == id }?.member)
      tasks[step[1]] = Task(
        holder: holder, giver: lead, givenBy: "lead", assignment: task.assignment + 1, submissions: task.submissions)
      try await read(step[1])
    }
  }

  private func reopen(_ step: [String]) async throws {
    let member = try #require(step.last)
    let isLead = member == "lead"
    let giver = isLead ? parent : try team.pane(of: "lead", in: mission)
    let payload = try await team.reopen(
      member, step[0] == "resume" ? .resume : .new, step[0] == "resume" ? nil : "Do " + step[1],
      mission: isLead ? mission : nil, from: giver)
    if let task = payload.task {
      try await add(step[1], task, holder: member, giver: giver)
      tasks[step[1]]?.givenBy = isLead ? nil : "lead"
    }
    for alias in ids.filter({ payload.continued.contains($0.value) }).keys {
      tasks[alias]?.assignment += 1
      try await read(alias)
    }
    for id in unread.removeValue(forKey: member) ?? [] {
      let agent = try #require(try team.store.missionMembers(of: mission).first { $0.name == member }?.agentID)
      #expect(team.typed.last?.line.contains("prowl inbox read \(id)") == true)
      #expect(try team.store.readInbox(id: id, for: agent)?.body == "Hello")
    }
    // The tasks of the member name its new pane as their giver.
    let pane = try team.pane(of: member, in: mission)
    for alias in tasks.filter({ $0.value.givenBy == member }).keys { tasks[alias]?.giver = pane }
  }

  private func playBoundary(_ step: [String]) async throws {
    switch step[0] {
    case "allow", "refuse":
      let caller = step[1] == "unknown" ? nil : try pane(step[1])
      let refusal =
        step[2] == "workflow"
        ? try team.refusal(.source(pane(step[3])), from: #require(caller))
        : try team.refusal(command(step[2], step[3]), from: caller)
      #expect((refusal == nil) == (step[0] == "allow"), "\(step)")
    case "shell":
      others["shell"] = team.openShell(by: try pane(step[1]))
    case "other":
      let other = try await team.start(from: pane(step[1]), brief: "Do other work")
      others["other"] = try team.pane(of: "lead", in: other.mission.id)
    case "workflow":
      let member = try pane(step[1])
      #expect(try team.refusal(.source(member), from: member) == nil)
      let role = MissionWorkflowPane(runID: UUID(), role: "reviewer")
      let maker = PaneMaker(surfaceID: member, agentID: nil)
      guard step[2] == "completed" else {
        #expect(throws: MissionRefusal.liveLimit) { try team.store.reserve(role, startedBy: maker) }
        return
      }
      let place = try #require(try team.store.reserve(role, startedBy: maker))
      try team.store.bind(place, to: UUID(), agentID: nil)
    case "fill":
      while (try? team.store.reserve([.pane(detail: "")], in: mission)) != nil {}
    default: Issue.record("Unexpected step \(step)")
    }
  }

  private func pane(_ name: String) throws -> UUID {
    switch name {
    case "person": return team.person
    case "parent": return parent
    default:
      if let other = others[name] { return other }
      guard name == "outsider" else { return try team.pane(of: name, in: mission) }
      let outsider = try team.openAgent(name)
      others[name] = outsider
      return outsider
    }
  }

  private func command(_ action: String, _ target: String) throws -> Command {
    switch action {
    case "launch":
      return .create(CreateInput(resource: .tab, selector: .none, launch: .init(profile: "P")))
    case "accept":
      let (id, task) = (try #require(ids[target]), try #require(tasks[target]))
      return .task(TaskInput(action: .accept, id: id, assignment: task.assignment, submission: task.submissions))
    default: break
    }
    let id = try pane(target).uuidString
    switch action {
    case "send": return .send(SendInput(selector: .pane(id), text: "Hello"))
    case "message": return .message(MessageInput(pane: id, text: "Hello"))
    case "dispatch": return .agentsDispatch(DispatchInput(pane: id, prompt: "Hello"))
    default: throw MissionRefusal.notFound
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
    let members = try team.store.missionMembers(of: mission).map { $0.state == .dismissed ? $0.state : .gone }
    for _ in 0..<2 {
      try team.restart()
      #expect(try log().prefix(events.count) == events[...])
      #expect(try team.store.mission(id: mission)?.state == (state == .completed ? .completed : .interrupted))
      #expect(try team.store.missionMembers(of: mission).map(\.state) == members)
      let after = try team.tasks(mission)
      #expect(after.map(\.id) == before.map(\.id))
      for (old, new) in zip(before, after) {
        #expect(new.state == (old.state == .pending ? .interrupted : old.state))
        #expect(new.submission == old.submission && new.decision == old.decision)
      }
    }
  }
}
