import Foundation
import Testing

@testable import Prowl

/// Real repositories: a superproject with one submodule, both with bare remotes, and a linked
/// worktree of the superproject with its own submodule clone.
struct GitRemovalRisksIntegrationTests {
  private let client = GitClient(shell: .live, resolveGit: { _ in GitExecutable.xcodeGit ?? .testExecutable })

  @MainActor
  @Test func idleAndArchiveChecksReadTheLiveBranchOfALinkedWorktree() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let tree = Worktree(
      name: "saved", detail: "", location: .local(fixture.worktree), repositoryLocation: .local(fixture.main))
    let mission = try CoordinationStore.currentWorktree(tree)
    let head = try fixture.git(["rev-parse", "HEAD"], in: fixture.worktree)

    #expect(await client.archiveRevision(tree) == GitClient.ArchiveRevision(head: head, branch: nil))
    #expect(try await client.idleCloseHold(in: mission) == nil)

    try fixture.git(["switch", "-qc", "feature/current"], in: fixture.worktree)
    #expect(await client.archiveRevision(tree) == GitClient.ArchiveRevision(head: head, branch: "feature/current"))
    #expect(try await client.idleCloseHold(in: mission) == nil)
  }

  @MainActor
  @Test func idleAndArchiveChecksRejectAnotherRepositoryOrAParentCheckout() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    // Git still finds the parent repository after a nested checkout is replaced by an ordinary directory.
    let folder = fixture.main.appending(path: "replacement", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    for (path, root) in [(fixture.worktree, fixture.root), (folder, fixture.main)] {
      let tree = Worktree(name: "saved", detail: "", location: .local(path), repositoryLocation: .local(root))
      let mission = try CoordinationStore.currentWorktree(tree)
      #expect(await client.archiveRevision(tree) == nil)
      await #expect(throws: MissionIdleHold.checkout) {
        _ = try await client.idleCloseHold(in: mission)
      }
    }
  }

  @Test func anIdleMissionAcceptsAnyRemoteBranchThatContainsHead() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let path = fixture.main.path(percentEncoded: false)
    let tree = MissionWorktree(id: path, path: path, root: path, branch: "main", created: .now)
    #expect(try await client.idleCloseHold(in: tree) == nil)
    try fixture.git(["branch", "--unset-upstream"], in: fixture.main)
    #expect(try await client.idleCloseHold(in: tree) == nil)
    try fixture.git(["branch", "-u", "origin/main"], in: fixture.main)
    try fixture.git(["config", "status.showUntrackedFiles", "no"], in: fixture.main)
    try "draft".write(to: fixture.main.appending(path: "draft"), atomically: true, encoding: .utf8)
    #expect(try await client.idleCloseHold(in: tree) == .changes)
    try fixture.commit(in: fixture.main, file: "local")
    #expect(try await client.idleCloseHold(in: tree) == .unpushed)
    try fixture.git(["push", "-q", "origin", "HEAD:other"], in: fixture.main)
    #expect(try await client.idleCloseHold(in: tree) == nil)
    try fixture.git(["remote", "remove", "origin"], in: fixture.main)
    #expect(try await client.idleCloseHold(in: tree) == .noRemote)
  }

  @Test func anOlderGitCanCheckLocalRefsButCannotRetrieveMissingObjects() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    // Simulate Git before 2.45: the option is unknown and the variable has no effect.
    let wrapper = fixture.root.appending(path: "legacy-git")
    let script = """
      #!/bin/sh
      if [ "$1" = --no-lazy-fetch ]; then echo 'unknown option: --no-lazy-fetch' >&2; exit 129; fi
      unset GIT_NO_LAZY_FETCH
      exec git "$@"
      """
    try script.write(to: wrapper, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path(percentEncoded: false))
    let git = GitExecutable(url: wrapper, searchPath: (GitExecutable.xcodeGit ?? .testExecutable).searchPath)
    let legacy = GitClient(shell: .live, resolveGit: { _ in git })
    func tree(_ url: URL) -> MissionWorktree {
      let path = url.path(percentEncoded: false)
      return MissionWorktree(id: path, path: path, root: path, branch: "main", created: .now)
    }
    #expect(try await legacy.idleCloseHold(in: tree(fixture.main)) == nil)

    let partial = fixture.root.appending(path: "partial")
    try fixture.git(["config", "uploadpack.allowFilter", "true"], in: fixture.main)
    try fixture.git(
      [
        "-c", "protocol.file.allow=always", "clone", "-q", "--no-checkout", "--filter=tree:0",
        fixture.main.absoluteString,
        "partial",
      ], in: fixture.root)
    let objects = ["rev-list", "--objects", "--missing=print", "HEAD"]
    let before = try fixture.git(objects, in: partial)
    try #require(before.contains("?"))
    #expect(try await legacy.idleCloseHold(in: tree(partial)) == .checkout)
    #expect(try fixture.git(objects, in: partial) == before)
  }

  @Test func idleChecksDoNotFetchMissingSubmoduleRefs() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let path = fixture.worktree.path(percentEncoded: false)
    let tree = MissionWorktree(
      id: path, path: path, root: fixture.main.path(percentEncoded: false), branch: "work", created: .now)
    try fixture.git(["switch", "-qc", "work", "--track", "origin/main"], in: fixture.worktree)
    #expect(try await client.idleCloseHold(in: tree) == nil)
    try fixture.git(["update-ref", "-d", "refs/remotes/origin/main"], in: fixture.worktreeSubmodule)
    #expect(try await client.idleCloseHold(in: tree) == .unpushed)
    let refs = try fixture.git(
      ["for-each-ref", "--format=%(refname)", "refs/remotes/origin/main"], in: fixture.worktreeSubmodule)
    #expect(!refs.contains("origin/main"))
    let cleanup = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)
    #expect(cleanup.isEmpty)
  }

  @Test func pushedCleanWorktreeHasNoRisk() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }

    let risks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)

    #expect(risks.isEmpty)
  }

  @Test func movedSubmoduleGitlinkIsNoRiskWhenTheSubmoduleCommitIsPushed() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.pushSubmoduleCommit(from: fixture.worktreeSubmodule)

    let risks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)

    #expect(risks.isEmpty)
  }

  @Test func reportsUnpushedCommitsAndUncommittedFiles() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.commit(in: fixture.worktree, file: "local.txt")
    try "draft".write(to: fixture.worktree.appending(path: "untracked.txt"), atomically: true, encoding: .utf8)
    try "changed".write(to: fixture.worktree.appending(path: "README.md"), atomically: true, encoding: .utf8)

    let risks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)

    #expect(
      risks == [
        GitRemovalRisk(submodulePath: nil, kind: .unpushedCommits(1)),
        GitRemovalRisk(submodulePath: nil, kind: .uncommittedFiles(2)),
      ])
  }

  @Test func commitsOfAMergedPullRequestHeadAreNoRisk() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.commit(in: fixture.worktree, file: "squashed.txt")
    let head = try fixture.git(["rev-parse", "HEAD"], in: fixture.worktree)

    let risks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: head)
    let unknownHeadRisks = await client.removalRisks(
      at: fixture.worktree, mergedPullRequestHead: String(repeating: "0", count: 40))

    #expect(risks.isEmpty)
    #expect(unknownHeadRisks == [GitRemovalRisk(submodulePath: nil, kind: .unpushedCommits(1))])
  }

  @Test func reportsWorkThatOnlyTheSubmoduleCloneHolds() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.commit(in: fixture.worktreeSubmodule, file: "sub-local.txt")
    try "draft".write(
      to: fixture.worktreeSubmodule.appending(path: "untracked.txt"), atomically: true, encoding: .utf8)

    let risks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)

    #expect(
      risks == [
        GitRemovalRisk(submodulePath: "sub", kind: .unpushedCommits(1)),
        GitRemovalRisk(submodulePath: "sub", kind: .uncommittedFiles(1)),
      ])
  }

  @Test func fetchesASubmoduleCloneWithStaleRemoteRefsBeforeItReportsUnpushedCommits() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    // The commit reaches the remote from the main checkout; the worktree's clone gets the
    // object but no remote-tracking ref for it.
    try fixture.pushSubmoduleCommit(from: fixture.mainSubmodule)
    let pushed = try fixture.git(["rev-parse", "HEAD"], in: fixture.mainSubmodule)
    try fixture.git(["fetch", "origin", pushed], in: fixture.worktreeSubmodule)
    try fixture.git(["checkout", "-q", pushed], in: fixture.worktreeSubmodule)
    try fixture.git(["update-ref", "-d", "refs/remotes/origin/main"], in: fixture.worktreeSubmodule)

    let risks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)

    #expect(risks.isEmpty)
  }

  @Test func reportsASubmoduleThatGitCannotRead() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try "gitdir: /nonexistent/modules/sub\n".write(
      to: fixture.worktreeSubmodule.appending(path: ".git"), atomically: true, encoding: .utf8)

    let risks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)

    #expect(risks == [GitRemovalRisk(submodulePath: "sub", kind: .unverifiable)])
  }

  @Test func reportsFilesInAnUninitializedSubmoduleFolder() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.git(["submodule", "deinit", "-q", "--force", "sub"], in: fixture.worktree)
    let emptyFolderRisks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)
    try "stray".write(
      to: fixture.worktreeSubmodule.appending(path: "stray.txt"), atomically: true, encoding: .utf8)

    let risks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)

    #expect(emptyFolderRisks.isEmpty)
    #expect(risks == [GitRemovalRisk(submodulePath: "sub", kind: .unverifiable)])
  }

  @Test func reportsUntrackedFilesWhenGitConfigHidesThem() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.git(["config", "status.showUntrackedFiles", "no"], in: fixture.worktree)
    try fixture.git(["config", "status.showUntrackedFiles", "no"], in: fixture.worktreeSubmodule)
    try "draft".write(to: fixture.worktree.appending(path: "untracked.txt"), atomically: true, encoding: .utf8)
    try "draft".write(
      to: fixture.worktreeSubmodule.appending(path: "untracked.txt"), atomically: true, encoding: .utf8)

    let risks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)

    #expect(
      risks == [
        GitRemovalRisk(submodulePath: nil, kind: .uncommittedFiles(1)),
        GitRemovalRisk(submodulePath: "sub", kind: .uncommittedFiles(1)),
      ])
  }

  @Test func reportsAFileOrLinkInPlaceOfAnUninitializedSubmoduleFolder() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.git(["submodule", "deinit", "-q", "--force", "sub"], in: fixture.worktree)
    try FileManager.default.removeItem(at: fixture.worktreeSubmodule)
    try "notes".write(to: fixture.worktreeSubmodule, atomically: true, encoding: .utf8)
    let fileRisks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)
    try FileManager.default.removeItem(at: fixture.worktreeSubmodule)
    try FileManager.default.createSymbolicLink(
      at: fixture.worktreeSubmodule, withDestinationURL: fixture.root.appending(path: "missing"))

    let linkRisks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)

    #expect(fileRisks == [GitRemovalRisk(submodulePath: "sub", kind: .unverifiable)])
    #expect(linkRisks == [GitRemovalRisk(submodulePath: "sub", kind: .unverifiable)])
  }

  @Test func ignoresAnEmptySubmodulePath() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let gitmodules = fixture.worktree.appending(path: ".gitmodules")
    let content = try String(contentsOf: gitmodules, encoding: .utf8)
    try (content + "[submodule \"empty\"]\n\tpath =\n\turl = ../empty.git\n")
      .write(to: gitmodules, atomically: true, encoding: .utf8)
    try fixture.git(["commit", "-q", "-am", "add an empty submodule path"], in: fixture.worktree)

    let risks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)

    #expect(risks == [GitRemovalRisk(submodulePath: nil, kind: .unpushedCommits(1))])
  }

  @Test func fetchAllRemotesUpdatesRemoteRefsThatAWorktreeSees() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.commit(in: fixture.worktree, file: "pushed-elsewhere.txt")
    let head = try fixture.git(["rev-parse", "HEAD"], in: fixture.worktree)
    try fixture.git(["push", "-q", "origin", "\(head):refs/heads/topic"], in: fixture.worktree)
    try fixture.git(["update-ref", "-d", "refs/remotes/origin/topic"], in: fixture.main)
    let staleRisks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)

    try await client.fetchAllRemotes(for: fixture.main)
    let risks = await client.removalRisks(at: fixture.worktree, mergedPullRequestHead: nil)

    #expect(staleRisks == [GitRemovalRisk(submodulePath: nil, kind: .unpushedCommits(1))])
    #expect(risks.isEmpty)
  }
}

private struct Fixture {
  let root: URL
  let main: URL
  let worktree: URL
  var mainSubmodule: URL { main.appending(path: "sub") }
  var worktreeSubmodule: URL { worktree.appending(path: "sub") }

  init() throws {
    root = URL(filePath: "/tmp", directoryHint: .isDirectory)
      .appending(path: "prowl-removal-risks-\(UUID().uuidString)", directoryHint: .isDirectory)
    main = root.appending(path: "main", directoryHint: .isDirectory)
    worktree = root.appending(path: "worktree", directoryHint: .isDirectory)
    let subRemote = root.appending(path: "sub.git").path(percentEncoded: false)
    let mainRemote = root.appending(path: "main.git").path(percentEncoded: false)
    let subSeed = root.appending(path: "sub-seed", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    try runFixtureGit(["init", "-q", "--bare", "-b", "main", subRemote])
    try runFixtureGit(["init", "-q", "--bare", "-b", "main", mainRemote])
    try runFixtureGit(["init", "-q", "-b", "main", subSeed.path(percentEncoded: false)])
    try configureIdentity(subSeed)
    try commit(in: subSeed, file: "sub.txt")
    try git(["push", "-q", subRemote, "main"], in: subSeed)

    try runFixtureGit(["init", "-q", "-b", "main", main.path(percentEncoded: false)])
    try configureIdentity(main)
    try git(["remote", "add", "origin", mainRemote], in: main)
    try git(["-c", "protocol.file.allow=always", "submodule", "add", "-q", subRemote, "sub"], in: main)
    try configureIdentity(mainSubmodule)
    try commit(in: main, file: "README.md")
    try git(["push", "-q", "-u", "origin", "main"], in: main)

    try git(["worktree", "add", "-q", "--detach", worktree.path(percentEncoded: false)], in: main)
    try git(["-c", "protocol.file.allow=always", "submodule", "update", "-q", "--init"], in: worktree)
    try configureIdentity(worktreeSubmodule)
  }

  func remove() {
    try? FileManager.default.removeItem(at: root)
  }

  @discardableResult
  func git(_ arguments: [String], in directory: URL) throws -> String {
    try runFixtureGit(["-C", directory.path(percentEncoded: false)] + arguments)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func commit(in directory: URL, file: String) throws {
    try UUID().uuidString.write(to: directory.appending(path: file), atomically: true, encoding: .utf8)
    try git(["add", "-A"], in: directory)
    try git(["commit", "-q", "-m", "add \(file)"], in: directory)
  }

  /// Commits in a clone of the submodule and pushes the commit to the submodule remote.
  func pushSubmoduleCommit(from clone: URL) throws {
    try commit(in: clone, file: "sub-\(UUID().uuidString).txt")
    try git(["push", "-q", "origin", "HEAD:main"], in: clone)
  }

  private func configureIdentity(_ directory: URL) throws {
    try git(["config", "user.email", "test@example.com"], in: directory)
    try git(["config", "user.name", "Test User"], in: directory)
  }
}
