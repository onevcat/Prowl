import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct CoordinatorHistoryTests {
  private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

  private func cleanUp() {
    try? FileManager.default.removeItem(at: root)
  }

  private func oldDatabase() throws -> String {
    let store = try CoordinationStore(baseDirectory: root)
    let database = store.database
    // The same schema and request files that a version 11 store had after a retry.
    try store.dropCoordinatorHistory()
    try database.run("PRAGMA user_version = 11")
    let id = UUID().uuidString
    let name = UUID().uuidString
    try store.writeBody("Second request", name: name) { file in
      try database.run(
        """
        INSERT INTO missions VALUES (?, '1', '1', 'coordinator', 'interrupted', '', '', '',
          json_object('request', ?, 'profileID', 'p', 'failure', json('{"quit":{}}')))
        """, [id, file])
      try store.insertMember(id: "seat", of: id, name: "coordinator", seat: "coordinator")
      for kind in ["registered", "start_failed", "retried", "start_failed"] {
        try database.run(
          "INSERT INTO events(time, actor, kind, record_id) VALUES ('1', 'app', ?, ?)", ["coordinator." + kind, id])
      }
    }
    return id
  }

  @Test func upgradeLinksOnlyTheLastRequestAndDoesNotReplayEvents() throws {
    defer { cleanUp() }
    let id = try oldDatabase()
    for _ in 0..<2 {
      let store = try CoordinationStore(baseDirectory: root)
      #expect(try store.database.run("PRAGMA user_version") == [["12"]])
      let rows = try store.database.run(
        """
        SELECT sequence, coalesce(json_extract(detail, '$.request'), '')
        FROM coordinator_events WHERE coordinator_id = ? ORDER BY sequence
        """, [id])
      #expect(rows.map { $0[0] } == ["1", "2", "3", "4"])
      #expect(rows.first?.last == "")
      let file = try #require(rows.first { $0[0] == "3" }?.last)
      #expect(try store.readBody(file) == "Second request")
      let failures = try store.database.run(
        """
        SELECT sequence, coalesce(json_type(detail, '$.missingFailure'), ''),
          coalesce(json_type(detail, '$.failure.quit'), '') FROM coordinator_events
        WHERE coordinator_id = ? AND sequence IN (2, 4) ORDER BY sequence
        """, [id])
      #expect(failures == [["2", "true", ""], ["4", "", "object"]])
      #expect(
        try store.database.run("SELECT 1 FROM coordinator_events WHERE json_extract(detail, '$.noRequest')").isEmpty)
      #expect(try store.lastEvent() == 4)
    }
  }

  @Test func migrationRollsBackBeforeRecovery() throws {
    defer { cleanUp() }
    _ = try oldDatabase()
    let directory = root.appending(path: "state")
    do {
      let database = try CoordinationDatabase(directory: directory)
      try database.run("CREATE TABLE coordinator_events(bad TEXT)")
    }
    #expect(throws: (any Error).self) { try CoordinationStore(baseDirectory: root) }
    let database = try CoordinationDatabase(directory: directory)
    #expect(try database.run("PRAGMA user_version") == [["11"]])
    #expect(try database.run("SELECT name FROM pragma_table_info('events') WHERE name = 'actor_agent'").isEmpty)
    #expect(try database.run("SELECT count(*) FROM events") == [["4"]])
  }

  @Test func oldAdoptionsPreserveTheOriginalParentOnlyWithBothNotices() async throws {
    let team = try MissionTeamFixture()
    let firstPane = try team.openAgent("a")
    let id = try await team.start(from: firstPane).mission.id
    team.close(firstPane)
    let nextPane = try team.openAgent("b")
    try team.dispatches.adoptMission(id, by: "b", actor: "person")
    team.close(nextPane)
    _ = try team.resumeOutside("a")
    try team.dispatches.adoptMission(id, by: "a", actor: "person")

    let database = team.store.database
    let sql = """
      SELECT h.agent_id, e.kind FROM coordinator_events h JOIN events e USING(sequence)
      WHERE e.record_id = ? ORDER BY sequence, agent_id
      """
    for intact in [true, false] {
      try team.store.dropCoordinatorHistory()
      try database.run("PRAGMA user_version = 11")
      if !intact {
        try database.run("DELETE FROM inbox_items WHERE json_extract(header, '$.kind') = 'mission_reassigned'")
      }
      try database.migrate()
      let rows = try database.run(sql, [id])
      if intact {
        let manual = try database.run(
          """
          SELECT agent_id FROM coordinator_events WHERE json_type(detail, '$.noRequest') = 'true' ORDER BY agent_id
          """)
        #expect(manual == [["a"], ["b"]])
        #expect(rows.map { $0[0] } == ["a", "a", "a", "b", "a", "b"])
        #expect(rows.first?.last == "mission.registered")
        #expect(rows.last?.last == "mission.adopted")
      } else {
        #expect(rows.isEmpty)
      }
    }
  }

  @Test func retryKeepsBothRequestsAndAnAbsentFileDoesNotPreventOpening() throws {
    defer { cleanUp() }
    var files: [String] = []
    do {
      let store = try CoordinationStore(baseDirectory: root)
      let first = try store.registerCoordinator(.init(text: "Old", profileID: "p"))
      try store.failCoordinator(first.id, .ended)
      _ = try store.retryCoordinator(first.id, with: .init(text: "New", profileID: "p"))
      files = try store.database.run(
        """
        SELECT json_extract(detail, '$.request') FROM coordinator_events
        WHERE coordinator_id = ? AND json_extract(detail, '$.request') IS NOT NULL ORDER BY sequence
        """, [first.id]
      ).map { $0[0] }
      #expect(try files.map(store.readBody) == ["Old", "New"])
      store.removeBody(try #require(files.first))
    }
    let reopened = try CoordinationStore(baseDirectory: root)
    #expect(try reopened.newMissionCoordinators().map(\.request.text) == ["New"])
    #expect(try reopened.database.run("SELECT count(*) FROM coordinator_events") == [["4"]])
  }

  @Test func refusingAHistoryWriteRollsBackTheRetryAndItsNewFile() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let row = try store.registerCoordinator(.init(text: "Original", profileID: "p"))
    try store.failCoordinator(row.id, .quit)
    let directory = root.appending(path: "state/coordination-bodies")
    let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    let before = try store.lastEvent()
    try store.database.run(
      """
      CREATE TRIGGER refuse BEFORE INSERT ON coordinator_events
      BEGIN SELECT raise(ABORT, 'history write failed'); END
      """)
    #expect(throws: (any Error).self) {
      try store.retryCoordinator(row.id, with: .init(text: "Discard", profileID: "p"))
    }
    #expect(try store.lastEvent() == before)
    #expect(try store.coordinator(id: row.id).request.text == "Original")
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == files)
  }

  @Test func aManualStartCanFailAndReuseTheSameMissionID() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let pane = UUID()
    try store.startAgent(
      AgentRecord(
        id: "a", created: Date(), changed: Date(), state: .live, profileID: "p", runtime: "claude",
        sessionID: "session", worktree: .init(id: "/w", path: "/w", root: "/w", branch: "main"),
        lastPane: pane.uuidString))
    store.locateInbox(agentID: "a", at: pane)
    let worktree = Worktree(name: "one", detail: "", location: .local(root), repositoryLocation: .local(root))
    let request = MissionRegistration(
      id: "m", name: "First", worktree: worktree, parent: .agent(agentID: "a"),
      seats: [.init(name: "lead", profileID: "p")])
    let first = try #require(try store.registerMission(request).lead)
    store.release(first, pendingWrites: CoordinationPendingWrites())
    #expect(try store.mission(id: "m") == nil)
    let next = try #require(try store.registerMission(request).lead)
    try store.bind(next, to: UUID(), agentID: "lead")
    let rows = try store.database.run(
      """
      SELECT h.coordinator_id, e.kind FROM coordinator_events h JOIN events e USING(sequence)
      WHERE h.agent_id = 'a' AND e.record_id = 'm' ORDER BY sequence
      """)
    #expect(
      rows.map { $0[1] } == ["mission.registered", "mission.start_failed", "mission.registered", "mission.started"])
    #expect(Set(rows.map { $0[0] }).count == 2)
    let manual = try store.database.run(
      """
      SELECT h.coordinator_id FROM coordinator_events h JOIN events e USING(sequence)
      WHERE e.kind = 'coordinator.created' AND json_type(h.detail, '$.noRequest') = 'true' ORDER BY sequence
      """)
    #expect(manual == rows.filter { $0[1] == "mission.registered" }.map { [$0[0]] })
  }

  @Test func aReturnToTheFirstParentKeepsBothChanges() async throws {
    let team = try MissionTeamFixture()
    let firstPane = try team.openAgent("a")
    let id = try await team.start(from: firstPane).mission.id
    team.close(firstPane)
    let nextPane = try team.openAgent("b")
    try team.dispatches.adoptMission(id, by: "b", actor: "person")
    team.close(nextPane)
    _ = try team.resumeOutside("a")
    try team.dispatches.adoptMission(id, by: "a", actor: "person")
    let rows = try team.store.database.run(
      """
      SELECT h.agent_id, json_extract(h.detail, '$.direction'), json_extract(h.detail, '$.otherAgent')
      FROM coordinator_events h JOIN events e USING(sequence)
      WHERE e.record_id = ? AND e.kind = 'mission.adopted' ORDER BY sequence, agent_id
      """, [id])
    #expect(rows == [["a", "out", "b"], ["b", "in", "a"], ["a", "in", "b"], ["b", "out", "a"]])
  }

  @Test func commandEventsKeepTheActingPaneEvenWhenTheAgentResumes() async throws {
    let team = try MissionTeamFixture()
    let original = try team.openAgent("original")
    let id = try await team.start(from: original).mission.id
    team.close(original)
    let replacement = try team.resumeOutside("original")
    #expect(original != replacement)
    let lifecycle = try team.store.database.run(
      """
      SELECT e.kind FROM coordinator_events h JOIN events e USING(sequence)
      WHERE h.agent_id = 'original' AND e.kind GLOB 'agent.*' ORDER BY e.sequence
      """)
    #expect(lifecycle.map { $0[0] } == ["agent.started", "agent.gone", "agent.resumed"])
    let stored = try team.store.database.run(
      """
      SELECT actor, actor_agent FROM events WHERE kind = 'mission.registered' AND record_id = ?
      """, [id])
    #expect(stored.first?.first == "pane:" + original.uuidString)
    let json = try #require(stored.first?.last)
    #expect(!json.isEmpty)
    guard !json.isEmpty else { return }
    let identity = try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
    #expect(identity["pane_id"] == original.uuidString)
    #expect(identity["agent_id"] == "original")
  }

  @Test func aDeferredWriteKeepsItsActorAcrossPaneChanges() throws {
    defer { cleanUp() }
    let store = try CoordinationStore(baseDirectory: root)
    let pane = UUID()
    let actor = "pane:" + pane.uuidString
    store.locateInbox(agentID: "first", at: pane)
    store.profileNameOfAgent = { $0 == "first" ? "Author" : "Replacement" }
    let queue = CoordinationPendingWrites()
    var blocked = true
    try CoordinationStore.$actor.withValue(actor) {
      try CoordinationStore.$eventActor.withValue(store.eventIdentity(actor)) {
        queue.save(id: "test", onFailure: "Write failed", retry: .afterAnyFailure) {
          if blocked { throw CoordinationStore.Failure.database }
          try store.event("task.read", id: "item", actor: CoordinationStore.actor)
        }
        try store.event("question.answered", id: "q", actor: TaskParty.person(through: pane))
      }
    }
    store.locateInbox(agentID: "first", at: UUID())
    store.locateInbox(agentID: "second", at: pane)
    blocked = false
    queue.retry()
    let rows = try store.database.run("SELECT actor_agent FROM events ORDER BY sequence")
    #expect(rows.first == [""])
    let json = try #require(rows.last?.first)
    let fields = try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
    #expect(fields == ["agent_id": "first", "pane_id": pane.uuidString, "name": "Author"])
  }
}
