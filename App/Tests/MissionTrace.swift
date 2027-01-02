import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// Replays a team without panes. The names of the events are those of `prowl mission log`.
@MainActor
enum MissionTrace {
  /// Stops at the end of the step that makes event `count`, then restarts.
  static func play(
    role: String, steps: [[String]], events: [[String]], count: Int, summary: [String]?
  ) async throws {
    let trace = try MissionTracePlayer(role: role)
    var seen: [[String]] = []
    for step in steps where seen.count < count {
      try await trace.play(step)
      let log = try trace.log()
      #expect(Array(log.prefix(seen.count)) == seen, "\(step)")
      let (new, expected) = (log.dropFirst(seen.count), events.prefix(log.count).dropFirst(seen.count))
      if step[0] == "resume-tree" {
        // The members start at the same time.
        #expect(new.sorted { $0.lexicographicallyPrecedes($1) } == expected.sorted { $0.lexicographicallyPrecedes($1) })
      } else {
        #expect(new == expected, "\(step)")
      }
      #expect(new.isEmpty == MissionTracePlayer.silentSteps.contains(step[0]), "\(step)")
      seen = log
    }
    #expect(seen.count >= count)
    if count == events.count {
      trace.working = []
      #expect(try trace.summary() == summary)
    }
    try trace.checkRestart(events: seen)
  }
}

@MainActor
private final class MissionTracePlayer {
  struct HeldTask {
    let holder: String
    var giver: UUID
    /// The name of a member that gave it. The pane of a member can change.
    var givenBy: String?
    var assignment = 1
    var submissions = 0
  }

  /// These steps add no event to the log of the team.
  static let silentSteps: Set = [
    "type", "end", "ask", "reply", "forward", "message", "read", "refused", "refuse-accept", "stale", "abandon",
    "self-accept", "self-answer", "think", "wait-day", "limit", "allow", "refuse", "shell", "other", "workflow", "fill",
    "refuse-close", "archive", "remind",
    "tell", "stays", "paused-child", "permission", "prompt-again", "stranger",
  ]

  let team: MissionTeamFixture
  private(set) var parent: UUID
  /// An agent in no Mission, the lead of its team, and the shell of a member.
  var others: [String: UUID] = [:]
  var mission = ""
  var ids: [String: String] = [:]
  /// The briefs that a report opened. They have no text of the person.
  var opened: Set<String> = []
  var tasks: [String: HeldTask] = [:]
  /// The agents that ask and answer each question.
  var questions: [String: (asker: String, receiver: String)] = [:]
  /// The members in a turn.
  var working: Set<UUID> = []
  /// The messages that a member did not read, by the name of the member.
  var unread: [String: [String]] = [:]

  init(role: String) throws {
    // Turn waits count polls. A single TestClock advance can finish before the next sleep registers.
    team = try MissionTeamFixture(turnClock: YieldingClock())
    parent = role == "person" ? team.person : try team.openAgent(role)
    team.store.memberActivity = { [weak self] in .init(isWorking: self?.working.contains($0) == true) }
  }

  func log() throws -> [[String]] {
    try team.store.missionEvents(of: mission, after: 0, limit: 1_000).map { event in
      let alias = event.task.map { id in ids.first { $0.value == id }?.key ?? id } ?? event.member ?? "mission"
      return [event.kind.replacingOccurrences(of: "dispatch.", with: ""), alias]
    }
  }

  func summary() throws -> [String]? {
    let record = try #require(try team.store.mission(id: mission))
    let status = try MissionCommandHandler.status(of: record, in: team.store)
    return status.summary.map { [$0.state.rawValue, $0.reason] }
  }

  func play(_ step: [String]) async throws {
    switch step[0] {
    case "start":
      let payload = try await team.start(
        from: parent, place: step[2] == "new" ? .new(.init(repository: "repo")) : .current,
        brief: step[3].isEmpty ? nil : "Do " + step[3])
      mission = payload.mission.id
      if let brief = payload.brief { try await add(step[3], brief, holder: "lead", giver: parent) }
    case "assign", "add":
      let lead = try team.pane(of: "lead", in: mission)
      let input = MissionAssignInput(
        target: step[2], prompt: "Do " + step[1], session: step[0] == "add" ? .new : nil)
      let payload = try await team.run(.assign(input), from: lead).get(MissionAssignPayload.self)
      try await add(step[1], #require(payload.task), holder: payload.member, giver: lead)
      tasks[step[1]]?.givenBy = "lead"
    case "pause", "continue", "queue-task", "paused-child", "exchange", "release-loop": try await playPause(step)
    case "permission", "prompt-again", "turn-error": try await signal(step[0], member: step[1])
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
    case "accept", "return": try await decide(step)
    case "tell", "stays", "dismiss", "force-dismiss", "move":
      try await playTeam(step)
    case "progress":
      #expect(await team.run(.message(.init(kind: .progress, text: "Half")), from: try pane("lead")).ok)
      #expect(try team.store.unreadInbox(for: "parent").allSatisfy { !$0.wake })
    default: try await playSession(step)
    }
  }

  private func decide(_ step: [String]) async throws {
    let (id, task) = (try #require(ids[step[1]]), try #require(tasks[step[1]]))
    let isPassedOn = step.last == "lead"
    if isPassedOn { team.personText[try pane("lead")] = .now }
    try await team.decide(
      step[0] == "accept" ? .accept : .return, id, assignment: task.assignment, submission: task.submissions,
      fromPerson: isPassedOn ? true : nil, from: step.count > 2 ? pane(step[2]) : task.giver)
    // A decision of the parent answers the question of the lead.
    if step.last == "parent" { try receive(.reply, by: "lead") }
    guard step[0] == "return" else { return }
    tasks[step[1]]?.assignment += 1
    try await read(step[1])
  }

  /// The panes and the sessions of the members.
  private func playSession(_ step: [String]) async throws {
    switch step[0] {
    case "close": try await close(step[1])
    case "resume", "renew":
      try await reopen(step)
    case "close-mission":
      let members = try Set(team.store.missionMembers(of: mission).compactMap(\.pane))
      protectWorkingPanes()
      let closed = try await team.run(.close(id: mission), from: pane(step[1])).get(MissionClosePayload.self)
      #expect(Set(closed.panes) == Set(members.map(\.uuidString)) && !closed.replayed)
      #expect(members.isDisjoint(with: team.openPanes))
      #expect(try team.store.missionMembers(of: mission).allSatisfy { $0.state == .gone })
      #expect(try team.store.needsYou().isEmpty)
    case "reopen":
      let pane = try pane(step[1])
      let payload = try await team.run(.reopen(id: mission), from: pane).get(MissionReopenPayload.self)
      #expect(
        payload.members.map(\.name) == Array(step.dropFirst(2)) && payload.members.allSatisfy { $0.problem == nil })
      #expect(try team.store.missionMembers(of: mission).filter { $0.state == .live }.count == step.count - 2)
      #expect(try team.store.currentBrief(of: mission) == nil)
    case "brief":
      let input = MissionAssignInput(target: "lead", mission: mission, prompt: "Do " + step[1])
      let payload = try await team.run(.assign(input), from: parent).get(MissionAssignPayload.self)
      try await add(step[1], #require(payload.task), holder: "lead", giver: parent)
    case "quit", "stranger", "resume-tree": try await playQuit(step)
    default: try await playSilent(step)
    }
  }

  /// Use the production limit here. Only the private app copy uses a shorter exchange.
  private func exchange(_ first: String, _ second: String) async throws {
    var (sender, receiver) = (first, second)
    for number in 1...MissionWakes.limit {
      let input = MessageInput(pane: try pane(receiver).uuidString, text: "Again")
      let result = try await team.run(.message(input), from: pane(sender)).get(MessageCommandPayload.self)
      await team.queue.flushAll()
      let item = try receive(.message, by: receiver)
      #expect(item.id == result.messageID && item.state == .delivered)
      #expect(team.store.pauses.holds(mission) == (number == MissionWakes.limit))
      swap(&sender, &receiver)
    }
    #expect(team.store.pauses.automatic.contains(mission))
    let notice = try receive(.missionPaused, by: "parent")
    #expect(notice.missionID == mission && notice.state == .delivered)
  }

  private func signal(_ action: String, member: String) async throws {
    let target = try pane(member).uuidString
    team.store.memberActivity = { [weak queue = team.queue] in queue?.activity(in: $0.uuidString) ?? .init() }
    if action != "permission" {
      #expect(try summary()?.first == "needs_you")
      team.queue.targetChanged(target, state: .idle)
      #expect(try summary()?.first != "problem")
      team.queue.targetChanged(target, state: .working)
    }
    if action == "turn-error" {
      team.queue.targetChanged(target, state: .done) { .failed }
      #expect(try summary()?.first == "problem")
      try receive(.noAction, by: "lead")
      team.queue.targetChanged(target, state: .working)
      return
    }
    for _ in 0..<2 {
      team.queue.targetChanged(target, state: .blocked, reason: .programStatus(.blocked(.permission)))
    }
    await team.queue.flushAll()
    let notice = try receive(.memberBlocked, by: "lead", wake: false)
    #expect(notice.state == .queued)
    #expect(try summary()?.first == "needs_you")
  }

  private func playPause(_ step: [String]) async throws {
    let lead = try pane("lead")
    switch step[0] {
    case "exchange": try await exchange(step[1], step[2])
    case "release-loop": try team.store.setPaused(false, missionID: mission)
    case "pause":
      try team.store.setPaused(true, missionID: mission)
      try team.store.setPaused(true)
    case "queue-task":
      let alias = step[1]
      let payload = try await team.assign(step[2], "Do " + alias, from: lead)
      #expect(payload.status == .queued && !payload.started)
      ids[alias] = payload.task
      tasks[alias] = HeldTask(holder: payload.member, giver: lead, givenBy: "lead")
    case "continue":
      let task = try #require(ids[step[1]])
      let notice = try #require(try team.store.unreadInbox(for: agent("lead")).first { $0.task?.id == ids[step[2]] })
      await team.queue.flushAll()
      #expect(notice.state == .queued)
      #expect(!team.typed.contains { $0.line.contains(task) || $0.line.contains(notice.id) })
      try team.store.setPaused(false)
      await team.queue.flushAll()
      #expect(!team.typed.contains { $0.line.contains(task) || $0.line.contains(notice.id) })
      try team.store.setPaused(false, missionID: mission)
      await team.queue.flushAll()
      await team.queue.flushAll()
      #expect(team.typed.filter { $0.line.contains(task) }.count == 1)
      #expect(team.typed.filter { $0.line.contains(notice.id) }.count == 1)
      try await read(step[1])
      try receive(.submission, by: "lead")
    default:
      let child = try await team.start(from: lead, brief: "Do child work")
      let childLead = try team.pane(of: "lead", in: child.mission.id)
      try team.store.setPaused(true, missionID: child.mission.id)
      let report = try await team.report("Done", from: childLead)
      await team.queue.flushAll()
      let record = try #require(try team.store.mission(id: child.mission.id))
      #expect(try team.store.pauseStatus(of: record)?.waitingReports == 1)
      try team.store.setPaused(false, missionID: child.mission.id)
      await team.queue.flushAll()
      let item = try #require(try team.store.unreadInbox(for: agent("lead")).first { $0.task?.id == report.task })
      #expect(item.state == .delivered)
      #expect(team.typed.filter { $0.line.contains(item.id) }.count == 1)
      _ = try team.store.readInbox(id: item.id, for: agent("lead"))
      try await team.decide(.accept, report.task, assignment: 1, submission: 1, from: lead)
    }
  }

  private func playQuit(_ step: [String]) async throws {
    switch step[0] {
    case "quit":
      team.sessionless = try Set(step.dropFirst().map(agent))
      try team.restart()
      working = []
    case "stranger":
      let copy = try team.openAgent("copy")
      let resume = MissionAssignInput(target: "lead", mission: mission, session: .resume)
      for input in [MissionInput.resume(id: mission), .assign(resume)] {
        #expect(await team.run(input, from: copy).error?.code == CLIErrorCode.missionNotPermitted)
      }
    default:
      let interrupted = try team.tasks(mission).filter { $0.state == .interrupted }.map(\.id)
      let undecided = ids.filter { (tasks[$0.key]?.submissions ?? 0) > 0 }.values
      let payload = try await team.run(.resume(id: mission), from: pane(step[1])).get(MissionResumePayload.self)
      await team.queue.flushAll()
      parent = try #require(team.store.inboxPane(for: "parent"))
      let members = try #require(payload.missions.first?.members)
      for member in members {
        let isNew = try team.sessionless.contains(agent(member.name))
        #expect(member.result == (isNew ? .newSession : .resumed))
        if isNew { try receive(.memberNewSession, by: "lead") }
      }
      #expect(Set(members.flatMap(\.continued)) == Set(interrupted))
      let lead = try team.pane(of: "lead", in: mission)
      for alias in tasks.keys {
        let giver = tasks[alias]?.givenBy == nil ? parent : lead
        tasks[alias]?.giver = giver
        if let id = ids[alias], interrupted.contains(id) { tasks[alias]?.assignment += 1 }
      }
      let line = try #require(team.typed.first { $0.pane == lead }?.line)
      #expect(undecided.allSatisfy { line.contains("Decide task \($0) ") } && !line.contains("Interrupted task"))
      for alias in ids.filter({ interrupted.contains($0.value) }).keys.sorted() { try await read(alias) }
    }
  }

  private func close(_ member: String) async throws {
    let pane = try team.pane(of: member, in: mission)
    team.close(pane)
    for id in ids.values {
      while team.dispatches.snapshot(dispatchID: id)?.binding?.surfaceID == pane,
        team.dispatches.snapshot(dispatchID: id)?.record.state == .pending
      {
        try await Swift.Task.sleep(for: .milliseconds(20))
      }
    }
    working.remove(pane)
    // An unread notice of the lead is open work.
    if member != "lead" { try receive(.memberGone, by: "lead") }
  }

  private func playSilent(_ step: [String]) async throws {
    switch step[0] {
    case "ask", "self-answer", "reply", "forward", "limit": try await playQuestion(step)
    case "end":
      working.remove(try pane(step[1]))
      try team.store.turnEnded(for: agent(step[1]))
      // The party that passed a question up owes no answer.
      let unread = try team.store.unreadInbox(for: agent(step[1]))
      #expect(!unread.contains { [.reminder, .noAnswer].contains($0.kind) })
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
    case "refuse-close":
      protectWorkingPanes()
      let panes = team.openPanes
      try expectOpenWork(step.dropFirst(2), await team.run(.close(id: mission), from: pane(step[1])))
      #expect(team.openPanes == panes)
    case "archive":
      // The guard of the worktree asks for the open Missions.
      #expect(try team.store.openMissions().isEmpty)
    // `AnswerReminderTests` has the rules, because this fixture has no panes.
    case "remind": break
    case "self-accept", "think":
      if step[0] == "think" { team.personText = [:] }
      let (id, task) = (try #require(ids[step[1]]), try #require(tasks[step[1]]))
      let before = try team.tasks(mission)
      let input = TaskInput(
        action: .accept, id: id, assignment: task.assignment, submission: task.submissions, fromPerson: true)
      let error = await team.run(input, from: try pane("lead")).error
      #expect(error?.code == CLIErrorCode.missionNotPermitted)
      #expect(try team.tasks(mission) == before)
    case "wait-day":
      let list = NeedsYouList(store: team.store)
      var uptime: TimeInterval = 0
      list.reminders.uptime = { uptime }
      list.start()
      #expect(list.items.map(\.isQuiet) == [false])
      uptime = ResultReminder.limit
      list.refresh()
      list.refresh()
      #expect(list.items.map(\.isQuiet) == [true] && list.items.first?.id == ids[step[1]])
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
    default: try await playBoundary(step)
    }
  }

  /// The lead speaks to a member, dismisses one, or moves a task.
  private func playTeam(_ step: [String]) async throws {
    let lead = try team.pane(of: "lead", in: mission)
    let force = step[0] == "force-dismiss"
    switch step[0] {
    case "tell":
      let input = MessageInput(pane: try team.pane(of: step[1], in: mission).uuidString, text: "Hello")
      let id = try await team.run(.message(input), from: lead).get(MessageCommandPayload.self).messageID
      unread[step[1], default: []].append(id)
    case "stays":
      let error = await team.run(.dismiss(.init(member: step[1])), from: lead).error
      #expect(error?.code == CLIErrorCode.missionOpenWork)
    case "dismiss", "force-dismiss":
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
      tasks[step[1]] = HeldTask(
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
      guard step[2] != "stopped" else {
        #expect(throws: MissionRefusal.liveLimit) { try team.store.reserve(role, startedBy: maker) }
        return
      }
      let place = try #require(try team.store.reserve(role, startedBy: maker))
      let rolePane = UUID()
      try team.store.bind(place, to: rolePane, agentID: nil)
      if step[2] == "closed" { team.close(rolePane) }
    case "fill":
      while (try? team.store.reserve([.pane(detail: "")], in: mission)) != nil {}
    default: Issue.record("Unexpected step \(step)")
    }
  }

  private func playQuestion(_ step: [String]) async throws {
    let lead = try pane("lead")
    switch step[0] {
    case "ask":
      #expect(await team.run(.message(.init(kind: .question, text: "Which one?")), from: lead).ok)
      ids[step[1]] =
        parent == team.person
        ? try #require(try team.store.needsYou().first).id : try receive(.question, by: "parent").id
    case "self-answer":
      let input = MissionReplyInput(id: try #require(ids[step[1]]), text: "Blue", fromPerson: true)
      #expect(await team.run(.reply(input), from: lead).error?.code == CLIErrorCode.missionNotPermitted)
      #expect(try team.store.needsYou().map(\.id) == [input.id])
    case "reply" where step.last == "lead":
      team.personText[lead] = .now
      let input = MissionReplyInput(id: try #require(ids[step[1]]), text: "Blue", fromPerson: true)
      #expect(await team.run(.reply(input), from: lead).ok)
      #expect(try team.store.needsYou().isEmpty && team.store.unreadInbox(for: agent("lead")).isEmpty)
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

  private func agent(_ role: String) throws -> String {
    guard role != "parent" else { return role }
    return try #require(try team.store.missionMembers(of: mission).first { $0.name == role }?.agentID)
  }

  /// Reads the only new item of this kind.
  @discardableResult
  private func receive(_ kind: InboxItem.Kind, by role: String, wake: Bool = true) throws -> InboxItem {
    let items = try team.store.unreadInbox(for: agent(role)).filter { $0.kind == kind }
    try #require(items.count == 1 && items[0].wake == wake, "\(items)")
    _ = try team.store.readInbox(id: items[0].id, for: agent(role))
    return items[0]
  }

  private func sendResult(force: Bool = false) async throws -> CommandResponse {
    let lead = try pane("lead")
    return await team.run(
      .report(.init(kind: .result, outcome: .succeeded, summary: "Done", force: force)), from: lead)
  }

  private func expectOpenWork(_ names: ArraySlice<String>, _ response: CommandResponse) throws {
    #expect(response.error?.code == CLIErrorCode.missionOpenWork)
    let items = try response.error?.details?.decode(as: [String: [MissionOpenWorkItem]].self)["open_work"]
    #expect(openWork(items) == names.sorted())
  }

  /// As in the app, the close confirmation protects an agent in a turn.
  private func protectWorkingPanes() {
    team.protected = working.reduce(into: [:]) { $0[$1] = [.agentActive] }
  }

  private func openWork(_ items: [MissionOpenWorkItem]?) -> [String]? {
    items?.map { item in
      "\(item.kind.rawValue) " + (item.member ?? ids.first { $0.value == item.id }?.key ?? item.id ?? "")
    }.sorted()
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
    tasks[alias] = HeldTask(holder: holder, giver: giver)
    try await read(alias)
  }

  private func read(_ alias: String) async throws {
    let (id, task) = (try #require(ids[alias]), try #require(tasks[alias]))
    let payload = try await team.read(id, from: team.pane(of: task.holder, in: mission))
    #expect(payload.assignment == task.assignment)
    #expect((payload.prompt == "Do " + alias) == !opened.contains(alias))
    working.insert(try pane(task.holder))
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
      let holder = try pane(task.holder)
      working.remove(holder)
      if team.queue.activity(in: holder.uuidString).isWorking {
        team.queue.targetChanged(holder.uuidString, state: .done)
      }
    }
    tasks[alias]?.submissions += 1
  }

  /// No member survives. A submission and a decision stay, and only a pending task becomes interrupted.
  func checkRestart(events: [[String]]) throws {
    let pauses = team.store.pauses
    let before = try team.tasks(mission)
    let state = try #require(try team.store.mission(id: mission)?.state)
    let members = try team.store.missionMembers(of: mission).map { $0.state == .dismissed ? $0.state : .gone }
    let needsYou = try team.store.needsYou()
    for _ in 0..<2 {
      try team.restart()
      #expect(team.store.pauses == pauses)
      #expect(try log().prefix(events.count) == events[...])
      let settled = [.completed, .closed].contains(state)
      #expect(try team.store.mission(id: mission)?.state == (settled ? state : .interrupted))
      #expect(try team.store.missionMembers(of: mission).map(\.state) == members)
      #expect(try team.store.needsYou() == needsYou.map(\.afterRestart))
      let expected: MissionSummaryState? =
        switch state {
        case .closed: nil
        // An automatic pause is a problem of the Mission.
        case _ where needsYou.contains { $0.missionID == mission && $0.kind != .paused }: .needsYou
        case .completed: .completed
        default: .problem
        }
      #expect(try summary()?.first == expected?.rawValue)
      let after = try team.tasks(mission)
      #expect(after.map(\.id) == before.map(\.id))
      for (old, new) in zip(before, after) {
        #expect(new.state == (old.state == .pending ? .interrupted : old.state))
        #expect(new.submission == old.submission && new.decision == old.decision)
      }
    }
  }
}

extension NeedsYouItem {
  /// No pane survives, so a pause has no lead to open.
  fileprivate var afterRestart: Self {
    guard kind == .paused else { return self }
    var item = Self(id: id, kind: kind, time: time, missionID: missionID, agentID: nil, task: task, text: text)
    item.missionName = missionName
    return item
  }
}
