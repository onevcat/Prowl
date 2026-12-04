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
    #expect(browser.isProtected("\(homePath)/Documents"))
    #expect(browser.isProtected("\(homePath)/documents/app"))
    #expect(browser.isProtected("\(homePath)/Library/Mobile Documents/x"))
    #expect(browser.isProtected("/System/Volumes/Data\(homePath)/Desktop"))
    #expect(browser.isProtected("/Volumes/Backup"))
    #expect(!browser.isProtected("/Volumes"))
    #expect(!browser.isProtected(homePath))
    #expect(!browser.isProtected("\(homePath)/Projects"))
    #expect(!browser.isProtected("\(homePath)/DocumentsArchive"))
  }

  @Test func aPathInsideAProjectAndThePathToItAreNotProtected() {
    let project = "\(homePath)/Documents/app"
    let browser = browser(projects: [project])
    #expect(!browser.isProtected("\(homePath)/Documents"))
    #expect(!browser.isProtected("\(project)/Sources"))
    #expect(browser.isProtected("\(homePath)/Documents/other"))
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
