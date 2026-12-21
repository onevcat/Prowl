import CryptoKit
import Foundation

/// The part of a run's store row that the history rules need. The store owns the state of a run;
/// a run folder without a row was written by an earlier version, or by an app without the store.
nonisolated public struct WorkflowHistoryRun: Equatable, Sendable {
  public let id: UUID
  /// `WorkflowHistoryStorage.relativePath(of:)` of the run folder.
  public let directory: String
  public let name: String
  public let root: String
  public let state: String
  public let startedAt: Date
  public let finishedAt: Date?

  public init(
    id: UUID, directory: String, name: String, root: String, state: String, startedAt: Date, finishedAt: Date?
  ) {
    self.id = id
    self.directory = directory
    self.name = name
    self.root = root
    self.state = state
    self.startedAt = startedAt
    self.finishedAt = finishedAt
  }

  var terminal: Bool {
    ["completed", "cancelled", "skipped", "iteration_limit_reached", "interrupted"].contains(state)
  }
}

nonisolated public struct WorkflowHistoryEntry: Equatable, Identifiable, Sendable {
  public let id: UUID
  public let directory: URL
  public let name: String
  public let root: String
  public let state: String
  public let finishedAt: Date?
  public let bytes: Int64
  /// Why automatic cleanup leaves this run alone; nil when it is a plain expired candidate.
  public let protection: String?
  /// An explicit Delete or Clear may remove it: finished, readable, unambiguous, and not in use.
  /// The 24-hour diagnostic window only protects a run from *automatic* cleanup.
  public let removable: Bool

  public init(
    id: UUID, directory: URL, name: String, root: String, state: String, finishedAt: Date?, bytes: Int64,
    protection: String?, removable: Bool
  ) {
    self.id = id
    self.directory = directory
    self.name = name
    self.root = root
    self.state = state
    self.finishedAt = finishedAt
    self.bytes = bytes
    self.protection = protection
    self.removable = removable
  }
}

nonisolated public struct WorkflowHistoryPreview: Equatable, Sendable {
  public static let budget: Int64 = 5 * 1024 * 1024 * 1024
  /// Finished runs expire after three days; the app cleans them up in the background.
  public static let retention: TimeInterval = 3 * 86400
  public static let grace: TimeInterval = 86400
  public let issues: [String]
  public let entries: [WorkflowHistoryEntry]
  public let candidates: [WorkflowHistoryEntry]
  public let protectedEntries: [WorkflowHistoryEntry]
  public let totalBytes: Int64
  public let reclaimedBytes: Int64
  public let remainingBytes: Int64
  public let overBudget: Bool

  public init(entries: [WorkflowHistoryEntry], now: Date, budget: Int64 = Self.budget, issues: [String] = []) {
    self.issues = issues
    self.entries = entries
    totalBytes = entries.reduce(0) { $0 + $1.bytes }
    let eligible = entries.filter {
      $0.protection == nil && $0.finishedAt.map { now.timeIntervalSince($0) >= Self.grace } == true
    }.sorted {
      if $0.finishedAt != $1.finishedAt { return $0.finishedAt! < $1.finishedAt! }
      return $0.id.uuidString < $1.id.uuidString
    }
    let eligibleIDs = Set(eligible.map(\.id))
    protectedEntries = entries.filter { !eligibleIDs.contains($0.id) }
    var selected: [WorkflowHistoryEntry] = []
    var remaining = totalBytes
    for entry in eligible {
      if now.timeIntervalSince(entry.finishedAt!) >= Self.retention || remaining > budget {
        selected.append(entry)
        remaining -= entry.bytes
      }
    }
    candidates = selected
    remainingBytes = remaining
    reclaimedBytes = totalBytes - remaining
    overBudget = remaining > budget
  }
}

nonisolated public struct WorkflowHistoryCleanup: Equatable, Sendable {
  public init() {}
  public var removed: [UUID] = []
  /// Finished runs that have a row but no folder, for example after a crash between the two deletes.
  public var missing: [UUID] = []
  public var failures: [String] = []
}

nonisolated public struct WorkflowHistory: Sendable {
  public static let statusFileName = "status.json"

  public let storage: WorkflowHistoryStorage
  /// A snapshot of the store. A run that starts later holds its occupancy lock, so it is safe
  /// although the snapshot does not contain it.
  private let runs: [UUID: WorkflowHistoryRun]

  public init(storage: WorkflowHistoryStorage, runs: [WorkflowHistoryRun]) {
    self.storage = storage
    self.runs = Dictionary(runs.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
  }

  public func preview(now: Date) throws -> WorkflowHistoryPreview {
    let lock = try storage.coordinate()
    defer { lock.close() }
    return try previewLocked(now: now)
  }

  private func previewLocked(now: Date) throws -> WorkflowHistoryPreview {
    var issues: [String] = []
    let directories = try storage.directories(onUnsafe: { issues.append("Not scanned: \($0.path)") })
    let counts = Dictionary(grouping: directories, by: { $0.lastPathComponent.lowercased() }).mapValues(\.count)
    let entries = directories.map { directory in
      let entry = inspect(directory, now: now)
      guard counts[directory.lastPathComponent.lowercased(), default: 0] > 1 else { return entry }
      return WorkflowHistoryEntry(
        id: entry.id, directory: entry.directory, name: entry.name, root: entry.root, state: entry.state,
        finishedAt: entry.finishedAt, bytes: entry.bytes, protection: "Ambiguous run UUID", removable: false)
    }
    return WorkflowHistoryPreview(entries: entries, now: now, issues: issues)
  }

  /// Removes one finished run on the user's explicit request. Unlike automatic cleanup it ignores
  /// the retention window and the diagnostic grace, but never touches a live, occupied,
  /// ambiguous, or unreadable run. The caller deletes the row after the folder is gone.
  public func delete(_ directory: URL, now: Date) throws {
    let lock = try storage.coordinate()
    defer { lock.close() }
    if let run = run(at: directory), missing().contains(run.id) { return }
    let occupancy = try storage.occupy(directory)
    defer { occupancy.close() }
    let entry = inspect(directory, now: now, checkOccupancy: false)
    guard entry.removable else { throw WorkflowHistoryError.protectedRun }
    try remove(directory)
  }

  /// Removes every finished run that is not in use (Settings › Clear History).
  public func clear(now: Date) throws -> WorkflowHistoryCleanup {
    let lock = try storage.coordinate()
    defer { lock.close() }
    var result = WorkflowHistoryCleanup()
    result.missing = missing()
    for entry in try previewLocked(now: now).entries where entry.removable {
      do {
        let occupancy = try storage.occupy(entry.directory)
        defer { occupancy.close() }
        guard inspect(entry.directory, now: now, checkOccupancy: false).removable else { continue }
        try remove(entry.directory)
        result.removed.append(entry.id)
      } catch {
        result.failures.append("\(entry.id.uuidString): \(error)")
      }
    }
    return result
  }

  public func cleanup(candidates: [UUID], now: Date) throws -> WorkflowHistoryCleanup {
    let lock = try storage.coordinate()
    defer { lock.close() }
    var result = WorkflowHistoryCleanup()
    result.missing = missing()
    // Never expand the user's confirmed set. Eligibility and budget can change after preview.
    let eligible = Set(try previewLocked(now: now).candidates.map(\.id))
    for id in candidates where eligible.contains(id) {
      do {
        guard let directory = try storage.find(id) else { continue }
        let occupancy = try storage.occupy(directory)
        defer { occupancy.close() }
        let entry = inspect(directory, now: now, checkOccupancy: false)
        guard entry.protection == nil,
          let finish = entry.finishedAt, now.timeIntervalSince(finish) >= WorkflowHistoryPreview.grace
        else { continue }
        try remove(directory)
        result.removed.append(id)
      } catch {
        result.failures.append("\(id.uuidString): \(error)")
      }
    }
    return result
  }

  /// `status` is the row of the run. It goes into the archive as `status.json`, because the files
  /// of a run do not say how it ended.
  public func export(_ directory: URL, to destination: URL, status: Data) throws {
    let lock = try storage.coordinate()
    let occupancy: WorkflowHistoryLock
    do { occupancy = try storage.occupy(directory) } catch {
      lock.close()
      throw error
    }
    lock.close()
    defer { occupancy.close() }
    guard let run = run(at: directory), run.terminal, let finish = run.finishedAt, finish >= run.startedAt,
      !cleanupFailed(directory)
    else { throw WorkflowHistoryError.protectedRun }
    let snapshot = try fingerprints(directory)
    let target = WorkflowHistoryStorage.canonicalURL(destination)
    guard !target.path.hasPrefix(storage.baseURL.path + "/"), target != storage.baseURL,
      !FileManager.default.fileExists(atPath: target.path)
    else { throw WorkflowHistoryError.unsafePath(target.path) }
    let temporary = target.deletingLastPathComponent().appending(path: ".workflow-export-\(UUID().uuidString).zip")
    let staging = FileManager.default.temporaryDirectory.appending(path: "prowl-export-\(UUID().uuidString)")
    defer {
      try? FileManager.default.removeItem(at: temporary)
      try? FileManager.default.removeItem(at: staging)
    }
    try execute("/usr/bin/ditto", ["-c", "-k", "--keepParent", directory.path, temporary.path])
    let member = "\(directory.lastPathComponent)/\(Self.statusFileName)"
    let statusURL = staging.appending(path: member)
    try FileManager.default.createDirectory(
      at: statusURL.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try status.write(to: statusURL)
    try execute("/usr/bin/zip", ["-q", temporary.path, member], in: staging)
    try execute("/usr/bin/unzip", ["-tqq", temporary.path])
    guard try fingerprints(directory) == snapshot else { throw WorkflowHistoryError.exportFailed }
    // Move fails if a destination appeared while the archive was being built.
    try FileManager.default.moveItem(at: temporary, to: target)
  }

  /// Rate limiting is shared by all app processes and uses the injected wall clock.
  public func maintenance(now: Date) throws -> WorkflowHistoryCleanup? {
    let lock = try storage.coordinate()
    let marker = storage.baseURL.appending(path: ".last-cleanup")
    if let data = try? storage.read(marker), let last = try? JSONDecoder().decode(Date.self, from: data),
      now >= last, now.timeIntervalSince(last) < 300
    {
      lock.close()
      return nil
    }
    do {
      try storage.validate(marker, allowMissing: true)
      try JSONEncoder().encode(now).write(to: marker, options: .atomic)
    } catch {
      lock.close()
      throw error
    }
    lock.close()
    let preview = try preview(now: now)
    return try cleanup(candidates: preview.candidates.map(\.id), now: now)
  }

  /// Caller holds coordination and occupancy. A failed removal leaves a marker so the next
  /// inspection reports the unit instead of offering it again.
  private func remove(_ directory: URL) throws {
    _ = try storage.files(in: directory)
    do { try FileManager.default.removeItem(at: directory) } catch {
      let marker = directory.appending(path: ".cleanup-failed")
      if (try? storage.validate(marker, allowMissing: true)) != nil {
        try? Data("Incomplete cleanup; inspect this run manually.".utf8).write(to: marker, options: .atomic)
      }
      throw error
    }
  }

  private func inspect(_ directory: URL, now: Date, checkOccupancy: Bool = true) -> WorkflowHistoryEntry {
    let id = UUID(uuidString: directory.lastPathComponent)!
    let run = run(at: directory)
    var finished = run?.finishedAt
    var bytes: Int64 = 0
    var protection: String?
    var removable = false
    do {
      // Before the occupancy check: that check can create the lock file and change the folder.
      if run == nil { finished = try lastActivity(directory) }
      for file in try storage.files(in: directory) {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        bytes += (attributes[.size] as? NSNumber)?.int64Value ?? 0
      }
      guard !cleanupFailed(directory) else { throw WorkflowHistoryError.invalidRecord }
      if let run, !run.terminal {
        protection = "Active or unknown state"
      } else if let finish = finished, finish >= run?.startedAt ?? finish {
        removable = true
        if now.timeIntervalSince(finish) < WorkflowHistoryPreview.grace { protection = "24-hour diagnostic window" }
      } else {
        protection = "Missing or invalid finish time"
      }
      if checkOccupancy {
        let lock = try storage.occupy(directory)
        lock.close()
      }
    } catch WorkflowHistoryError.occupied {
      protection = "In use by a Prowl process"
      removable = false
    } catch {
      protection = "Unreadable or unsafe folder; size may be incomplete"
      removable = false
    }
    return WorkflowHistoryEntry(
      id: id, directory: directory, name: run?.name ?? id.uuidString, root: run?.root ?? "Unknown execution root",
      state: run?.state ?? "unknown", finishedAt: finished, bytes: bytes, protection: protection,
      removable: removable)
  }

  private func run(at directory: URL) -> WorkflowHistoryRun? {
    guard let id = UUID(uuidString: directory.lastPathComponent), let run = runs[id],
      run.directory == WorkflowHistoryStorage.relativePath(of: directory)
    else { return nil }
    return run
  }

  private func missing() -> [UUID] {
    runs.values.filter {
      $0.terminal && !FileManager.default.fileExists(atPath: storage.baseURL.appending(path: $0.directory).path)
    }.map(\.id)
  }

  /// When a run without a row ended. Prowl appends the last line of `log.md` when a run finishes;
  /// an action can give its own files any date.
  private func lastActivity(_ directory: URL) throws -> Date? {
    let log = directory.appending(path: "log.md")
    let path = FileManager.default.fileExists(atPath: log.path) ? log.path : directory.path
    return try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
  }

  private func cleanupFailed(_ directory: URL) -> Bool {
    FileManager.default.fileExists(atPath: directory.appending(path: ".cleanup-failed").path)
  }

  private func fingerprints(_ directory: URL) throws -> [String: String] {
    var result: [String: String] = [:]
    for file in try storage.files(in: directory) {
      let handle = try FileHandle(forReadingFrom: file)
      defer { try? handle.close() }
      var hash = SHA256()
      while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty { hash.update(data: chunk) }
      result[String(file.path.dropFirst(directory.path.count + 1))] = hash.finalize().map {
        String(format: "%02x", $0)
      }.joined()
    }
    return result
  }

  private func execute(_ executable: String, _ arguments: [String], in directory: URL? = nil) throws {
    let process = Process()
    process.currentDirectoryURL = directory
    process.executableURL = URL(filePath: executable)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw WorkflowHistoryError.exportFailed }
  }
}
