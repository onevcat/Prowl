@testable import Prowl

extension CoordinationStore {
  /// For the tests that open a database of version 8 or earlier.
  func dropMissionTables() throws {
    for table in ["missions", "mission_members", "mission_panes"] {
      try database.run("DROP TABLE \(table)")
    }
  }
}
