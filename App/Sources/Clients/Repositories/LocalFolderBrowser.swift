import Darwin
import Foundation

/// Reads folders on the Mac for a caller that is not at the Mac (docs-ai 099 B2).
///
/// macOS asks the person before an app reads Desktop, Documents, Downloads, Library (with
/// iCloud Drive) or a volume. Nobody is at the Mac to answer, and a person who returns to an
/// unexplained prompt can deny it, which macOS remembers. So the browser applies its policy
/// before each read: it never reads inside a protected location, and it never follows a link
/// into one. A protected folder only gets its name and `needsMac`.
nonisolated struct LocalFolderBrowser: Sendable {
  /// The home folder, without a trailing slash.
  let home: String
  /// The roots of the local projects that the Mac has. A path inside one of them is not
  /// protected: the person already added it on the Mac.
  let projectRoots: [String]

  static let entryLimit = 2000
  static let suggestionLimit = 50
  /// Link hops before a path counts as not found, as `MAXSYMLINKS`.
  static let linkLimit = 32

  /// Resolves the links of `home` and of each project root, so that they compare with the
  /// resolved paths that `resolve` makes.
  init(home: String = NSHomeDirectory(), projectRoots: [String]) {
    self.home = Self.trimmed(Self.realPath(home) ?? home)
    self.projectRoots = projectRoots.map { Self.trimmed(Self.realPath($0) ?? $0) }
  }

  enum Resolution: Equatable, Sendable {
    /// The folder, with links resolved.
    case folder(String)
    /// The path, or the folder a link points to, is protected. The value is the protected
    /// path that the browser stopped at.
    case needsMac(String)
    case notFound(String)
    case notDirectory(String)
    case invalid
  }

  // MARK: - Policy

  /// The locations that macOS protects, below the home folder.
  var protectedRoots: [String] {
    ["Desktop", "Documents", "Downloads", "Library"].map { "\(home)/\($0)" }
  }

  /// Whether the browser must not read `path`. A path inside a project root, or on the way to
  /// one, is not protected. The test ignores case, as the default APFS volume does.
  func isProtected(_ path: String) -> Bool {
    let path = Self.dataVolumeAlias(Self.trimmed(path)).lowercased()
    for root in projectRoots.map({ $0.lowercased() })
    where Self.isSameOrInside(path, root) || Self.isSameOrInside(root, path) {
      return false
    }
    if path.hasPrefix("/volumes/") { return true }
    return protectedRoots.contains { Self.isSameOrInside(path, $0.lowercased()) }
  }

  // MARK: - Resolve

  /// Resolves each link of `path` in turn. It stops before the first protected path, so it
  /// does not read inside it, also not to resolve a link.
  func resolve(_ path: String) -> Resolution {
    guard path.hasPrefix("/") else { return .invalid }
    var pending = Self.components(path)
    var resolved: [String] = []
    var hops = 0
    var lastType: mode_t = S_IFDIR
    while !pending.isEmpty {
      let component = pending.removeFirst()
      if component == "." { continue }
      if component == ".." {
        _ = resolved.popLast()
        lastType = S_IFDIR
        continue
      }
      let candidate = "/" + (resolved + [component]).joined(separator: "/")
      if isProtected(candidate) { return .needsMac(candidate) }
      var info = stat()
      guard lstat(candidate, &info) == 0 else { return .notFound(candidate) }
      let type = info.st_mode & S_IFMT
      if type == S_IFLNK {
        hops += 1
        guard hops <= Self.linkLimit, let target = Self.linkTarget(candidate) else { return .notFound(candidate) }
        if target.hasPrefix("/") { resolved = [] }
        pending = Self.components(target) + pending
        continue
      }
      // Only a folder can hold the next component.
      if !pending.isEmpty, type != S_IFDIR { return .notDirectory(candidate) }
      resolved.append(component)
      lastType = type
    }
    let folder = "/" + resolved.joined(separator: "/")
    if isProtected(folder) { return .needsMac(folder) }
    return lastType == S_IFDIR ? .folder(folder) : .notDirectory(folder)
  }

  // MARK: - List

  struct Listing: Equatable, Sendable {
    let path: String
    let entries: [LocalFolderEntry]
    let omittedCount: Int
  }

  enum ListError: Error, Equatable {
    case resolution(Resolution)
    case unreadable(String)
  }

  /// The subfolders of `path`, one level. Files are left out.
  func list(_ path: String) throws(ListError) -> Listing {
    let folder: String
    switch resolve(path) {
    case .folder(let resolved): folder = resolved
    case let other: throw .resolution(other)
    }
    let names: [String]
    do {
      names = try FileManager.default.contentsOfDirectory(atPath: folder)
    } catch {
      throw .unreadable(folder)
    }
    var entries: [LocalFolderEntry] = []
    for name in names where !name.contains("/") {
      let childPath = folder == "/" ? "/\(name)" : "\(folder)/\(name)"
      guard let entry = entry(named: name, at: childPath) else { continue }
      entries.append(entry)
    }
    entries.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    let omittedCount = max(0, entries.count - Self.entryLimit)
    return Listing(path: folder, entries: Array(entries.prefix(Self.entryLimit)), omittedCount: omittedCount)
  }

  /// One child of a listing, or nil when it is not a folder.
  private func entry(named name: String, at path: String) -> LocalFolderEntry? {
    if isProtected(path) {
      // Reads only the entry in the parent folder, not the folder itself.
      var info = stat()
      guard lstat(path, &info) == 0 else { return nil }
      let type = info.st_mode & S_IFMT
      guard type == S_IFDIR || type == S_IFLNK else { return nil }
      return LocalFolderEntry(
        name: name, path: path, resolvedPath: nil, isRepository: false, isAccessible: false, needsMac: true)
    }
    switch resolve(path) {
    case .folder(let resolved):
      let isAccessible = access(resolved, R_OK | X_OK) == 0
      return LocalFolderEntry(
        name: name,
        path: path,
        resolvedPath: resolved,
        isRepository: isAccessible && name != ".git" && Self.isRepository(resolved),
        isAccessible: isAccessible,
        needsMac: false
      )
    case .needsMac:
      return LocalFolderEntry(
        name: name, path: path, resolvedPath: nil, isRepository: false, isAccessible: false, needsMac: true)
    case .notFound, .notDirectory, .invalid:
      return nil
    }
  }

  // MARK: - Suggest

  struct Suggestion: Equatable, Sendable {
    let path: String
    let name: String
    let parentPath: String
    let modifiedAt: Date?
  }

  /// Git repositories in the folders that hold the projects, one level, that are not
  /// projects yet; newest first.
  func suggestions() -> [Suggestion] {
    let addedRoots = Set(projectRoots.map { $0.lowercased() })
    var parents: [String] = []
    for root in projectRoots {
      let parent = (root as NSString).deletingLastPathComponent
      if !parent.isEmpty, !parents.contains(parent) { parents.append(parent) }
    }
    var seen = Set<String>()
    var suggestions: [Suggestion] = []
    for parent in parents {
      guard let listing = try? list(parent) else { continue }
      for entry in listing.entries where entry.isRepository && !entry.needsMac {
        guard let resolved = entry.resolvedPath, !addedRoots.contains(resolved.lowercased()),
          seen.insert(resolved).inserted
        else { continue }
        let gitPath = "\(resolved)/.git"
        let modifiedAt = (try? FileManager.default.attributesOfItem(atPath: gitPath))?[.modificationDate] as? Date
        suggestions.append(
          Suggestion(path: resolved, name: entry.name, parentPath: listing.path, modifiedAt: modifiedAt))
      }
    }
    suggestions.sort { lhs, rhs in
      switch (lhs.modifiedAt, rhs.modifiedAt) {
      case (let lhs?, let rhs?): lhs > rhs
      case (.some, nil): true
      case (nil, .some): false
      case (nil, nil): lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
      }
    }
    return Array(suggestions.prefix(Self.suggestionLimit))
  }

  // MARK: - Helpers

  /// A folder with `.git`, or a bare repository.
  static func isRepository(_ path: String) -> Bool {
    let fileManager = FileManager.default
    if fileManager.fileExists(atPath: "\(path)/.git") { return true }
    var isDirectory: ObjCBool = false
    let hasHead = fileManager.fileExists(atPath: "\(path)/HEAD", isDirectory: &isDirectory) && !isDirectory.boolValue
    return hasHead && fileManager.fileExists(atPath: "\(path)/objects")
      && fileManager.fileExists(atPath: "\(path)/refs")
  }

  private static func realPath(_ path: String) -> String? {
    guard let resolved = Darwin.realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  private static func linkTarget(_ path: String) -> String? {
    try? FileManager.default.destinationOfSymbolicLink(atPath: path)
  }

  private static func components(_ path: String) -> [String] {
    path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
  }

  private static func trimmed(_ path: String) -> String {
    var path = path
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    return path
  }

  /// `/System/Volumes/Data` holds the same files as `/` (a firmlink), so a path through it
  /// is tested as the same path without it.
  private static func dataVolumeAlias(_ path: String) -> String {
    let prefix = "/system/volumes/data"
    let lowered = path.lowercased()
    guard lowered == prefix || lowered.hasPrefix(prefix + "/") else { return path }
    let rest = String(path.dropFirst(prefix.count))
    return rest.isEmpty ? "/" : rest
  }

  private static func isSameOrInside(_ path: String, _ root: String) -> Bool {
    path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
  }
}

/// One subfolder of a `LocalFolderBrowser` listing.
nonisolated struct LocalFolderEntry: Equatable, Sendable {
  let name: String
  /// The folder as listed: the path of the listing plus `name`.
  let path: String
  /// The folder with links resolved; nil when it needs the Mac.
  let resolvedPath: String?
  let isRepository: Bool
  let isAccessible: Bool
  let needsMac: Bool
  var isHidden: Bool { name.hasPrefix(".") }
}
