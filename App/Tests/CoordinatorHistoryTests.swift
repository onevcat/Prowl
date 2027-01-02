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
          json_object('request', ?, 'profileID', 'p'))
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
        #expect(rows.map { $0[0] } == ["a", "a", "a", "b", "a", "b"])
        #expect(rows.first?.last == "mission.registered")
        #expect(rows.last?.last == "mission.adopted")
      } else {
        #expect(rows.isEmpty)
      }
    }
  }
}
