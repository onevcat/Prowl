import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct CoordinatorTimelineTests {
  @Test func aFailedLaunchAndItsReplacementKeepTheirOwnBriefs() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let request = team.request(brief: "First")
    team.fault = .launch
    #expect(await team.run(.start(request), from: parent).error != nil)
    team.fault = nil
    let retry = MissionStartInput(id: request.id, seats: request.seats, brief: "Second")
    let result = try await team.run(.start(retry), from: parent).get(MissionStartPayload.self)
    let brief = try #require(result.brief)
    let lead = try team.pane(of: "lead", in: request.id)
    _ = try await team.report("Done", from: lead)
    try await team.decide(.accept, brief, assignment: 1, submission: 1, from: parent)
    let more = MissionAssignInput(target: "lead", mission: request.id, prompt: "Third")
    let assigned = try await team.run(.assign(more), from: parent).get(MissionAssignPayload.self)
    let files = try team.store.database.run(
      """
      SELECT coalesce(json_extract(h.detail, '$.brief'), '') FROM coordinator_events h JOIN events e USING(sequence)
      WHERE e.kind = 'mission.registered' AND e.record_id = ? ORDER BY sequence
      """, [request.id]
    ).map { $0[0] }
    #expect(try files.map(team.store.readBody) == ["First", "Second"])
    let index = try await team.run(.timeline(.init(agentID: "root")), from: parent).get(MissionTimelinePayload.self)
    let entries = try #require(index.coordinators)
    #expect(entries.count == 2)
    #expect(entries[0].coordinatorID != entries[1].coordinatorID)
    var histories: [[String]] = []
    for entry in entries {
      let page = try await team.run(.timeline(.init(coordinatorID: entry.coordinatorID)), from: parent)
        .get(MissionTimelinePayload.self)
      histories.append((page.events ?? []).compactMap(\.text))
    }
    #expect(histories == [["First"], ["Second", "Done", "Third"]])
    let owner = entries[1].coordinatorID
    let events = try #require(try team.store.timeline(.init(coordinatorID: owner), caller: .person).events)
    let bindings = events.filter { $0.kind == "dispatch.bound" }
    #expect(bindings.count == 1)
    #expect(bindings.first?.taskID == assigned.task)
    #expect(bindings.first?.missionID == request.id)
    let restart = try #require(events.first { $0.reason == "new_task" })
    #expect(restart.text == nil && restart.missingBrief == nil)

    // Before follow-up briefs were recorded, only the transition back to running was linked.
    try team.store.database.run(
      "DELETE FROM coordinator_events WHERE sequence = ?",
      [String(try #require(bindings.first?.sequence))])
    let legacy = try team.store.timeline(.init(coordinatorID: owner), caller: .person)
    #expect(legacy.events?.first { $0.reason == "new_task" }?.missingBrief == true)
    #expect(legacy.events?.compactMap(\.text) == ["Second", "Done"])
    #expect(try !files.contains(team.store.dispatch(id: brief)?.binding?.task?.body ?? ""))
  }

  @Test func workGivenInThePaneRestartsWithoutAMissingBrief() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let start = try await team.start(from: parent, brief: "Initial")
    let lead = try team.pane(of: "lead", in: start.mission.id)
    let first = try #require(start.brief)
    _ = try await team.report("First result", from: lead)
    try await team.decide(.accept, first, assignment: 1, submission: 1, from: parent)
    _ = try await team.report("Result of work given in the pane", from: lead)

    let page = try team.store.timeline(.init(agentID: "root"), caller: .person)
    let events = try #require(page.events)
    #expect(!events.contains { $0.kind == "dispatch.bound" })
    #expect(events.compactMap(\.text) == ["Initial", "First result", "Result of work given in the pane"])
    let restart = try #require(events.first { $0.kind == "mission.started" && $0.reason == "new_task" })
    #expect(restart.missingBrief == nil && restart.text == nil)
  }

  @Test func aBriefAfterCancellationHasItsOwnCopyEvenWithoutAnotherStart() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let first = try await team.start(from: parent, brief: "Original")
    let cancel = TaskInput(action: .cancel, id: try #require(first.brief), assignment: 1)
    #expect(await team.run(cancel, from: parent).error == nil)
    let mission = first.mission.id
    let prompt = "Next\nKeep this line."
    let input = MissionAssignInput(target: "lead", mission: mission, prompt: prompt)
    let store = team.store
    let directory = team.root.appending(path: "state/coordination-bodies")
    let before = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    let sequence = try store.lastEvent()
    try store.database.run(
      """
      CREATE TRIGGER reject_brief BEFORE INSERT ON coordinator_events
      WHEN json_extract(NEW.detail, '$.brief') IS NOT NULL
      BEGIN SELECT raise(ABORT, 'binding refused'); END
      """)
    #expect(await team.run(.assign(input), from: parent).error != nil)
    #expect(try store.lastEvent() == sequence)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == before)
    try store.database.run("DROP TRIGGER reject_brief")

    let result = try await team.run(.assign(input), from: parent).get(MissionAssignPayload.self)
    let id = try #require(result.task)
    let live = try #require(try store.dispatch(id: id)?.binding?.task?.body)
    store.removeBody(live)
    let page = try store.timeline(.init(agentID: "root", after: sequence), caller: .person)
    let event = try #require(page.events?.first)
    #expect(event.kind == "dispatch.bound" && event.missionID == mission && event.taskID == id)
    #expect(event.text == prompt)
    #expect(page.events?.count == 1)
    let file = try #require(
      try store.database.run(
        "SELECT json_extract(detail, '$.brief') FROM coordinator_events WHERE sequence = ?",
        [String(event.sequence)]
      ).first?.first)
    #expect(file != live)
    store.removeBody(file)
    let missing = try store.timeline(.init(agentID: "root"), caller: .person)
    let cancelled = try #require(missing.events?.first { $0.kind == "dispatch.cancelled" })
    #expect(cancelled.taskID == first.brief && cancelled.missionID == mission)
    #expect(cancelled.actorAgent?.agentID == "root" && cancelled.actorAgent?.paneID == parent.uuidString)
    #expect(cancelled.sequence < event.sequence && cancelled.submission == nil)
    #expect(missing.events?.last?.textUnavailable == true)
    #expect(missing.events?.compactMap(\.text) == ["Original"])
  }

  @Test func aRefusedRegistrationDiscardsBothStagedFiles() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("root")
    let directory = team.root.appending(path: "state/coordination-bodies")
    let before = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    try team.store.database.run(
      """
      CREATE TRIGGER reject_brief BEFORE INSERT ON coordinator_events
      WHEN json_extract(NEW.detail, '$.brief') IS NOT NULL
      BEGIN SELECT raise(ABORT, 'registration refused'); END
      """)
    let request = team.request(protocolText: "Instructions")
    #expect(await team.run(.start(request), from: parent).error != nil)
    #expect(try team.store.mission(id: request.id) == nil)
    #expect(try team.store.database.run("SELECT * FROM coordinator_events").isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == before)
  }

  @Test func requestsPageAcrossRetriesAndADeletedFileOnlyAffectsOneRow() async throws {
    let team = try MissionTeamFixture()
    let store = team.store
    let id = try store.registerCoordinator(.init(text: "First", profileID: "p")).id
    try store.failCoordinator(id, .ended)
    _ = try store.retryCoordinator(id, with: .init(text: "Second", profileID: "p"))
    try store.failCoordinator(id, .quit)
    try store.removeCoordinator(id)
    let file = try #require(
      try store.database.run(
        "SELECT json_extract(detail, '$.request') FROM coordinator_events WHERE sequence = 1"
      ).first?.first)
    store.removeBody(file)
    let index = try await team.run(.timeline(.init()), from: team.person).get(MissionTimelinePayload.self)
    #expect(index.coordinators?.map(\.coordinatorID) == [id])
    #expect(index.next == nil)
    let page = try await team.run(.timeline(.init(coordinatorID: id, limit: 2)), from: team.person)
      .get(MissionTimelinePayload.self)
    let next = try #require(page.next)
    let rest = try await team.run(.timeline(.init(coordinatorID: id, after: next, limit: 3)), from: team.person)
      .get(MissionTimelinePayload.self)
    #expect(rest.next == nil)
    let events = (page.events ?? []) + (rest.events ?? [])
    #expect(events.map(\.sequence) == [1, 2, 3, 4, 5])
    #expect(events.first?.textUnavailable == true)
    #expect(events.compactMap(\.text) == ["Second"])
    #expect(events.compactMap(\.reason) == ["ended", "quit"])
  }

  @Test func anAgentCanOnlyReadItsOwnHistoryInItsOwnPane() async throws {
    let team = try MissionTeamFixture()
    let pane = try team.openAgent("a")
    let other = try team.openAgent("b")
    let shell = team.openShell(by: pane)
    let mission = try await team.start(from: pane).mission.id
    let hidden = try team.store.registerCoordinator(.init(text: "Secret", profileID: "p")).id
    let visible = try #require(try team.store.mission(id: mission)?.parentMissionID)
    let index = try await team.run(.timeline(.init()), from: pane).get(MissionTimelinePayload.self)
    #expect(index.coordinators?.map(\.coordinatorID) == [visible])
    #expect(index.coordinators?.first?.requestPreview == "No request was submitted.")
    for caller in [nil, other, shell, try team.pane(of: "lead", in: mission)] {
      let result = await team.run(.timeline(.init(coordinatorID: visible)), from: caller)
      #expect(result.error?.code == CLIErrorCode.missionNotPermitted)
      #expect(result.data == nil)
    }
    for input in [MissionTimelineInput(coordinatorID: hidden), .init(agentID: "b")] {
      #expect(await team.run(.timeline(input), from: pane).error?.code == CLIErrorCode.missionNotPermitted)
    }
    let own = try await team.run(.timeline(.init(agentID: "a")), from: pane).get(MissionTimelinePayload.self)
    #expect(own.coordinatorID == visible)
    #expect(own.events?.compactMap(\.text) == ["Ship it"])
    #expect(own.events?.filter { $0.noRequest == true }.count == 1)
  }

  @Test func aRestartKeepsTheLastKnownAgentNameInTheIndexAndOnLaterPages() async throws {
    let team = try MissionTeamFixture()
    team.store.profileNameOfAgent = { _ in "First" }
    let row = try await #require(team.coordinators).start(.init(text: "Request", profileID: team.profile.id.uuidString))
    let pane = try #require(team.openPanes.last)
    let id = try #require(team.agentID(pane))
    team.store.profileNameOfAgent = { _ in "Latest" }
    try team.startSession(in: pane)
    let before = try team.store.lastEvent()

    try team.restart()
    team.store.profileNameOfAgent = { _ in "Current" }
    let index = try await team.run(.timeline(.init()), from: team.person).get(MissionTimelinePayload.self)
    let entry = try #require(index.coordinators?.first)
    #expect(entry.lastEvent == "agent.gone")
    #expect(entry.agent?.agentID == id)
    #expect(entry.agent?.name == "Latest")

    let page = try await team.run(.timeline(.init(coordinatorID: row.id, after: before)), from: team.person)
      .get(MissionTimelinePayload.self)
    let gone = try #require(page.events?.first)
    #expect(gone.kind == "agent.gone")
    #expect(gone.agent?.name == "Latest")
    #expect(gone.agent?.paneID == pane.uuidString)

    let resumed = try team.resumeOutside(id)
    try team.restart()
    let history = try await team.run(.timeline(.init(coordinatorID: row.id)), from: team.person)
      .get(MissionTimelinePayload.self)
    let events = try #require(history.events)
    let exits = events.filter { $0.kind == "agent.gone" }
    #expect(exits.compactMap { $0.agent?.name } == ["Latest", "Current"])
    #expect(exits.compactMap { $0.agent?.paneID } == [pane.uuidString, resumed.uuidString])
    #expect(events.first { $0.kind == "agent.started" }?.agent?.name == nil)
  }

  @Test func answersStayUnreadAndTheActorSurvivesAChangeOfPane() async throws {
    let team = try MissionTeamFixture()
    let launcher = try #require(team.coordinators)
    let row = try await launcher.start(.init(text: "Request", profileID: team.profile.id.uuidString))
    let pane = try #require(team.openPanes.last)
    try team.startSession(in: pane)
    let agent = try #require(team.agentID(pane))
    let input = MissionMessageInput(kind: .question, approval: false, text: "Which color?")
    let result = try await team.run(.message(input), from: pane).get(MissionMessagePayload.self)
    let question = try #require(result.question?.id)
    let list = NeedsYouList(store: team.store, clock: team.clock)
    #expect(await list.answer(.text(question: question, "Blue")) == nil)
    team.close(pane)
    let replacement = try team.resumeOutside(agent)
    let visible = try await team.run(.timeline(.init()), from: replacement).get(MissionTimelinePayload.self)
    #expect(visible.coordinators?.map(\.requestPreview) == ["Request"])
    let before = try team.store.unreadInbox(for: agent).map(\.id)
    let last = try team.store.lastEvent()
    let page = try await team.run(.timeline(.init(coordinatorID: row.id)), from: replacement)
      .get(MissionTimelinePayload.self)
    let events = try #require(page.events)
    let pair = events.filter { $0.questionID == question }
    #expect(pair.compactMap(\.text) == ["Which color?", "Blue"])
    #expect(pair.first?.actorAgent?.paneID == pane.uuidString)
    #expect(pair.first?.actorAgent?.agentID == agent)
    #expect(pair.last?.actorAgent == nil)
    #expect(pair.last?.actor == "person")
    #expect(pair.last?.replyID != nil)
    #expect(before.contains(pair.last?.replyID ?? ""))
    #expect(try team.store.unreadInbox(for: agent).map(\.id) == before)
    #expect(try team.store.lastEvent() == last)
  }

  @Test func aHandoverDoesNotGrantTheNewParentTheOriginalBrief() async throws {
    let team = try MissionTeamFixture()
    let first = try team.openAgent("a")
    let id = try await team.start(from: first, brief: "Private brief").mission.id
    let original = try #require(try team.store.mission(id: id)?.parentMissionID)
    team.close(first)
    let second = try team.openAgent("b")
    try team.dispatches.adoptMission(id, by: "b", actor: "person")
    let incoming = try await team.run(.timeline(.init(agentID: "b")), from: second).get(MissionTimelinePayload.self)
    let change = try #require(incoming.events?.first { $0.kind == "mission.adopted" })
    #expect(change.direction == "in" && change.otherAgent?.agentID == "a")
    #expect(change.missionName != nil && change.missionID == id)
    #expect(incoming.events?.compactMap(\.text).isEmpty == true)
    #expect(
      await team.run(.timeline(.init(coordinatorID: original)), from: second).error?.code
        == CLIErrorCode.missionNotPermitted)
    team.close(second)
    let resumed = try team.resumeOutside("a")
    try team.dispatches.adoptMission(id, by: "a", actor: "person")
    let history = try await team.run(.timeline(.init(coordinatorID: original)), from: resumed)
      .get(MissionTimelinePayload.self)
    #expect(history.events?.compactMap(\.direction) == ["out", "in"])
    #expect(history.events?.compactMap(\.text) == ["Private brief"])
    let page = try await team.run(.timeline(.init(limit: 1)), from: team.person).get(MissionTimelinePayload.self)
    let next = try #require(page.next)
    let rest = try await team.run(.timeline(.init(after: next, limit: 1)), from: team.person)
      .get(MissionTimelinePayload.self)
    #expect(rest.next == nil)
    #expect(page.coordinators?.first?.coordinatorID == original)
    #expect(rest.coordinators?.first?.coordinatorID == incoming.coordinatorID)
  }

  @Test func aLegacyRegistrationCannotBorrowTheLatestBriefOrPane() async throws {
    let team = try MissionTeamFixture()
    let parent = try team.openAgent("a")
    let id = try await team.start(from: parent).mission.id
    try team.store.database.run(
      """
      UPDATE coordinator_events SET detail = json_remove(detail, '$.brief')
      WHERE sequence IN (SELECT sequence FROM events WHERE record_id = ? AND kind = 'mission.registered')
      """, [id])
    try team.store.database.run("UPDATE events SET actor_agent = '' WHERE kind = 'mission.registered'")
    let page = try await team.run(.timeline(.init(agentID: "a")), from: team.person).get(MissionTimelinePayload.self)
    let start = try #require(page.events?.first { $0.kind == "mission.registered" })
    #expect(start.text == nil && start.missingBrief == true)
    #expect(start.actorAgent == AgentIdentity(paneID: parent.uuidString))
  }

  @Test func aLargeRequestEndsThePageBeforeTheNextBody() async throws {
    let team = try MissionTeamFixture()
    let store = team.store
    let text = String(repeating: "a", count: WorkflowSizeLimits.contentPage)
    let row = try store.registerCoordinator(.init(text: text, profileID: "p"))
    try store.failCoordinator(row.id, .ended)
    _ = try store.retryCoordinator(row.id, with: .init(text: "Next", profileID: "p"))
    let page = try await team.run(.timeline(.init(coordinatorID: row.id)), from: team.person)
      .get(MissionTimelinePayload.self)
    let cursor = try #require(page.next)
    #expect(page.events?.compactMap(\.text) == [text])
    #expect(cursor == page.events?.last?.sequence)
    let rest = try await team.run(.timeline(.init(coordinatorID: row.id, after: cursor)), from: team.person)
      .get(MissionTimelinePayload.self)
    #expect(rest.events?.compactMap(\.text) == ["Next"])
    #expect(rest.next == nil)
  }

  @Test func anOldBindingDoesNotGiveAccessToTheNextRequest() async throws {
    let team = try MissionTeamFixture()
    let pane = try team.openAgent("previous", sessionID: nil)
    let store = team.store
    let id = try store.registerCoordinator(.init(text: "First", profileID: "p")).id
    try store.bindCoordinator(id, agentID: "previous")
    try store.failCoordinator(id, .ended)
    _ = try store.retryCoordinator(id, with: .init(text: "Private", profileID: "p"))
    #expect(
      await team.run(.timeline(.init(coordinatorID: id)), from: pane).error?.code == CLIErrorCode.missionNotPermitted)
    #expect(await team.run(.timeline(.init(agentID: "previous")), from: pane).data == nil)
    let index = try await team.run(.timeline(.init()), from: pane).get(MissionTimelinePayload.self)
    #expect(index.coordinators == [])
    let page = try await team.run(.timeline(.init(agentID: "previous")), from: team.person).get(
      MissionTimelinePayload.self)
    #expect(page.events?.compactMap(\.text) == ["First", "Private"])
  }

  @Test func cancellationBelongsToTheOwnerAtTheDecisionEvenAfterAResult() async throws {
    let team = try MissionTeamFixture()
    let former = try team.openAgent("a")
    let started = try await team.start(from: former, brief: "Start")
    let mission = started.mission.id
    let task = try #require(started.brief)
    let lead = try team.pane(of: "lead", in: mission)
    _ = try await team.report("Private result", from: lead)
    team.close(former)
    let next = try team.openAgent("b")
    try team.dispatches.adoptMission(mission, by: "b", actor: "person")
    let cancel = TaskInput(action: .cancel, id: task, assignment: 1, submission: 1)
    #expect(await team.run(cancel, from: next).error == nil)
    let store = team.store
    let first = try store.timeline(.init(agentID: "a"), caller: .person)
    #expect(first.events?.contains { $0.kind == "dispatch.cancelled" } == false)
    let second = try store.timeline(.init(agentID: "b"), caller: .person)
    let event = try #require(second.events?.last)
    #expect(event.kind == "dispatch.cancelled" && event.taskID == task && event.missionID == mission)
    #expect(event.actorAgent?.agentID == "b")
    #expect(event.submission == nil && event.text == nil)
    #expect(try store.timeline(.init(), caller: .person).coordinators?.last?.lastEvent == "dispatch.cancelled")

    try store.database.run("DELETE FROM coordinator_events WHERE json_extract(detail, '$.direction') = 'in'")
    #expect(try store.timeline(.init(), caller: .person).missingOwnership == 1)
    for agent in ["a", "b"] {
      let page = try store.timeline(.init(agentID: agent), caller: .person)
      #expect(page.events?.contains { $0.kind == "dispatch.cancelled" } == false)
    }
  }

  @Test func oldResultsFollowTheOwnerAtEachDecision() async throws {
    let team = try MissionTeamFixture()
    let former = try team.openAgent("a")
    let started = try await team.start(from: former, brief: "Start")
    let mission = started.mission.id
    let task = try #require(started.brief)
    let lead = try team.pane(of: "lead", in: mission)
    _ = try await team.report("First result", from: lead)
    team.close(former)
    let next = try team.openAgent("b")
    try team.dispatches.adoptMission(mission, by: "b", actor: "person")
    try await team.decide(.return, task, assignment: 1, submission: 1, from: next)
    _ = try await team.report("Fixed result", from: lead)
    try await team.decide(.accept, task, assignment: 2, submission: 2, from: next)
    _ = try await team.run(.close(id: mission), from: next).get(MissionClosePayload.self)

    // Version 12 wrote the dispatch and close events without a coordinator association.
    let store = team.store
    let old = try store.database.run(
      """
      SELECT kind FROM coordinator_events JOIN events USING(sequence)
      WHERE kind LIKE 'dispatch.%' OR kind IN ('mission.closed', 'mission.completed')
      """)
    #expect(old.isEmpty)
    let before = try store.lastEvent()
    let first = try store.timeline(.init(agentID: "a"), caller: .person)
    let second = try store.timeline(.init(agentID: "b"), caller: .person)
    #expect(first.events?.compactMap(\.text) == ["Start", "First result"])
    #expect(second.events?.compactMap(\.text) == ["Add a test", "Fixed result"])
    let events = try #require(second.events)
    #expect(
      events.filter { $0.kind.hasPrefix("dispatch.") }.map(\.kind) == [
        "dispatch.returned", "dispatch.completed", "dispatch.accepted",
      ])
    #expect(events.compactMap(\.submission) == [1, 2, 2])
    #expect(events.compactMap(\.outcome) == ["succeeded"])
    #expect(events.compactMap(\.taskID) == [task, task, task])
    let afterReturn = try #require(events.first { $0.kind == "dispatch.returned" }?.sequence)
    let page = try store.timeline(.init(agentID: "b", after: afterReturn, limit: 1), caller: .person)
    #expect(page.events?.first?.text == "Fixed result")
    #expect(page.events?.first?.submission == 2)
    #expect(events.last?.kind == "mission.closed")
    #expect(try store.timeline(.init(), caller: .person).coordinators?.last?.lastEvent == "mission.closed")
    #expect(try store.lastEvent() == before)

    // A handover without its evidence is still a boundary. Neither side can inherit those bodies.
    try store.database.run("DELETE FROM coordinator_events WHERE json_extract(detail, '$.direction') = 'in'")
    #expect(try store.timeline(.init(), caller: .person).missingOwnership == 5)
    try store.database.run(
      "DELETE FROM coordinator_events WHERE sequence IN (SELECT sequence FROM events WHERE kind = 'mission.adopted')")
    let earlier = try store.timeline(.init(agentID: "a"), caller: .person)
    let later = try store.timeline(.init(agentID: "b"), caller: .person)
    #expect(earlier.events?.compactMap(\.text) == ["Start", "First result"])
    #expect(later.events?.compactMap(\.text) == [])
    #expect(try store.timeline(.init(), caller: .person).missingOwnership == 5)
    let restricted = try await team.run(.timeline(.init()), from: next).get(MissionTimelinePayload.self)
    #expect(restricted.missingOwnership == nil)
  }

  @Test func previewsUseTheLastAttemptAndNeverBorrowOlderText() throws {
    let team = try MissionTeamFixture()
    let store = team.store
    let row = try store.registerCoordinator(.init(text: "First", profileID: "p"))
    try store.failCoordinator(row.id, .ended)
    let line = String(repeating: "🐾", count: 61)
    _ = try store.retryCoordinator(row.id, with: .init(text: "\n  \(line)\nSecret", profileID: "p"))
    try store.failCoordinator(row.id, .quit)
    try store.removeCoordinator(row.id)
    func preview() throws -> String? {
      let index = try store.timeline(.init(), caller: .person)
      let data = try JSONEncoder().encode(index)
      let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
      return (object?["coordinators"] as? [[String: Any]])?.first?["request_preview"] as? String
    }
    #expect(try preview() == String(line.prefix(60)) + "…")
    let file = try #require(
      try store.database.run(
        """
        SELECT json_extract(detail, '$.request') FROM coordinator_events JOIN events USING(sequence)
        WHERE kind = 'coordinator.retried'
        """
      ).first?.first)
    store.removeBody(file)
    #expect(try preview() == "The text of this event is unavailable.")
    try store.database.run(
      """
      UPDATE coordinator_events SET detail = '{"missingRequest":true}'
      WHERE sequence IN (SELECT sequence FROM events WHERE kind = 'coordinator.retried')
      """)
    #expect(try preview() == "The original request is unavailable.")
  }
}
