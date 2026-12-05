import ConcurrencyExtras
import Foundation
import Testing

@testable import Prowl

/// The folder policy and the folder reads for a remote caller (docs-ai 099 B2). A temporary
/// folder stands in for the home folder, so its `Documents` is "protected".
struct LocalFolderBrowserTests {
  private let home: URL
  private let fileManager = FileManager.default

  init() throws {
    let folder = fileManager.temporaryDirectory.appending(path: "prowl-folders-\(UUID().uuidString)")
    try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
    home = folder.realPath
  }

  private var homePath: String { home.path(percentEncoded: false).trimmingTrailingSlash }

  private func makeFolder(_ relative: String, repository: Bool = false) throws -> String {
    let url = home.appending(path: relative)
    try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
    if repository {
      try fileManager.createDirectory(at: url.appending(path: ".git"), withIntermediateDirectories: true)
    }
    return url.path(percentEncoded: false).trimmingTrailingSlash
  }

  private func makeLink(_ relative: String, to destination: String) throws -> String {
    let path = "\(homePath)/\(relative)"
    try fileManager.createSymbolicLink(atPath: path, withDestinationPath: destination)
    return path
  }

  private func browser(projects: [String] = []) -> LocalFolderBrowser {
    LocalFolderBrowser(home: homePath, projectRoots: projects)
  }

  @Test func protectedLocationsIgnoreCaseAndTheDataVolumePath() {
    let browser = browser()
    #expect(browser.isInProtectedLocation("\(homePath)/Documents"))
    #expect(browser.isInProtectedLocation("\(homePath)/documents/app"))
    #expect(browser.isInProtectedLocation("\(homePath)/Library/Mobile Documents/x"))
    #expect(browser.isInProtectedLocation("/System/Volumes/Data\(homePath)/Desktop"))
    #expect(browser.isInProtectedLocation("/Volumes/Backup"))
    #expect(!browser.isInProtectedLocation("/Volumes"))
    #expect(!browser.isInProtectedLocation(homePath))
    #expect(!browser.isInProtectedLocation("\(homePath)/Projects"))
    #expect(!browser.isInProtectedLocation("\(homePath)/DocumentsArchive"))
  }

  /// The browser reads inside a project in a protected location, and passes the folders on
  /// the way to it, but does not read those folders.
  @Test func aProjectInAProtectedLocationCanBeReadButNotItsParent() {
    let project = "\(homePath)/Documents/app"
    let browser = browser(projects: [project])
    #expect(browser.canRead("\(project)/Sources"))
    #expect(browser.canPass("\(homePath)/Documents"))
    #expect(!browser.canRead("\(homePath)/Documents"))
    #expect(!browser.canPass("\(homePath)/Documents/other"))
  }

  /// No read of the inside of a protected folder: not to list it, not to test for `.git`,
  /// not for a date. Only the folders on the way to a project get one `lstat`.
  @Test func noCallReadsInsideAProtectedFolder() throws {
    let project = try makeFolder("Documents/app", repository: true)
    _ = try makeFolder("Documents/other", repository: true)
    _ = try makeFolder("code/lib", repository: true)
    let code = try makeFolder("code/tool", repository: true)
    _ = try makeLink("code/docs-link", to: "\(homePath)/Documents/other")
    let recorder = FileSystemRecorder()
    let browser = LocalFolderBrowser(
      home: homePath, projectRoots: [project, code], fileSystem: recorder.fileSystem)

    _ = browser.resolve(project)
    _ = try browser.list(homePath)
    _ = try browser.list("\(homePath)/code")
    _ = try? browser.list("\(homePath)/Documents")
    _ = browser.resolve("\(homePath)/code/docs-link")
    _ = browser.suggestions()

    let documents = "\(homePath)/Documents"
    let insideReads = recorder.reads.filter { call in
      call.path.hasPrefix(documents + "/") && !call.path.hasPrefix(project + "/") && call.path != project
        || call.path == documents && call.kind != "entryType"
    }
    #expect(insideReads.isEmpty, "\(insideReads)")
    #expect(recorder.reads.contains { $0 == .init(kind: "entryType", path: documents) })
  }

  @Test func resolveStopsAtTheFirstProtectedPath() throws {
    _ = try makeFolder("Documents/secret")
    #expect(browser().resolve("\(homePath)/Documents/secret") == .needsMac("\(homePath)/Documents"))
  }

  @Test func resolveDoesNotFollowALinkIntoAProtectedLocation() throws {
    let secret = try makeFolder("Documents/secret")
    _ = try makeFolder("Projects")
    _ = try makeLink("Projects/secret-link", to: secret)
    #expect(browser().resolve("\(homePath)/Projects/secret-link") == .needsMac("\(homePath)/Documents"))
  }

  @Test func resolveFollowsLinksAndReportsMissingAndFiles() throws {
    let target = try makeFolder("Projects/app")
    _ = try makeLink("app-link", to: target)
    fileManager.createFile(atPath: "\(homePath)/notes.txt", contents: Data())
    let browser = browser()

    #expect(browser.resolve("\(homePath)/app-link") == .folder(target))
    #expect(browser.resolve("\(homePath)/Projects/./app/..") == .folder("\(homePath)/Projects"))
    #expect(browser.resolve("\(homePath)/missing") == .notFound("\(homePath)/missing"))
    #expect(browser.resolve("\(homePath)/notes.txt") == .notDirectory("\(homePath)/notes.txt"))
    #expect(browser.resolve("relative/path") == .invalid)
  }

  @Test func resolveReadsAProjectInAProtectedLocation() throws {
    let project = try makeFolder("Documents/app")
    #expect(browser(projects: [project]).resolve(project) == .folder(project))
  }

  @Test func listMarksProtectedAndLinkedFoldersWithoutReadingThem() throws {
    _ = try makeFolder("Documents/secret")
    let repository = try makeFolder("code", repository: true)
    _ = try makeFolder(".config")
    _ = try makeFolder("plain")
    _ = try makeLink("secret-link", to: "\(homePath)/Documents/secret")
    _ = try makeLink("code-link", to: repository)
    fileManager.createFile(atPath: "\(homePath)/notes.txt", contents: Data())

    let listing = try browser(projects: [repository]).list(homePath)

    #expect(listing.path == homePath)
    #expect(listing.entries.map(\.name) == [".config", "code", "code-link", "Documents", "plain", "secret-link"])
    let byName = Dictionary(listing.entries.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    #expect(byName["Documents"]?.needsMac == true)
    #expect(byName["Documents"]?.isRepository == false)
    #expect(byName["secret-link"]?.needsMac == true)
    #expect(byName["code"]?.isRepository == true)
    #expect(byName["code-link"]?.resolvedPath == repository)
    #expect(byName["plain"]?.isRepository == false)
    #expect(byName[".config"]?.isHidden == true)
  }

  @Test func listOfAProtectedFolderNeedsTheMac() throws {
    _ = try makeFolder("Downloads")
    #expect(throws: LocalFolderBrowser.ListError.resolution(.needsMac("\(homePath)/Downloads"))) {
      try browser().list("\(homePath)/Downloads")
    }
  }

  // MARK: - Tries (a command that names a protected folder)

  private func tryingBrowser(
    projects: [String] = [], open: (@Sendable (String) -> LocalFileSystem.OpenResult)? = nil,
    attempts: LocalFolderAttempts = LocalFolderAttempts()
  ) -> LocalFolderBrowser {
    var fileSystem = LocalFileSystem.live
    if let open { fileSystem.open = open }
    return LocalFolderBrowser(
      home: homePath, projectRoots: projects, fileSystem: fileSystem, attempt: LocalFolderAttempt(attempts))
  }

  @Test func aNamedProtectedFolderIsOpenedAndThenRead() throws {
    _ = try makeFolder("Documents/app", repository: true)
    _ = try makeFolder("Downloads")
    let browser = tryingBrowser()
    let documents = "\(homePath)/Documents"

    let listing = try browser.list(documents)

    #expect(listing.entries.map(\.name) == ["app"])
    #expect(listing.entries.first?.isRepository == true)
    #expect(listing.entries.first?.needsMac == false)
    #expect(browser.attempt?.waitingPath == nil)
    #expect(browser.canRead("\(documents)/app"))
    // The try is for the folder that was named, not for the other protected folders.
    #expect(!browser.canRead("\(homePath)/Downloads"))
    #expect(browser.resolve("\(documents)/app", attempting: true) == .folder("\(documents)/app"))
  }

  @Test func aDeniedProtectedFolderIsNotRead() throws {
    _ = try makeFolder("Documents/app")
    let documents = "\(homePath)/Documents"
    let browser = tryingBrowser(open: { _ in .denied })

    #expect(browser.resolve("\(documents)/app", attempting: true) == .denied(documents))
    #expect(throws: LocalFolderBrowser.ListError.resolution(.denied(documents))) {
      try browser.list(documents)
    }
    #expect(!browser.canRead(documents))
  }

  /// A listing of the home folder names no protected folder: it opens none, also not behind
  /// a link, and each stays `needsMac`.
  @Test func aListingTriesOnlyTheFolderThatWasNamed() throws {
    let secret = try makeFolder("Documents/secret")
    _ = try makeLink("secret-link", to: secret)
    let opened = LockIsolated<[String]>([])
    let browser = tryingBrowser(open: { path in
      opened.withValue { $0.append(path) }
      return .opened
    })

    let listing = try browser.list(homePath)

    #expect(listing.entries.map(\.name) == ["Documents", "secret-link"])
    #expect(listing.entries.map(\.needsMac) == [true, true])
    #expect(opened.value.isEmpty)
  }

  /// Library opens, and iCloud Drive inside it has a protection of its own: the listing of
  /// Library gives its name only and reads nothing in it. Naming it tries it.
  @Test func anOpenedFolderDoesNotOpenAProtectedFolderInsideIt() throws {
    _ = try makeFolder("Library/Application Support/app", repository: true)
    let cloud = try makeFolder("Library/Mobile Documents")
    _ = try makeFolder("Library/Mobile Documents/notes", repository: true)
    let recorder = FileSystemRecorder()
    let browser = LocalFolderBrowser(
      home: homePath, projectRoots: [], fileSystem: recorder.fileSystem,
      attempt: LocalFolderAttempt(LocalFolderAttempts()))

    let listing = try browser.list("\(homePath)/Library")

    let byName = Dictionary(listing.entries.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    #expect(byName["Application Support"]?.needsMac == false)
    #expect(byName["Mobile Documents"]?.needsMac == true)
    #expect(byName["Mobile Documents"]?.isAccessible == false)
    #expect(!browser.canRead(cloud))
    // Only the entry itself was read (`lstat` in Library), nothing of or in the folder.
    let cloudReads = recorder.reads.filter { $0.path == cloud || $0.path.hasPrefix(cloud + "/") }
    #expect(cloudReads == [.init(kind: "entryType", path: cloud)], "\(cloudReads)")

    // Naming it tries it, with one open: the path passes Library and opens only iCloud Drive.
    let named = FileSystemRecorder()
    let fresh = LocalFolderBrowser(
      home: homePath, projectRoots: [], fileSystem: named.fileSystem,
      attempt: LocalFolderAttempt(LocalFolderAttempts()))
    #expect(try fresh.list(cloud).entries.map(\.name) == ["notes"])
    #expect(named.reads.filter { $0.kind == "open" } == [.init(kind: "open", path: cloud)])
    // A `.` in the path names no folder and changes nothing.
    let dotted = FileSystemRecorder()
    let withDot = LocalFolderBrowser(
      home: homePath, projectRoots: [], fileSystem: dotted.fileSystem,
      attempt: LocalFolderAttempt(LocalFolderAttempts()))
    #expect(withDot.resolve("\(homePath)/Library/./Mobile Documents/.", attempting: true) == .folder(cloud))
    #expect(dotted.reads.filter { $0.kind == "open" } == [.init(kind: "open", path: cloud)])
  }

  /// An open that fails for another reason than privacy opens nothing.
  @Test func aFolderWhoseOpenFailsIsNotRead() throws {
    _ = try makeFolder("Documents/app")
    let documents = "\(homePath)/Documents"
    let browser = tryingBrowser(open: { _ in .failed })

    #expect(browser.resolve("\(documents)/app", attempting: true) == .unreadable(documents))
    #expect(!browser.canRead(documents))
    #expect(throws: LocalFolderBrowser.ListError.unreadable(documents)) { try browser.list(documents) }
  }

  /// A link that the caller named is followed, and the protected folder behind it is tried.
  @Test func aNamedLinkIntoAProtectedLocationIsTried() throws {
    let secret = try makeFolder("Documents/secret")
    _ = try makeFolder("Projects")
    _ = try makeLink("Projects/secret-link", to: secret)

    #expect(tryingBrowser().resolve("\(homePath)/Projects/secret-link", attempting: true) == .folder(secret))
    #expect(
      tryingBrowser(open: { _ in .denied }).resolve("\(homePath)/Projects/secret-link", attempting: true)
        == .denied("\(homePath)/Documents"))
  }

  /// One open that can make macOS ask runs at a time. While it waits for the person, no
  /// other one starts: not for the same folder, and not for another protected folder, which
  /// would wait behind the same prompt. Library itself never asks, so it still opens.
  @Test func onlyOneOpenWaitsForThePerson() async throws {
    let documents = try makeFolder("Documents")
    let downloads = try makeFolder("Downloads")
    let library = try makeFolder("Library")
    let attempts = LocalFolderAttempts(promptDelay: .milliseconds(50))
    let gate = DispatchSemaphore(value: 0)
    let opened = LockIsolated<[String]>([])
    let open: @Sendable (String) -> LocalFileSystem.OpenResult = { path in
      opened.withValue { $0.append(path) }
      if path == documents { gate.wait() }
      return .opened
    }
    // Each command has its own browser.
    let browsers = (0..<5).map { _ in tryingBrowser(open: open, attempts: attempts) }
    async let first = Self.resolveOnDispatch(browsers[0], documents)
    while opened.value.isEmpty { try await Task.sleep(for: .milliseconds(5)) }

    // These arrive at once, before the first has waited long: they wait for it, then give up.
    async let same = Self.resolveOnDispatch(browsers[1], documents)
    async let other = Self.resolveOnDispatch(browsers[2], downloads)
    #expect(await same == .noAnswer(documents))
    #expect(await other == .noAnswer(downloads))
    #expect(await Self.resolveOnDispatch(browsers[3], library) == .folder(library))
    #expect(opened.value == [documents, library])

    // The person answers: the first open returns, and the next ones run again.
    gate.signal()
    #expect(await first == .folder(documents))
    #expect(await Self.resolveOnDispatch(browsers[4], downloads) == .folder(downloads))
  }

  /// A resolve can block its thread, so it runs on a Dispatch thread: a task could run it on
  /// the main thread, which the rest of a test needs.
  private static func resolveOnDispatch(
    _ browser: LocalFolderBrowser, _ path: String
  ) async -> LocalFolderBrowser.Resolution {
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async { continuation.resume(returning: browser.resolve(path, attempting: true)) }
    }
  }

  /// When macOS has decided, an open returns at once, and opens that arrive together each
  /// get their turn.
  @Test func opensThatArriveTogetherEachGetTheirTurn() async throws {
    let documents = try makeFolder("Documents")
    let downloads = try makeFolder("Downloads")
    let attempts = LocalFolderAttempts()
    let open: @Sendable (String) -> LocalFileSystem.OpenResult = { _ in
      Thread.sleep(forTimeInterval: 0.02)
      return .opened
    }
    let results = await withTaskGroup(of: LocalFolderBrowser.Resolution.self) { group in
      for path in [documents, downloads, documents, downloads] {
        let browser = tryingBrowser(open: open, attempts: attempts)
        group.addTask { await Self.resolveOnDispatch(browser, path) }
      }
      var results: [LocalFolderBrowser.Resolution] = []
      for await result in group { results.append(result) }
      return results
    }
    #expect(
      results.sorted { "\($0)" < "\($1)" } == [
        .folder(documents), .folder(documents), .folder(downloads), .folder(downloads),
      ])
  }

  /// `git` reads the Git folder of a linked worktree where its `.git` file points, and the
  /// common Git folder after it. Each one must be readable.
  @Test func gitMetadataOfALinkedWorktreeMustBeReadable() throws {
    let main = try makeFolder("code/main", repository: true)
    let readableGitDir = try makeFolder("code/main/.git/worktrees/wt")
    try "../..\n".write(toFile: "\(readableGitDir)/commondir", atomically: true, encoding: .utf8)
    let worktree = try makeFolder("code/wt")
    try "gitdir: \(readableGitDir)\n".write(toFile: "\(worktree)/.git", atomically: true, encoding: .utf8)
    let hiddenWorktree = try makeFolder("code/hidden-wt")
    try "gitdir: \(homePath)/Documents/main/.git/worktrees/wt\n"
      .write(toFile: "\(hiddenWorktree)/.git", atomically: true, encoding: .utf8)
    let hiddenCommonGitDir = try makeFolder("code/other/.git/worktrees/wt")
    try "\(homePath)/Documents/main/.git\n".write(
      toFile: "\(hiddenCommonGitDir)/commondir", atomically: true, encoding: .utf8)
    let hiddenCommon = try makeFolder("code/common-wt")
    try "gitdir: \(hiddenCommonGitDir)\n".write(toFile: "\(hiddenCommon)/.git", atomically: true, encoding: .utf8)
    let plain = try makeFolder("code/plain")
    let browser = browser()

    #expect(browser.unreadableGitMetadata(for: main) == nil)
    #expect(browser.unreadableGitMetadata(for: "\(main)") == nil)
    #expect(browser.unreadableGitMetadata(for: worktree) == nil)
    #expect(browser.unreadableGitMetadata(for: plain) == nil)
    #expect(browser.unreadableGitMetadata(for: hiddenWorktree) == "\(homePath)/Documents/main/.git/worktrees/wt")
    #expect(browser.unreadableGitMetadata(for: hiddenCommon) == "\(homePath)/Documents/main/.git")

    // A `commondir` that cannot be read leaves the common folder unknown.
    let unreadableGitDir = try makeFolder("code/third/.git/worktrees/wt")
    try fileManager.createDirectory(atPath: "\(unreadableGitDir)/commondir", withIntermediateDirectories: true)
    let unreadable = try makeFolder("code/unreadable-wt")
    try "gitdir: \(unreadableGitDir)\n".write(toFile: "\(unreadable)/.git", atomically: true, encoding: .utf8)
    #expect(browser.unreadableGitMetadata(for: unreadable) == "\(unreadableGitDir)/commondir")
    var failingFileSystem = LocalFileSystem.live
    failingFileSystem.readText = { _ in nil }
    let failing = LocalFolderBrowser(home: homePath, projectRoots: [], fileSystem: failingFileSystem)
    #expect(failing.unreadableGitMetadata(for: worktree) == "\(worktree)/.git")
  }

  @Test func suggestionsAreRepositoriesNextToProjectsAndNotProjects() throws {
    let project = try makeFolder("code/app", repository: true)
    let sibling = try makeFolder("code/lib", repository: true)
    _ = try makeFolder("code/notes")
    _ = try makeFolder("Documents/app", repository: true)
    let protectedProject = try makeFolder("Documents/other", repository: true)

    let suggestions = browser(projects: [project, protectedProject]).suggestions()

    // `Documents` holds a project, but its other folders stay protected.
    #expect(suggestions.map(\.path) == [sibling])
    #expect(suggestions.first { $0.path == sibling }?.parentPath == "\(homePath)/code")
    #expect(suggestions.allSatisfy { $0.modifiedAt != nil })
  }
}

/// A live file system that records each call.
final class FileSystemRecorder: Sendable {
  struct Call: Equatable, Sendable, CustomStringConvertible {
    let kind: String
    let path: String
    var description: String { "\(kind) \(path)" }
  }

  private let calls = LockIsolated<[Call]>([])
  var reads: [Call] { calls.value }

  var fileSystem: LocalFileSystem {
    let live = LocalFileSystem.live
    let calls = calls
    let record: @Sendable (String, String) -> Void = { kind, path in
      calls.withValue { $0.append(Call(kind: kind, path: path)) }
    }
    return LocalFileSystem(
      entryType: {
        record("entryType", $0)
        return live.entryType($0)
      },
      open: {
        record("open", $0)
        return live.open($0)
      },
      linkTarget: {
        record("linkTarget", $0)
        return live.linkTarget($0)
      },
      contents: {
        record("contents", $0)
        return try live.contents($0)
      },
      isAccessible: {
        record("isAccessible", $0)
        return live.isAccessible($0)
      },
      modificationDate: {
        record("modificationDate", $0)
        return live.modificationDate($0)
      },
      realPath: {
        record("realPath", $0)
        return live.realPath($0)
      },
      readText: {
        record("readText", $0)
        return live.readText($0)
      }
    )
  }
}

extension String {
  fileprivate nonisolated var trimmingTrailingSlash: String {
    count > 1 && hasSuffix("/") ? String(dropLast()) : self
  }
}

extension URL {
  /// The path with every link resolved. `resolvingSymlinksInPath()` drops `/private`.
  fileprivate nonisolated var realPath: URL {
    guard let resolved = realpath(path(percentEncoded: false), nil) else { return self }
    defer { free(resolved) }
    return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
  }
}
