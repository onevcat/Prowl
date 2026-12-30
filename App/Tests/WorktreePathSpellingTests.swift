import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// A folder with two paths: `folder`, and `link` that leads to it.
@MainActor
struct WorktreePathSpellingTests {
  private let root: URL
  private let folder: String
  private let link: String

  init() throws {
    root = FileManager.default.temporaryDirectory.appending(path: "prowl-spelling-\(UUID().uuidString)")
    folder = root.appending(path: "folder").path(percentEncoded: false)
    link = root.appending(path: "link").path(percentEncoded: false)
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: folder)
  }

  @Test func aPathGivesTheOneThatProwlHas() {
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(WorktreePathSpelling.known(link, in: ["/usr", folder]) == folder)
    #expect(WorktreePathSpelling.known(folder + "/", in: ["/usr", link + "/"]) == link + "/")
    #expect(WorktreePathSpelling.known("/private/tmp", in: ["/tmp/"]) == "/tmp/")
    // A path that Prowl has already is never a different one.
    #expect(WorktreePathSpelling.known(link, in: [folder, link]) == link)
    for other in [folder + "/missing", root.path(percentEncoded: false), "folder", "host:" + link] {
      #expect(WorktreePathSpelling.known(other, in: [folder]) == other)
    }
  }

  @Test func eachCommandFindsTheFolder() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let contexts = [
      ListRuntimeSnapshotBuilder.WorktreeContext(id: folder, name: "main", path: folder, rootPath: folder, kind: .git)
    ]
    #expect(try ProwlApp.resolveCLITabCreationTarget(link, worktrees: contexts).get().worktreeID == folder)

    let repository = WorktreeCommandHandler.RepositoryReference(
      id: folder, name: "Project", path: folder, supportsWorktrees: true,
      worktrees: [.init(id: folder, name: "main", path: folder, isMain: true)])
    #expect(try WorktreeCommandHandler.resolveRepository(link, in: [repository]).get().id == folder)
    #expect(try WorktreeCommandHandler.resolveWorktree(link, in: [repository]).get().worktree.id == folder)
  }

  @Test func aFolderOnAHostNeedsItsHost() {
    defer { try? FileManager.default.removeItem(at: root) }
    let host = ListCommandHost(profileID: "id", label: "mini")
    let repository = WorktreeCommandHandler.RepositoryReference(
      id: "remote", name: "Project", path: folder, host: host, supportsWorktrees: true, worktrees: [])
    #expect(throws: WorktreeCommandHandler.ResolutionFailure.notFound) {
      try WorktreeCommandHandler.resolveRepository(link, in: [repository]).get()
    }
  }
}
