import ConcurrencyExtras
import Darwin
import Foundation

/// The reads of the disk that `LocalFolderBrowser` makes. A test can record them.
nonisolated struct LocalFileSystem: Sendable {
  enum EntryType: Equatable, Sendable {
    case directory
    case symbolicLink
    case other
  }

  enum OpenResult: Equatable, Sendable {
    case opened
    /// macOS refused the read (`EPERM`): the person, or a policy, denied this app the folder.
    case denied
    /// Any other failure, such as a folder that is gone.
    case failed
  }

  /// The type of the entry itself (`lstat`); nil when it does not exist. It reads the entry
  /// in its parent folder, not the inside of a folder.
  var entryType: @Sendable (String) -> EntryType?
  /// Opens the folder and closes it again. It reads the folder itself, so macOS can ask the
  /// person for a protected location; the call returns when the person answered.
  var open: @Sendable (String) -> OpenResult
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
    open: { path in
      guard let directory = opendir(path) else { return errno == EPERM ? .denied : .failed }
      closedir(directory)
      return .opened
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

/// The protected folders that folder commands try to open (docs-ai 099).
///
/// macOS can ask the person before an app reads a protected folder, and the read waits for
/// the answer. macOS shows one prompt at a time, so a second open would wait behind the
/// first and hold a read place of its own. One instance lives as long as the app and admits
/// one such open at a time. The next one waits until the first returns, which takes
/// milliseconds when macOS has decided. When the first has waited for `promptDelay`, it
/// waits for the person: the next one starts no read and answers `noAnswer`.
nonisolated final class LocalFolderAttempts: Sendable {
  /// When the open that is admitted now started; nil when none is.
  private let admitted = LockIsolated<ContinuousClock.Instant?>(nil)
  /// An open that takes longer than this waits for the person, not for the disk.
  private let promptDelay: Duration

  init(promptDelay: Duration = .seconds(1)) {
    self.promptDelay = promptDelay
  }

  enum Outcome: Equatable, Sendable {
    case opened
    case denied
    /// The open failed for another reason than macOS privacy.
    case failed
    /// An open has not returned: macOS is probably asking on the Mac, about this folder or
    /// about another one before it.
    case noAnswer
    /// The open waited for its turn, and no read place was free when the turn came.
    case busy
  }

  /// Opens `path`. `canAsk` is false for a folder that macOS never asks about (Library
  /// itself): it opens at once, also while another open waits for the person. `waiting` is
  /// called with true when this open starts to wait for its turn, and with false when the
  /// wait ends; it then answers whether the caller has a read place to go on.
  fileprivate func open(
    _ path: String, canAsk: Bool, with fileSystem: LocalFileSystem, waiting: (Bool) -> Bool
  ) -> Outcome {
    if canAsk {
      switch admit(waiting) {
      case .turn: break
      case .waitsForThePerson: return .noAnswer
      case .noReadPlace: return .busy
      }
    }
    defer { if canAsk { admitted.setValue(nil) } }
    switch fileSystem.open(path) {
    case .opened: return .opened
    case .denied: return .denied
    case .failed: return .failed
    }
  }

  private enum Admission {
    case turn
    /// The open before this one waits for the person.
    case waitsForThePerson
    /// The turn came, and the caller has no read place left to use it.
    case noReadPlace
  }

  /// Waits for the turn of this open. It blocks the calling thread, as the open itself
  /// does, but reads nothing meanwhile: `waiting` lets the caller give its read place to
  /// others for that time. The reads that go on after an open are limited by the caller,
  /// so a turn that comes when no read place is free is given back.
  private func admit(_ waiting: (Bool) -> Bool) -> Admission {
    var waits = false
    while true {
      let now = ContinuousClock.now
      // The start of the open before this one; nil when this one has the turn now.
      let earlier = admitted.withValue { admitted -> ContinuousClock.Instant? in
        guard let earlier = admitted else {
          admitted = now
          return nil
        }
        return earlier
      }
      guard let earlier else {
        if waits, !waiting(false) {
          admitted.setValue(nil)
          return .noReadPlace
        }
        return .turn
      }
      if now - earlier > promptDelay {
        if waits { _ = waiting(false) }
        return .waitsForThePerson
      }
      if !waits {
        waits = true
        _ = waiting(true)
      }
      Thread.sleep(forTimeInterval: 0.005)
    }
  }
}

/// The attempts of one command: the protected folders that it opened, and the one whose open
/// has not returned. The command reads the latter when its deadline passes: an open that
/// still waits then is a folder that waits for an answer on the Mac. A read that is slow
/// after its folder opened is not, as macOS had allowed that folder. This is the same range
/// as `LocalFolderAttempts` uses to refuse a second open.
nonisolated final class LocalFolderAttempt: Sendable {
  private struct State {
    var opened: [String] = []
    var opening: String?
  }

  private let attempts: LocalFolderAttempts
  private let state = LockIsolated(State())
  private let waitingForTurn: @Sendable (Bool) -> Bool

  /// `waitingForTurn` is called with true when an open of this command starts to wait for
  /// its turn, and with false when that wait ends. The command reads nothing in between.
  /// The answer to false says whether the command may read on.
  init(_ attempts: LocalFolderAttempts, waitingForTurn: @escaping @Sendable (Bool) -> Bool = { _ in true }) {
    self.attempts = attempts
    self.waitingForTurn = waitingForTurn
  }

  /// The protected folder whose open has not returned and can wait for the person. A slow
  /// open of a folder that macOS never asks about is not one.
  var waitingPath: String? { state.withValue(\.opening) }

  fileprivate var opened: [String] { state.withValue(\.opened) }

  fileprivate func open(
    _ path: String, canAsk: Bool, with fileSystem: LocalFileSystem
  ) -> LocalFolderAttempts.Outcome {
    if canAsk { state.withValue { $0.opening = path } }
    let outcome = attempts.open(path, canAsk: canAsk, with: fileSystem, waiting: waitingForTurn)
    state.withValue {
      $0.opening = nil
      if outcome == .opened { $0.opened.append(path) }
    }
    return outcome
  }
}

/// Reads folders on the Mac for a caller that is not at the Mac (docs-ai 099 B2).
///
/// macOS asks the person before an app reads Desktop, Documents, Downloads, Library (with
/// iCloud Drive) or a volume, and nobody may be at the Mac to answer. Most people have
/// allowed Prowl these folders already, so the browser tries a protected folder, but only
/// the one that the caller named:
/// - It reads inside a folder (lists it, tests for `.git`) when the folder is not in a
///   protected location, is inside a project that the Mac has, or is inside a protected
///   folder that this command opened. A folder with a protection of its own inside the
///   opened one (iCloud Drive and the cloud providers in Library) stays closed until the
///   caller names it.
/// - A command with an `attempt` opens the first protected folder on the requested path. The
///   open tells whether macOS allows the folder: it works, it is denied, or it does not
///   return while macOS asks on the Mac.
/// - A listing does not open the protected folders that it shows, and does not follow a link
///   into one: a listing of the home folder would else ask for each of them. Such a folder
///   gets only its name and `needsMac`, and the caller names it to try it.
/// - Without an `attempt` the browser opens no protected folder (`suggestions`).
nonisolated struct LocalFolderBrowser: Sendable {
  /// The home folder, without a trailing slash.
  let home: String
  /// The roots of the local projects that the Mac has, with links resolved.
  let projectRoots: [String]
  let fileSystem: LocalFileSystem
  /// The protected folders that this command may try to open; nil when it tries none.
  let attempt: LocalFolderAttempt?
  /// Each resolved project root, to the root as the app stores it.
  private let originalRootByResolved: [String: String]

  static let entryLimit = 2000
  static let suggestionLimit = 50
  /// Link hops before a path counts as not found, as `MAXSYMLINKS`.
  static let linkLimit = 32

  /// Resolves the links of `home` and of each project root, so that they compare with the
  /// resolved paths that `resolve` makes.
  init(
    home: String = NSHomeDirectory(), projectRoots: [String], fileSystem: LocalFileSystem = .live,
    attempt: LocalFolderAttempt? = nil
  ) {
    self.fileSystem = fileSystem
    self.attempt = attempt
    self.home = Self.trimmed(fileSystem.realPath(home) ?? home)
    let resolvedRoots = projectRoots.map { (Self.trimmed(fileSystem.realPath($0) ?? $0), $0) }
    self.projectRoots = resolvedRoots.map(\.0)
    self.originalRootByResolved = Dictionary(resolvedRoots, uniquingKeysWith: { first, _ in first })
  }

  enum Resolution: Equatable, Sendable {
    /// The folder, with links resolved. The browser can read inside it.
    case folder(String)
    /// The path, or the folder a link points to, is protected, and the browser did not try
    /// it. The value is the protected path that the browser stopped at.
    case needsMac(String)
    /// macOS does not let the app read this protected folder.
    case denied(String)
    /// An open of this protected folder has not returned: macOS is probably asking on the
    /// Mac.
    case noAnswer(String)
    /// The folder exists and cannot be opened, for another reason than macOS privacy.
    case unreadable(String)
    /// Too many reads run now: the folder was not opened.
    case busy
    case notFound(String)
    case notDirectory(String)
    case invalid
  }

  // MARK: - Policy

  /// The locations that macOS protects, below the home folder. Each is a boundary of its
  /// own: macOS decides about it apart from the others, also when one is inside another.
  var protectedRoots: [String] {
    ["Desktop", "Documents", "Downloads", "Library", "Library/Mobile Documents", "Library/CloudStorage"]
      .map { "\(home)/\($0)" }
  }

  /// The protected location that macOS decides about for `path`: the deepest protected root
  /// that holds it, or its volume. Nil outside every protected location. The value compares
  /// with other boundaries only.
  func protectionBoundary(of path: String) -> String? {
    let path = Self.comparable(path)
    if path.hasPrefix("/volumes/") {
      return "/volumes/" + (path.dropFirst("/volumes/".count).split(separator: "/").first ?? "")
    }
    return protectedRoots.map(Self.comparable)
      .filter { Self.isSameOrInside(path, $0) }
      .max { $0.count < $1.count }
  }

  /// Whether `path` is in a location that macOS protects. The test ignores case, as the
  /// default APFS volume does, so it errs to the protected side on a volume that does not.
  /// The exceptions for a project compare the path as it is, with its case.
  func isInProtectedLocation(_ path: String) -> Bool {
    protectionBoundary(of: path) != nil
  }

  /// Whether the browser may read inside `path`: list it, or test what it holds.
  func canRead(_ path: String) -> Bool {
    !isInProtectedLocation(path) || isInsideProject(path) || isInsideOpenedFolder(path)
  }

  /// Whether `path` is in a protected folder that this command opened, and macOS decides
  /// about both as one: an open of Library says nothing about iCloud Drive inside it.
  private func isInsideOpenedFolder(_ path: String) -> Bool {
    guard let attempt else { return false }
    let path = Self.trimmed(path)
    let boundary = protectionBoundary(of: path)
    return attempt.opened.contains { Self.isSameOrInside(path, $0) && protectionBoundary(of: $0) == boundary }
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

  /// Resolves each link of `path` in turn. The result is a folder that the browser can read.
  ///
  /// Before a path that it may not pass, it stops (`needsMac`), so it does not read inside a
  /// protected location, also not to resolve a link. With `attempting`, for a path that the
  /// caller named, it opens that folder first and goes on when macOS allows it.
  func resolve(_ path: String, attempting: Bool = false) -> Resolution {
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
      let passes = canPass(candidate)
      if !passes, !attempting || attempt == nil { return .needsMac(candidate) }
      // The entry is in a folder that the walk passed, so `lstat` reads nothing protected.
      guard let type = fileSystem.entryType(candidate) else { return .notFound(candidate) }
      if !passes, type == .directory {
        // `.` names no folder: `Library/./Mobile Documents` leads into iCloud Drive.
        let requested = "/" + (resolved + [component] + pending.filter { $0 != "." }).joined(separator: "/")
        if let stopped = tryToOpen(candidate, onTheWayTo: requested) { return stopped }
      }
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

  /// Opens a protected folder on a path that the caller named. Nil when the walk goes on;
  /// else why it stops. A link is not opened: its target is walked and tried there. A folder
  /// on the way to a protected folder with a protection of its own (Library, for iCloud
  /// Drive) is not opened either: the caller named the inner one, and one request makes one
  /// try.
  private func tryToOpen(_ folder: String, onTheWayTo requested: String) -> Resolution? {
    let boundary = protectionBoundary(of: folder)
    guard let attempt, protectionBoundary(of: requested) == boundary else { return nil }
    // macOS does not ask about Library itself, only about some folders in it.
    let canAsk = boundary != Self.comparable("\(home)/Library")
    switch attempt.open(folder, canAsk: canAsk, with: fileSystem) {
    case .opened: return nil
    case .denied: return .denied(folder)
    case .noAnswer: return .noAnswer(folder)
    case .failed: return .unreadable(folder)
    case .busy: return .busy
    }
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

  /// The subfolders of `path`, one level. Files are left out. `path` is the folder that the
  /// caller named, so a protected one is tried.
  func list(_ path: String) throws(ListError) -> Listing {
    let folder: String
    switch resolve(path, attempting: true) {
    case .folder(let resolved): folder = resolved
    case .unreadable(let path): throw .unreadable(path)
    case let other: throw .resolution(other)
    }
    let names: [String]
    do {
      names = try fileSystem.contents(folder)
    } catch {
      // A folder inside an opened one can have its own protection (iCloud Drive in Library).
      if isInProtectedLocation(folder), Self.isDenied(error) { throw .resolution(.denied(folder)) }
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
    case .needsMac, .denied, .noAnswer, .unreadable, .busy:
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

  /// Whether a read failed because macOS refused it (`EPERM`), as it does for a protected
  /// folder that the person denied.
  private static func isDenied(_ error: any Error) -> Bool {
    let error = error as NSError
    if error.domain == NSPOSIXErrorDomain { return error.code == Int(EPERM) }
    guard let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
    return underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(EPERM)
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
  /// The folder with links resolved; nil when the listing did not look inside it.
  let resolvedPath: String?
  let isRepository: Bool
  let isAccessible: Bool
  /// macOS protects the folder, and the listing did not open it.
  let needsMac: Bool
  var isHidden: Bool { name.hasPrefix(".") }
}
