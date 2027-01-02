@testable import Prowl

extension CoordinationStore {
  func dropCoordinatorHistory() throws {
    try database.run("DROP INDEX event_lifecycle")
    try database.run("DROP TABLE coordinator_events")
    try database.run("ALTER TABLE events DROP COLUMN actor_agent")
  }

  /// For the tests that open a database of version 8 or earlier.
  func dropMissionTables() throws {
    try dropCoordinatorHistory()
    for table in ["missions", "mission_members", "mission_panes"] {
      try database.run("DROP TABLE \(table)")
    }
  }
}
