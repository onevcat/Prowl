import Foundation
import Testing
@testable import ProwlCLIShared

struct WorkflowHistoryRetentionTests {
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  @Test func expiryBudgetAndProtectionUseFinishTime() {
    let old = entry(days: 4)
    let eligible = entry(days: 2)
    let recent = entry(days: 0.5)
    let occupied = entry(days: 40, protection: "In use")
    let active = entry(days: 50, protection: "Active")
    let corrupt = entry(days: 60, protection: "Unreadable")
    let entries = [recent, occupied, eligible, active, corrupt, old]
    let expiry = WorkflowHistoryPreview(entries: entries, now: now, budget: 1000)
    #expect(expiry.candidates.map(\.id) == [old.id])
    let budget = WorkflowHistoryPreview(entries: entries, now: now, budget: 1)
    #expect(budget.candidates.map(\.id) == [old.id, eligible.id])
    #expect(budget.remainingBytes == 40)
    #expect(budget.overBudget)
    #expect(budget.protectedEntries.count == 4)
  }

  @Test func cleanupRechecksOccupancyAndKeepsWholeRun() throws {
    let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    var fixture = Fixture(storage: .init(baseURL: base), now: now)
    let a = try fixture.write(days: 4)
    let b = try fixture.write(days: 40)
    let preview = try fixture.history.preview(now: now)
    #expect(preview.candidates.count == 2)
    let occupiedA = try fixture.storage.occupy(a)
    let occupiedB = try fixture.storage.occupy(b)
    let result = try fixture.history.cleanup(candidates: preview.candidates.map(\.id), now: now)
    #expect(result.removed.isEmpty)
    #expect(FileManager.default.fileExists(atPath: a.path))
    #expect(FileManager.default.fileExists(atPath: b.path))
    occupiedA.close()
    occupiedB.close()
    let second = try fixture.history.cleanup(candidates: preview.candidates.map(\.id), now: now)
    #expect(Set(second.removed) == [UUID(uuidString: a.lastPathComponent)!, UUID(uuidString: b.lastPathComponent)!])
    #expect(!FileManager.default.fileExists(atPath: a.path))
    #expect(!FileManager.default.fileExists(atPath: b.path))
  }

  @Test func explicitDeleteIgnoresTheGraceButNotLiveOrOccupiedRuns() throws {
    let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    var fixture = Fixture(storage: .init(baseURL: base), now: now)
    let fresh = try fixture.write(days: 0.1)
    let live = try fixture.write(days: 0.1, state: "running")
    let busy = try fixture.write(days: 5)
    let entries = try fixture.history.preview(now: now).entries
    #expect(entries.first { $0.id == Self.id(fresh) }?.removable == true)
    #expect(entries.first { $0.id == Self.id(live) }?.removable == false)
    #expect(entries.first { $0.id == Self.id(busy) }?.removable == true)

    try fixture.history.delete(fresh, now: now)
    #expect(!FileManager.default.fileExists(atPath: fresh.path))

    #expect(throws: WorkflowHistoryError.self) { try fixture.history.delete(live, now: now) }
    #expect(FileManager.default.fileExists(atPath: live.path))

    let occupied = try fixture.storage.occupy(busy)
    #expect(throws: WorkflowHistoryError.self) { try fixture.history.delete(busy, now: now) }
    occupied.close()
    #expect(FileManager.default.fileExists(atPath: busy.path))
  }

  @Test func clearRemovesEveryFinishedRunAndKeepsLiveOnes() throws {
    let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    var fixture = Fixture(storage: .init(baseURL: base), now: now)
    let fresh = try fixture.write(days: 0.1)
    let old = try fixture.write(days: 40)
    let live = try fixture.write(days: 0.1, state: "needs_attention")
    let result = try fixture.history.clear(now: now)
    #expect(Set(result.removed) == [UUID(uuidString: fresh.lastPathComponent)!, Self.id(old)])
    #expect(result.failures.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fresh.path))
    #expect(!FileManager.default.fileExists(atPath: old.path))
    #expect(FileManager.default.fileExists(atPath: live.path))
    #expect(try fixture.history.preview(now: now).entries.map(\.id) == [Self.id(live)])
  }

  fileprivate static func id(_ directory: URL) -> UUID { UUID(uuidString: directory.lastPathComponent)! }

  @Test func unknownStatesAndUnsafeFoldersAreProtected() throws {
    let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    var fixture = Fixture(storage: .init(baseURL: base.appending(path: "history")), now: now)
    let unknown = try fixture.write(days: 40, state: "future_state")
    let linked = try fixture.writeFolder(days: 40)
    try FileManager.default.createSymbolicLink(at: linked.appending(path: "link"), withDestinationURL: base)
    let preview = try fixture.history.preview(now: now)
    #expect(preview.candidates.isEmpty)
    #expect(preview.protectedEntries.count == 2)
    #expect(try fixture.history.clear(now: now).removed.isEmpty)
    #expect(throws: (any Error).self) {
      try fixture.history.export(unknown, to: base.appending(path: "bad.zip"), status: Data("{}".utf8))
    }
  }

  @Test func foldersWithoutRowsExpireByTheirLastLogLine() throws {
    let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let fixture = Fixture(storage: .init(baseURL: base), now: now)
    let expired = try fixture.writeFolder(days: 3.1)
    let kept = try fixture.writeFolder(days: 2)
    let recent = try fixture.writeFolder(days: 0.5)
    let live = try fixture.writeFolder(days: 10)
    let occupancy = try fixture.storage.occupy(live)
    defer { occupancy.close() }
    // An action can write a file with a date in the future.
    try FileManager.default.setAttributes(
      [.modificationDate: now.addingTimeInterval(86400 * 365)],
      ofItemAtPath: expired.appending(path: "output.md").path)

    let preview = try fixture.history.preview(now: now)
    #expect(preview.entries.count == 4)
    #expect(preview.totalBytes == preview.entries.reduce(0) { $0 + $1.bytes } && preview.totalBytes > 0)
    #expect(preview.candidates.map(\.id) == [Self.id(expired)])
    let overBudget = WorkflowHistoryPreview(entries: preview.entries, now: now, budget: 1)
    #expect(overBudget.candidates.map(\.id) == [Self.id(expired), Self.id(kept)])

    #expect(try fixture.history.maintenance(now: now)?.removed == [Self.id(expired)])
    #expect(!FileManager.default.fileExists(atPath: expired.path))
    for directory in [kept, recent, live] { #expect(FileManager.default.fileExists(atPath: directory.path)) }

    #expect(Set(try fixture.history.clear(now: now).removed) == [Self.id(kept), Self.id(recent)])
    #expect(FileManager.default.fileExists(atPath: live.path))
  }

  @Test func aFolderWithoutALogExpiresByItsOwnDate() throws {
    // The real time: the file system sets the date of a changed folder.
    let now = Date()
    let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let fixture = Fixture(storage: .init(baseURL: base), now: now)
    let directory = try fixture.writeFolder(days: 0)
    try FileManager.default.removeItem(at: directory.appending(path: "log.md"))
    try FileManager.default.setAttributes(
      [.modificationDate: now.addingTimeInterval(-4 * 86400)], ofItemAtPath: directory.path)
    // The scans create the lock file in the folder. That must not make the folder look new.
    #expect(try fixture.history.preview(now: now).candidates.map(\.id) == [Self.id(directory)])
    #expect(try fixture.history.maintenance(now: now)?.removed == [Self.id(directory)])
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

  @Test func rowsWithoutFoldersAreReportedOnlyWhenTheRunEnded() throws {
    let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    var fixture = Fixture(storage: .init(baseURL: base), now: now)
    let ended = try fixture.write(days: 0.1)
    let running = try fixture.write(days: 0.1, state: "running")
    for directory in [ended, running] { try FileManager.default.removeItem(at: directory) }
    #expect(try fixture.history.maintenance(now: now)?.missing == [Self.id(ended)])
    #expect(try fixture.history.clear(now: now).missing == [Self.id(ended)])
    try fixture.history.delete(ended, now: now)
    #expect(throws: (any Error).self) { try fixture.history.delete(running, now: now) }
  }

  @Test func exportIsIndependentAndRejectsArtifactLinks() throws {
    let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    var fixture = Fixture(storage: .init(baseURL: base.appending(path: "history")), now: now)
    let directory = try fixture.write(days: 31)
    let zip = base.appending(path: "run.zip")
    try fixture.history.export(directory, to: zip, status: Data("{}".utf8))
    #expect(FileManager.default.fileExists(atPath: zip.path))
    let outside = base.appending(path: "outside")
    try Data("keep".utf8).write(to: outside)
    try FileManager.default.createSymbolicLink(at: directory.appending(path: "artifact"), withDestinationURL: outside)
    #expect(throws: (any Error).self) { try fixture.history.export(directory, to: base.appending(path: "unsafe.zip"), status: Data("{}".utf8)) }
    #expect(try fixture.history.preview(now: now).candidates.isEmpty)
    #expect(try String(contentsOf: outside, encoding: .utf8) == "keep")
  }

  @Test func maintenanceUsesInjectedTimeAndPreservesFailedUnits() throws {
    let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    var fixture = Fixture(storage: .init(baseURL: base.appending(path: "history")), now: now)
    let old = try fixture.write(days: 40)
    #expect(try fixture.history.maintenance(now: now)?.removed == [Self.id(old)])
    let failed = try fixture.write(days: 40)
    try Data().write(to: failed.appending(path: ".cleanup-failed"))
    #expect(try fixture.history.maintenance(now: now.addingTimeInterval(299)) == nil)
    #expect(try fixture.history.maintenance(now: now.addingTimeInterval(300))?.removed.isEmpty == true)
    #expect(throws: (any Error).self) { try fixture.history.export(failed, to: base.appending(path: "failed.zip"), status: Data("{}".utf8)) }
    #expect(!FileManager.default.fileExists(atPath: base.appending(path: "failed.zip").path))
  }

  @Test func exportedArtifactsAndStatusSurviveSourceCleanup() throws {
    let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    var fixture = Fixture(storage: .init(baseURL: base.appending(path: "history")), now: now)
    let directory = try fixture.write(days: 40)
    let zip = base.appending(path: "run.zip")
    try fixture.history.export(directory, to: zip, status: Data("{}".utf8))
    _ = try fixture.history.cleanup(candidates: [UUID(uuidString: directory.lastPathComponent)!], now: now)
    func member(_ name: String) throws -> String? {
      let process = Process()
      let output = Pipe()
      process.executableURL = URL(filePath: "/usr/bin/unzip")
      process.arguments = ["-p", zip.path, "\(directory.lastPathComponent)/\(name)"]
      process.standardOutput = output
      try process.run()
      let bytes = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      #expect(process.terminationStatus == 0)
      return String(data: bytes, encoding: .utf8)
    }
    #expect(try member("output.md") == "artifact")
    #expect(try member("status.json") == "{}")
  }

  @Test func duplicateUUIDsAreProtectedBeforeCleanupIsOffered() throws {
    let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    var fixture = Fixture(storage: .init(baseURL: base), now: now)
    let source = try fixture.write(days: 40)
    let copy = fixture.storage.directory(
      root: URL(filePath: "/another-project"), createdAt: now, runID: UUID(uuidString: source.lastPathComponent)!)
    try fixture.storage.prepare(copy.deletingLastPathComponent())
    try FileManager.default.copyItem(at: source, to: copy)
    let preview = try fixture.history.preview(now: now)
    #expect(preview.candidates.isEmpty)
    #expect(preview.protectedEntries.count == 2)
  }

  private func entry(days: Double, protection: String? = nil) -> WorkflowHistoryEntry {
    WorkflowHistoryEntry(
      id: UUID(), directory: URL(filePath: "/test"), name: "Run", root: "/project", state: "completed",
      finishedAt: now.addingTimeInterval(-days * 86400), bytes: 10, protection: protection,
      removable: protection == nil)
  }

  /// The rows that the app keeps in its store, and the folders that belong to them.
  private struct Fixture {
    let storage: WorkflowHistoryStorage
    let now: Date
    var rows: [WorkflowHistoryRun] = []
    var history: WorkflowHistory { WorkflowHistory(storage: storage, runs: rows) }

    /// A folder as an earlier version left it: no row, and `log.md` shows the last activity.
    func writeFolder(days: Double) throws -> URL {
      let date = now.addingTimeInterval(-days * 86400)
      let directory = storage.directory(root: URL(filePath: "/project"), createdAt: date, runID: UUID())
      try storage.prepare(directory)
      try Data("{}".utf8).write(to: directory.appending(path: "run.json"))
      try Data("artifact".utf8).write(to: directory.appending(path: "output.md"))
      let log = directory.appending(path: "log.md")
      try Data("log".utf8).write(to: log)
      try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: log.path)
      return directory
    }

    mutating func write(days: Double, state: String = "completed") throws -> URL {
      let directory = try writeFolder(days: days)
      let date = now.addingTimeInterval(-days * 86400)
      rows.append(
        WorkflowHistoryRun(
          id: WorkflowHistoryRetentionTests.id(directory),
          directory: WorkflowHistoryStorage.relativePath(of: directory), name: "Test", root: "/project",
          state: state, startedAt: date, finishedAt: date))
      return directory
    }
  }
}
