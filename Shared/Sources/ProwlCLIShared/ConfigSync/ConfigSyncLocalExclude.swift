import Foundation

/// Exact lines in `.git/info/exclude` of a repository. The file stays on this Mac and needs no
/// commit. Bytes, not text: the file can hold comments in any encoding, and its other rules must
/// stay as they are.
nonisolated public enum ConfigSyncLocalExclude {
  public static func contains(_ line: String, in repository: URL) -> Bool {
    guard let current = try? Data(contentsOf: file(in: repository)) else { return false }
    return lines(current).contains(Data(line.utf8))
  }

  /// Appends `line` when the file does not have it yet.
  public static func add(_ line: String, in repository: URL) throws {
    let exclude = file(in: repository)
    try FileManager.default.createDirectory(at: exclude.deletingLastPathComponent(), withIntermediateDirectories: true)
    var current = try read(exclude)
    guard !lines(current).contains(Data(line.utf8)) else { return }
    if let last = current.last, last != UInt8(ascii: "\n") { current.append(UInt8(ascii: "\n")) }
    current.append(Data((line + "\n").utf8))
    try current.write(to: exclude, options: [.atomic])
  }

  /// Removes each line that is exactly `line`. All other bytes stay.
  public static func remove(_ line: String, in repository: URL) throws {
    let exclude = file(in: repository)
    let current = try read(exclude)
    let parts = current.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { Data($0) }
    let kept = parts.filter { $0 != Data(line.utf8) }
    guard kept.count != parts.count else { return }
    try Data(kept.joined(separator: [UInt8(ascii: "\n")])).write(to: exclude, options: [.atomic])
  }

  private static func file(in repository: URL) -> URL {
    repository.appending(path: ".git/info/exclude", directoryHint: .notDirectory)
  }

  private static func read(_ exclude: URL) throws -> Data {
    do {
      return try Data(contentsOf: exclude)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return Data()
    }
  }

  private static func lines(_ data: Data) -> [Data] {
    data.split(separator: UInt8(ascii: "\n")).map { Data($0) }
  }
}
