import Darwin
import Foundation

/// The reads of the disk that `LocalFolderBrowser` makes. A test can record them.
nonisolated struct LocalFileSystem: Sendable {
  enum EntryType: Equatable, Sendable {
    case directory
    case symbolicLink
    case other
  }

  /// The type of the entry itself (`lstat`); nil when it does not exist. It reads the entry
  /// in its parent folder, not the inside of a folder.
  var entryType: @Sendable (String) -> EntryType?
  /// The target of a symbolic link (`readlink`).
  var linkTarget: @Sendable (String) -> String?
  /// The names in a folder. It reads the inside of the folder.
  var contents: @Sendable (String) throws -> [String]
  /// Whether the folder can be opened and listed. It reads the folder itself.
  var isAccessible: @Sendable (String) -> Bool
  /// The modification date of an entry, without following a link. Used inside a folder that
  /// can be read.
  var modificationDate: @Sendable (String) -> Date?
  /// The path with every link resolved; nil when it does not exist.
  var realPath: @Sendable (String) -> String?
  /// The text of a small file, such as a `.git` file. Used inside a folder that can be read.
  var readText: @Sendable (String) -> String?

  static let live = LocalFileSystem(
    entryType: { path in
      var info = stat()
      guard lstat(path, &info) == 0 else { return nil }
      switch info.st_mode & S_IFMT {
      case S_IFDIR: return .directory
      case S_IFLNK: return .symbolicLink
      default: return .other
      }
    },
    linkTarget: { try? FileManager.default.destinationOfSymbolicLink(atPath: $0) },
    contents: { try FileManager.default.contentsOfDirectory(atPath: $0) },
    isAccessible: { access($0, R_OK | X_OK) == 0 },
    modificationDate: { (try? FileManager.default.attributesOfItem(atPath: $0))?[.modificationDate] as? Date },
    realPath: { path in
      guard let resolved = Darwin.realpath(path, nil) else { return nil }
      defer { free(resolved) }
      return String(cString: resolved)
    },
    readText: { path in
      guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
      defer { try? handle.close() }
      // A `.git` file or a `commondir` file holds one path.
      guard let data = try? handle.read(upToCount: 4096) else { return nil }
      return String(data: data, encoding: .utf8)
    }
  )
}

/// Reads folders on the Mac for a caller that is not at the Mac (docs-ai 099 B2).
///
/// macOS asks the person before an app reads Desktop, Documents, Downloads, Library (with
/// iCloud Drive) or a volume. Nobody is at the Mac to answer, and a person who returns to an
/// unexplained prompt can deny it, which macOS remembers. So the browser tests each path
/// before it reads it:
/// - It reads inside a folder (lists it, tests for `.git`) only when the folder is not in a
///   protected location, or is inside a project that the Mac has.
/// - It passes through a protected folder (one `lstat` of each component) only on the way to
///   such a project. It does not list that folder.
/// - It does not follow a link into a protected location. A protected folder gets only its
///   name and `needsMac`.
nonisolated struct LocalFolderBrowser: Sendable {
  /// The home folder, without a trailing slash.
  let home: String
  /// The roots of the local projects that the Mac has, with links resolved.
  let projectRoots: [String]
  let fileSystem: LocalFileSystem
  /// Each resolved project root, to the root as the app stores it.
  private let originalRootByResolved: [String: String]

  static let entryLimit = 2000
  static let suggestionLimit = 50
  /// Link hops before a path counts as not found, as `MAXSYMLINKS`.
  static let linkLimit = 32

  /// Resolves the links of `home` and of each project root, so that they compare with the
  /// resolved paths that `resolve` makes.
  init(home: String = NSHomeDirectory(), projectRoots: [String], fileSystem: LocalFileSystem = .live) {
    self.fileSystem = fileSystem
    self.home = Self.trimmed(fileSystem.realPath(home) ?? home)
    let resolvedRoots = projectRoots.map { (Self.trimmed(fileSystem.realPath($0) ?? $0), $0) }
    self.projectRoots = resolvedRoots.map(\.0)
    self.originalRootByResolved = Dictionary(resolvedRoots, uniquingKeysWith: { first, _ in first })
  }

  enum Resolution: Equatable, Sendable {
    /// The folder, with links resolved. The browser can read inside it.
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

  /// Whether `path` is in a location that macOS protects. The test ignores case, as the
  /// default APFS volume does, so it errs to the protected side on a volume that does not.
  /// The exceptions for a project compare the path as it is, with its case.
  func isInProtectedLocation(_ path: String) -> Bool {
    let path = Self.comparable(path)
    if path.hasPrefix("/volumes/") { return true }
    return protectedRoots.contains { Self.isSameOrInside(path, Self.comparable($0)) }
  }

  /// Whether the browser may read inside `path`: list it, or test what it holds.
  func canRead(_ path: String) -> Bool {
    !isInProtectedLocation(path) || isInsideProject(path)
  }

  /// Whether the browser may pass `path` (one `lstat`) on the way to a deeper path: it can
  /// read it, or it is on the way to a project.
  func canPass(_ path: String) -> Bool {
    canRead(path) || projectRoots.contains { Self.isSameOrInside($0, Self.trimmed(path)) }
  }

  private func isInsideProject(_ path: String) -> Bool {
    let path = Self.trimmed(path)
    return projectRoots.contains { Self.isSameOrInside(path, $0) }
  }

  /// The project root that `folder` is, as the app stores it; nil when `folder` is not the
  /// root of a project that the Mac has.
  func registeredRoot(_ folder: String) -> String? {
    originalRootByResolved[Self.trimmed(folder)]
  }

  // MARK: - Git metadata

  /// The Git metadata that `git` reads for `folder`, outside the folders above it: a `.git`
  /// file or link in the folder or above points to the Git folder of a linked worktree or a
  /// submodule, and that folder can point to a common Git folder. Returns the first of these
  /// that the browser may not read, or nil when it may read all of them.
  func unreadableGitMetadata(for folder: String) -> String? {
    var current = Self.trimmed(folder)
    while canRead(current) {
      let marker = current == "/" ? "/.git" : "\(current)/.git"
      switch fileSystem.entryType(marker) {
      case .directory?:
        return nil
      case .symbolicLink?:
        guard let target = fileSystem.linkTarget(marker) else { return marker }
        return unreadableGitFolder(Self.absolute(target, base: current))
      case .other?:
        guard let text = fileSystem.readText(marker), let gitDir = Self.gitDirectory(in: text) else { return marker }
        return unreadableGitFolder(Self.absolute(gitDir, base: current))
      case nil:
        if isRepository(current) { return nil }
      }
      let parent = (current as NSString).deletingLastPathComponent
      if parent.isEmpty || parent == current { return nil }
      current = parent
    }
    return nil
  }

  /// `gitDir` and the common Git folder that its `commondir` names, when the browser cannot
  /// read one of them.
  private func unreadableGitFolder(_ gitDir: String) -> String? {
    guard case .folder(let resolved) = resolve(gitDir) else { return gitDir }
    // `commondir` is a file in the Git folder, which the browser can read. A Git folder
    // without it is its own common folder. A `commondir` that is not a plain file, or that
    // cannot be read, leaves the common folder unknown, so it counts as unreadable.
    let commonDirFile = "\(resolved)/commondir"
    switch fileSystem.entryType(commonDirFile) {
    case nil:
      return nil
    case .other?:
      guard let text = fileSystem.readText(commonDirFile) else { return commonDirFile }
      let commonDir = Self.absolute(text.trimmingCharacters(in: .whitespacesAndNewlines), base: resolved)
      guard case .folder = resolve(commonDir) else { return commonDir }
      return nil
    case .directory?, .symbolicLink?:
      return commonDirFile
    }
  }

  /// The path after `gitdir: ` in the text of a `.git` file.
  private static func gitDirectory(in text: String) -> String? {
    let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    guard line.hasPrefix("gitdir:") else { return nil }
    let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
    return path.isEmpty ? nil : path
  }

  private static func absolute(_ path: String, base: String) -> String {
    path.hasPrefix("/") ? path : (base as NSString).appendingPathComponent(path)
  }

  // MARK: - Resolve

  /// Resolves each link of `path` in turn. It stops before a path that it may not pass, so it
  /// does not read inside a protected location, also not to resolve a link. The result is a
  /// folder that the browser can read.
  func resolve(_ path: String) -> Resolution {
    guard path.hasPrefix("/") else { return .invalid }
    var pending = Self.components(path)
    var resolved: [String] = []
    var hops = 0
    var lastType = LocalFileSystem.EntryType.directory
    while !pending.isEmpty {
      let component = pending.removeFirst()
      if component == "." { continue }
      if component == ".." {
        _ = resolved.popLast()
        lastType = .directory
        continue
      }
      let candidate = "/" + (resolved + [component]).joined(separator: "/")
      if !canPass(candidate) { return .needsMac(candidate) }
      guard let type = fileSystem.entryType(candidate) else { return .notFound(candidate) }
      if type == .symbolicLink {
        hops += 1
        guard hops <= Self.linkLimit, let target = fileSystem.linkTarget(candidate) else {
          return .notFound(candidate)
        }
        if target.hasPrefix("/") { resolved = [] }
        pending = Self.components(target) + pending
        continue
      }
      // Only a folder can hold the next component.
      if !pending.isEmpty, type != .directory { return .notDirectory(candidate) }
      resolved.append(component)
      lastType = type
    }
    let folder = "/" + resolved.joined(separator: "/")
    if !canRead(folder) { return .needsMac(folder) }
    return lastType == .directory ? .folder(folder) : .notDirectory(folder)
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
      names = try fileSystem.contents(folder)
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
    guard canRead(path) else {
      // Reads only the entry in the listed folder, not the folder itself.
      guard let type = fileSystem.entryType(path), type != .other else { return nil }
      return LocalFolderEntry(
        name: name, path: path, resolvedPath: nil, isRepository: false, isAccessible: false, needsMac: true)
    }
    switch resolve(path) {
    case .folder(let resolved):
      let isAccessible = fileSystem.isAccessible(resolved)
      return LocalFolderEntry(
        name: name,
        path: path,
        resolvedPath: resolved,
        isRepository: isAccessible && name != ".git" && isRepository(resolved),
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
  /// projects yet; newest first. A folder in a protected location is not listed, also when
  /// it holds a project.
  func suggestions() -> [Suggestion] {
    let addedRoots = Set(projectRoots)
    var parents: [String] = []
    for root in projectRoots {
      let parent = (root as NSString).deletingLastPathComponent
      if !parent.isEmpty, canRead(parent), !parents.contains(parent) { parents.append(parent) }
    }
    var seen = Set<String>()
    var suggestions: [Suggestion] = []
    for parent in parents {
      guard let listing = try? list(parent) else { continue }
      for entry in listing.entries where entry.isRepository && !entry.needsMac {
        guard let resolved = entry.resolvedPath, !addedRoots.contains(resolved), seen.insert(resolved).inserted
        else { continue }
        suggestions.append(
          Suggestion(
            path: resolved, name: entry.name, parentPath: listing.path,
            modifiedAt: fileSystem.modificationDate("\(resolved)/.git")))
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

  /// A folder with `.git`, or a bare repository. The caller tested that it can read `path`.
  /// It tests the entries with `lstat` and follows no link, as a link can lead into a
  /// protected location.
  private func isRepository(_ path: String) -> Bool {
    if fileSystem.entryType("\(path)/.git") != nil { return true }
    return fileSystem.entryType("\(path)/HEAD") == .other && fileSystem.entryType("\(path)/objects") == .directory
      && fileSystem.entryType("\(path)/refs") == .directory
  }

  private static func components(_ path: String) -> [String] {
    path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
  }

  private static func trimmed(_ path: String) -> String {
    var path = path
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    return path
  }

  /// The path to compare: lower case, and without `/System/Volumes/Data`, which holds the
  /// same files as `/` (a firmlink).
  private static func comparable(_ path: String) -> String {
    let lowered = trimmed(path).lowercased()
    let prefix = "/system/volumes/data"
    guard lowered == prefix || lowered.hasPrefix(prefix + "/") else { return lowered }
    let rest = String(lowered.dropFirst(prefix.count))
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
