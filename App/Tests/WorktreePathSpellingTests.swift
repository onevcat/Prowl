import Foundation
import GhosttyKit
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
    #expect(WorktreePathSpelling.known(link, in: ["/usr", folder]) == [folder])
    #expect(WorktreePathSpelling.known(folder + "/", in: ["/usr", link + "/"]) == [link + "/"])
    #expect(WorktreePathSpelling.known("/private/tmp", in: ["/tmp/"]) == ["/tmp/"])
    // A path that Prowl has already is never a different one.
    #expect(WorktreePathSpelling.known(link, in: [folder, link]) == [link])
    for other in [folder + "/missing", root.path(percentEncoded: false), "folder", "host:" + link] {
      #expect(WorktreePathSpelling.known(other, in: [folder]) == [other])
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

  /// Two projects can be links to one folder, each with its own terminals. No order of the list chooses one.
  @Test(arguments: [false, true])
  func aFolderWithTwoProjectsIsNotUnique(isReversed: Bool) throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let second = root.appending(path: "second").path(percentEncoded: false)
    try FileManager.default.createSymbolicLink(atPath: second, withDestinationPath: folder)
    let paths = isReversed ? [second, link] : [link, second]

    let contexts = paths.map {
      ListRuntimeSnapshotBuilder.WorktreeContext(id: $0, name: "main", path: $0, rootPath: $0, kind: .plain)
    }
    let repositories = paths.map {
      WorktreeCommandHandler.RepositoryReference(
        id: $0, name: "Project", path: $0, supportsWorktrees: false, worktrees: [])
    }
    let surface = GhosttySurfaceView(
      runtime: GhosttyRuntime(), workingDirectory: nil, context: GHOSTTY_SURFACE_CONTEXT_TAB,
      skipsSurfaceCreationForTesting: true)
    let resolver = TargetResolver {
      TargetResolutionSnapshot(
        worktrees: paths.map { path in
          let pane = TargetResolutionSnapshot.Pane(
            id: UUID(), title: "", cwd: nil, isFocusedInTab: true, surfaceView: surface)
          return .init(
            id: path, name: "main", path: path, rootPath: path, kind: .plain,
            tabs: [.init(id: UUID(), title: "", selected: true, panes: [pane], focusedPaneID: pane.id)])
        }, focusedWorktreeID: nil)
    }
    guard case .failure(.notUnique) = resolver.resolve(.worktree(folder)),
      case .failure(.notUnique) = ProwlApp.resolveCLITabCreationTarget(folder, worktrees: contexts)
    else {
      Issue.record("Prowl chose one of two projects.")
      return
    }
    #expect(throws: WorktreeCommandHandler.ResolutionFailure.notUnique(repositories)) {
      try WorktreeCommandHandler.resolveRepository(folder, in: repositories).get()
    }
    guard case .failure(.notUnique(let matches)) = WorktreeCommandHandler.resolveWorktree(folder, in: repositories)
    else {
      Issue.record("Prowl chose one of two projects.")
      return
    }
    #expect(matches.map(\.worktree.path) == paths)

    // The path of one project still names only that one.
    for path in paths {
      #expect(try resolver.resolve(.worktree(path)).get().worktreeID == path)
      #expect(try ProwlApp.resolveCLITabCreationTarget(path, worktrees: contexts).get().worktreeID == path)
      #expect(try WorktreeCommandHandler.resolveRepository(path, in: repositories).get().id == path)
      #expect(try WorktreeCommandHandler.resolveWorktree(path, in: repositories).get().worktree.id == path)
    }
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
