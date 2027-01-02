import Foundation
import ProwlCLIShared
import SQLite3

/// The result code of a failed SQLite call. The log shows it as the error code.
nonisolated struct SQLiteFailure: Error, Equatable, CustomNSError {
  static let errorDomain = "SQLite"
  let code: Int32
  var errorCode: Int { Int(code) }

  /// Another connection still had the lock at the end of the wait.
  var isLock: Bool { [SQLITE_BUSY, SQLITE_LOCKED].contains(code & 0xff) }

  var isConstraint: Bool { code & 0xff == SQLITE_CONSTRAINT }
}

/// A single connection. The owner holds the folder lock through migration and recovery.
nonisolated final class CoordinationDatabase {
  /// A commit waits until every reader releases its lock. The wait is on the main thread, so it
  /// is short. It is longer while the store opens: a failure there costs the whole session its store.
  static let openWait: Duration = .seconds(1)
  static let writeWait: Duration = .milliseconds(100)

  private let ownership: WorkflowHistoryLock
  private let handle: OpaquePointer
  var didCommit: [() -> Void] = []

  init(directory: URL) throws {
    let storage = WorkflowHistoryStorage(baseURL: directory)
    do {
      ownership = try storage.coordinate()
    } catch WorkflowHistoryError.occupied {
      throw CoordinationStore.Failure.occupied
    }
    let url = storage.baseURL.appending(path: "coordination.sqlite")
    try storage.validate(url, allowMissing: true)
    var connection: OpaquePointer?
    let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
    let result = sqlite3_open_v2(url.path, &connection, flags, nil)
    guard result == SQLITE_OK, let connection else {
      sqlite3_close(connection)
      throw SQLiteFailure(code: result)
    }
    handle = connection
    waitForLocks(Self.openWait)
  }

  deinit { sqlite3_close(handle) }

  func waitForLocks(_ limit: Duration) {
    sqlite3_busy_timeout(handle, Int32(limit / .milliseconds(1)))
  }

  private var failure: SQLiteFailure { SQLiteFailure(code: sqlite3_extended_errcode(handle)) }

  func transaction(_ write: () throws -> Void) throws {
    try run("BEGIN IMMEDIATE")
    do {
      try write()
      try run("COMMIT")
    } catch {
      _ = try? run("ROLLBACK")
      throw error
    }
    for notify in didCommit { notify() }
  }

  /// All values in this store are non-null. IDs and file names are always bound parameters.
  @discardableResult
  func run(_ sql: String, _ values: [String] = []) throws -> [[String]] {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw failure
    }
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (index, value) in values.enumerated() {
      guard
        sqlite3_bind_text(statement, Int32(index + 1), value, Int32(value.utf8.count), transient)
          == SQLITE_OK
      else {
        throw failure
      }
    }
    var rows: [[String]] = []
    while true {
      switch sqlite3_step(statement) {
      case SQLITE_ROW:
        rows.append(
          try (0..<sqlite3_column_count(statement)).map { column in
            guard let bytes = sqlite3_column_text(statement, column) else {
              throw CoordinationStore.Failure.database
            }
            let buffer = UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column)))
            guard let text = String(bytes: buffer, encoding: .utf8) else {
              throw CoordinationStore.Failure.invalidRecord
            }
            return text
          })
      case SQLITE_DONE: return rows
      default: throw failure
      }
    }
  }

  func migrate() throws {
    let version = try run("PRAGMA user_version").first?.first
    if version == "12" { return }
    if version != "11" {
      if version != "10" { try migrateToTen(version) }
      // Earlier readers cannot decode the merged decision in the existing task JSON.
      try transaction { try run("PRAGMA user_version = 11") }
    }
    try addCoordinatorHistory()
  }

  private func migrateToTen(_ version: String?) throws {
    try migrateToNine(version)
    try transaction {
      try run(
        """
        CREATE TABLE IF NOT EXISTS gate_attempts(
          position INTEGER PRIMARY KEY, task TEXT NOT NULL, assignment INTEGER NOT NULL,
          submission INTEGER NOT NULL, attempt INTEGER NOT NULL, mission TEXT NOT NULL,
          member TEXT NOT NULL, giver TEXT NOT NULL, workflow TEXT NOT NULL,
          state TEXT NOT NULL, run TEXT NOT NULL DEFAULT '', result TEXT NOT NULL DEFAULT '',
          notice TEXT NOT NULL DEFAULT '',
          UNIQUE(task, submission, attempt))
        """)
      try run("CREATE UNIQUE INDEX IF NOT EXISTS gate_open ON gate_attempts(task) WHERE state IN ('queued','running')")
      try run("CREATE UNIQUE INDEX IF NOT EXISTS gate_owner ON gate_attempts(member) WHERE state = 'running'")
      try run("CREATE UNIQUE INDEX IF NOT EXISTS gate_run ON gate_attempts(run) WHERE run != ''")
      try run("PRAGMA user_version = 10")
    }
  }

  private func migrateToNine(_ version: String?) throws {
    guard let version, ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"].contains(version) else {
      throw CoordinationStore.Failure.database
    }
    if version == "9" { return }
    try transaction {
      if version == "0" {
        try run(
          """
          CREATE TABLE dispatches(
            id TEXT PRIMARY KEY, created TEXT NOT NULL, binding TEXT NOT NULL, state TEXT NOT NULL,
            changed TEXT NOT NULL, detail TEXT NOT NULL, body TEXT NOT NULL)
          """)
        try run("CREATE INDEX dispatch_pending ON dispatches(state) WHERE state = 'pending'")
        try run(
          """
          CREATE TABLE events(
            sequence INTEGER PRIMARY KEY, time TEXT NOT NULL, actor TEXT NOT NULL,
            kind TEXT NOT NULL, record_id TEXT NOT NULL)
          """)
      }
      if ["0", "1"].contains(version) {
        try run(
          """
          CREATE TABLE held_messages(
            id TEXT PRIMARY KEY, sender TEXT NOT NULL, target TEXT NOT NULL, body TEXT NOT NULL)
          """)
      }
      if ["0", "1", "2"].contains(version) {
        try run(
          """
          CREATE TABLE agents(
            id TEXT PRIMARY KEY, created TEXT NOT NULL, changed TEXT NOT NULL, state TEXT NOT NULL,
            detail TEXT NOT NULL, body TEXT NOT NULL)
          """)
        try run("CREATE INDEX agent_live ON agents(state) WHERE state = 'live'")
      }
      if ["0", "1", "2", "3"].contains(version) {
        try run(
          """
          CREATE TABLE workflow_runs(
            id TEXT PRIMARY KEY, created TEXT NOT NULL, changed TEXT NOT NULL, state TEXT NOT NULL,
            finished TEXT NOT NULL, directory TEXT NOT NULL, body TEXT NOT NULL)
          """)
      }
      if !["5", "6", "7", "8"].contains(version) {
        try run(
          """
          CREATE TABLE inbox_items(
            id TEXT PRIMARY KEY, agent_id TEXT NOT NULL, header TEXT NOT NULL, body TEXT NOT NULL)
          """)
        try run("CREATE INDEX inbox_recipient ON inbox_items(agent_id)")
      }
      if !["6", "7", "8"].contains(version) {
        try run(
          """
          CREATE TABLE questions(
            id TEXT PRIMARY KEY, asker TEXT NOT NULL, receiver TEXT NOT NULL,
            task_id TEXT NOT NULL, state TEXT NOT NULL, reply_id TEXT NOT NULL)
          """)
        try run("CREATE INDEX open_questions ON questions(task_id) WHERE state = 'open'")
      }
      if !["7", "8"].contains(version) {
        try run("ALTER TABLE questions ADD COLUMN parent_id TEXT NOT NULL DEFAULT ''")
        try run("CREATE UNIQUE INDEX forwarded_question ON questions(parent_id) WHERE parent_id != ''")
        try run("CREATE INDEX questions_due ON questions(receiver) WHERE state = 'open'")
      }
      if version != "8" {
        try run(
          """
          CREATE TABLE nudges(
            record_id TEXT PRIMARY KEY, version TEXT NOT NULL, item_id TEXT NOT NULL,
            reported INTEGER NOT NULL, failed INTEGER NOT NULL)
          """)
      }
      if version == "7" {
        // Version 7 kept the current reminder of a question in the question.
        try run(
          """
          INSERT INTO nudges SELECT q.id, '', i.id, 0, 0 FROM questions q JOIN inbox_items i ON i.id = q.gate_id
          WHERE q.state = 'open' AND json_extract(i.header, '$.kind') = 'reminder'
          """)
        try run("ALTER TABLE questions DROP COLUMN gate_id")
        try run("ALTER TABLE questions DROP COLUMN reminded")
      }
      try createMissionTables()
      try run("PRAGMA user_version = 9")
    }
  }

  /// Missions and their members outlive the app. A row of `mission_panes` is one launch (docs-ai 103.029).
  private func createMissionTables() throws {
    try run(
      """
      CREATE TABLE missions(
        id TEXT PRIMARY KEY, created TEXT NOT NULL, changed TEXT NOT NULL, kind TEXT NOT NULL,
        state TEXT NOT NULL, parent_mission TEXT NOT NULL, parent_agent TEXT NOT NULL,
        worktree_id TEXT NOT NULL, body TEXT NOT NULL)
      """)
    try run("CREATE INDEX mission_worktree ON missions(worktree_id) WHERE state != 'closed'")
    try run("CREATE INDEX mission_parent ON missions(parent_mission)")
    try run(
      """
      CREATE TABLE mission_members(
        id TEXT PRIMARY KEY, mission_id TEXT NOT NULL, name TEXT NOT NULL, seat TEXT NOT NULL,
        agent_id TEXT NOT NULL, UNIQUE(mission_id, name))
      """)
    try run("CREATE UNIQUE INDEX mission_agent ON mission_members(agent_id) WHERE agent_id != ''")
    try run(
      """
      CREATE TABLE mission_panes(
        id TEXT PRIMARY KEY, mission_id TEXT NOT NULL, member_id TEXT NOT NULL,
        surface_id TEXT NOT NULL, state TEXT NOT NULL, detail TEXT NOT NULL)
      """)
    try run("CREATE UNIQUE INDEX mission_surface ON mission_panes(surface_id) WHERE surface_id != ''")
  }
}
