import ComposableArchitecture
import ConcurrencyExtras
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import Sharing
import Testing

@testable import Prowl

/// `worktree create` against the real repositories reducer and real Git, in temporary folders
/// (docs-ai 013.003): the id of the answer is the id that the app keeps after its reload, a
/// refused creation leaves no folder and no branch, and the selection stays as it is.
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct WorktreeCreateIntegrationTests {
  private let home: String
  private let fileManager = FileManager.default

  init() throws {
    // The temporary folder is behind a link (`/var` for `/private/var`), as a repository of a
    // person can be.
    let folder = fileManager.temporaryDirectory.appending(path: "prowl-worktree-create-\(UUID().uuidString)")
    try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
    home = folder.path(percentEncoded: false).trimmingTrailingSlash
  }

  private func git(_ arguments: [String], in directory: String) throws -> String {
    try runFixtureGit(
      ["-c", "user.name=Prowl", "-c", "user.email=prowl@example.com"] + arguments,
      in: URL(filePath: directory, directoryHint: .isDirectory))
  }

  /// The app stores a path as `standardizedFileURL` gives it, with a trailing slash.
  private func stored(_ path: String, kind: Repository.Kind) -> PersistedRepositoryEntry {
    let standardized = URL(fileURLWithPath: path).standardizedFileURL.path(percentEncoded: false)
    let entry = PersistedRepositoryEntry(path: standardized, kind: kind)
    return RepositoryEntryNormalizer.normalize([entry]).first ?? entry
  }

  private struct Fixture {
    let store: StoreOf<RepositoriesFeature>
    let handler: WorktreeCommandHandler
    let repositoryID: Repository.ID
    let mainWorktreeID: Worktree.ID
    /// The folder that holds the worktrees of the repository.
    let baseDirectory: URL
  }

  /// A Git repository with `origin/main` and a remote that cannot be fetched, a plain
  /// folder, a repository without a commit, a repository with a detached `HEAD`, the loaded
  /// store, and the handler on the store. The first tab counts as open.
  ///
  /// The folder for new worktrees is behind a link (`worktrees` to `real-worktrees`): `wt`
  /// prints the path through the link, and git lists the physical path.
  /// `anotherTool` runs once, as another tool, at the first `git branch` or `wt` of a creation.
  /// `beforeBranchDeletion` runs as another tool just before the cleanup deletes a branch,
  /// after its checks.
  private func makeFixture(
    anotherTool: (@Sendable () throws -> Void)? = nil,
    beforeBranchDeletion: (@Sendable () throws -> Void)? = nil
  ) async throws -> Fixture {
    let app = "\(home)/code/app"
    let notes = "\(home)/code/notes"
    let empty = "\(home)/code/empty"
    let detached = "\(home)/code/detached"
    for folder in [app, notes, empty, detached, "\(home)/real-worktrees"] {
      try fileManager.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }
    try fileManager.createSymbolicLink(atPath: "\(home)/worktrees", withDestinationPath: "\(home)/real-worktrees")
    _ = try git(["init", "-q", "-b", "main"], in: app)
    _ = try git(["commit", "-q", "--allow-empty", "-m", "start"], in: app)
    _ = try git(["update-ref", "refs/remotes/origin/main", "HEAD"], in: app)
    _ = try git(["remote", "add", "origin", "\(home)/no-such-remote.git"], in: app)
    // Another branch name than `main`, so that `main` names one repository.
    _ = try git(["init", "-q", "-b", "trunk"], in: empty)
    _ = try git(["init", "-q", "-b", "side"], in: detached)
    _ = try git(["commit", "-q", "--allow-empty", "-m", "start"], in: detached)
    _ = try git(["checkout", "-q", "--detach"], in: detached)

    @Shared(.settingsFile) var settingsFile
    $settingsFile.withLock {
      $0.global.defaultWorktreeBaseDirectoryPath = "\(home)/worktrees"
      $0.global.fetchOriginBeforeWorktreeCreation = false
      $0.global.copyIgnoredOnWorktreeCreate = false
      $0.global.copyUntrackedOnWorktreeCreate = false
    }
    let entries = [
      stored(app, kind: .git), stored(notes, kind: .plain), stored(empty, kind: .git), stored(detached, kind: .git),
    ]
    // The app runs `wt` through the login shell of the person. The test runs the same
    // command without that shell.
    var shell = ShellClient.live
    shell.runLoginStreamImpl = { executable, arguments, directory, _ in
      ShellClient.live.runStream(executable, arguments, directory)
    }
    let creationGit = GitClient(shell: shell)
    let pendingTool = LockIsolated(anotherTool)
    let store = Store(initialState: RepositoriesFeature.State()) {
      RepositoriesFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.repositoryPersistence.loadRepositoryEntries = { entries }
      $0.repositoryPersistence.saveRepositoryEntries = { _ in }
      $0.repositoryPersistence.saveRepositorySnapshot = { _ in }
      $0.repositoryIconDetector.detect = { _ in nil }
      $0.gitClient.createWorktreeStream = { request in
        try? pendingTool.withValue { tool in
          defer { tool = nil }
          try tool?()
        }
        return creationGit.createWorktreeStream(request)
      }
      $0.gitClient.createBranch = { name, repoRoot, startPoint in
        try pendingTool.withValue { tool in
          defer { tool = nil }
          try tool?()
        }
        try await GitClient.local.createBranch(named: name, for: repoRoot, startPoint: startPoint)
      }
      $0.gitClient.deleteBranchIfAt = { name, commit, repoRoot in
        try beforeBranchDeletion?()
        try await GitClient.local.deleteBranch(named: name, ifAt: commit, for: repoRoot)
      }
    }
    store.send(.loadPersistedRepositories)
    await waitUntil { store.state.snapshotPersistencePhase.hasLoadedLiveRepositories }
    let repository = try #require(store.state.repositories[id: entries[0].path])
    let main = try #require(repository.worktrees.first)
    store.send(.selectWorktree(main.id))

    let handler = WorktreeCommandHandler(
      environment: .init(
        isReady: { store.state.snapshotPersistencePhase.hasLoadedLiveRepositories },
        repositories: { WorktreeCommandHandler.repositoryReferences(in: store.state) },
        fetchesBeforeCreation: {
          @Shared(.settingsFile) var settingsFile
          return settingsFile.global.fetchOriginBeforeWorktreeCreation
        },
        startCreation: { requestID, request in
          store.send(
            .worktreeCreation(
              .createWorktreeInRepository(
                repositoryID: request.repositoryID, nameSource: request.nameSource,
                baseRefSource: request.baseRefSource, fetchRemote: request.fetchRemote,
                origin: .background(requestID))))
        },
        outcome: { store.state.backgroundWorktreeCreationOutcomes[$0] },
        consumeOutcome: { store.send(.worktreeCreation(.backgroundCreationOutcomeConsumed($0))) },
        hasTab: { _ in true },
        sleep: { _ in await Task.yield() },
        pollInterval: .zero,
        loadTimeout: .seconds(60)
      )
    )
    return Fixture(
      store: store,
      handler: handler,
      repositoryID: repository.id,
      mainWorktreeID: main.id,
      baseDirectory: ProwlPaths.worktreeBaseDirectory(
        for: URL(fileURLWithPath: app), globalDefaultPath: "\(home)/worktrees", repositoryOverridePath: nil)
    )
  }

  private func send(_ fixture: Fixture, _ input: WorktreeCreateInput) async -> CommandResponse {
    await fixture.handler.handle(envelope: CommandEnvelope(output: .json, command: .worktreeCreate(input)))
  }

  private func payload(_ response: CommandResponse) throws -> WorktreeCreateCommandPayload {
    #expect(response.ok, "\(String(describing: response.error))")
    return try JSONDecoder().decode(WorktreeCreateCommandPayload.self, from: try #require(response.data).bytes)
  }

  /// Nothing of the request stays in the state, and the app shows what it showed before.
  private func expectTheMacIsAsItWas(_ fixture: Fixture, sourceLocation: SourceLocation = #_sourceLocation) {
    let state = fixture.store.state
    #expect(state.selection == .worktree(fixture.mainWorktreeID), sourceLocation: sourceLocation)
    #expect(state.alert == nil, sourceLocation: sourceLocation)
    #expect(state.worktreeCreationPrompt == nil, sourceLocation: sourceLocation)
    #expect(state.pendingWorktrees.isEmpty, sourceLocation: sourceLocation)
    #expect(state.pendingTerminalFocusWorktreeIDs.isEmpty, sourceLocation: sourceLocation)
    #expect(state.backgroundWorktreeCreationOutcomes.isEmpty, sourceLocation: sourceLocation)
    #expect(state.awaitedBackgroundWorktreeCreationIDs.isEmpty, sourceLocation: sourceLocation)
  }

  @Test("worktree-create", .dependencies) func theIDOfTheAnswerNamesTheWorktreeForCreateTab() async throws {
    let fixture = try await makeFixture()
    let app = "\(home)/code/app"

    // A failed fetch does not stop the creation; the answer has the warning.
    let created = try payload(
      await send(
        fixture,
        WorktreeCreateInput(repository: fixture.repositoryID, branch: "feature/x", base: "origin/main", fetch: true)))

    #expect(created.worktree.name == "feature/x")
    #expect(created.worktree.rootPath == fixture.repositoryID)
    // The id is the physical folder, as git lists it, and not the path through the link.
    #expect(created.worktree.id.contains("/real-worktrees/"), "\(created.worktree.id)")
    #expect(created.worktree.id == created.worktree.path)
    #expect(created.baseRef == "origin/main")
    #expect(created.warnings?.map(\.code) == [.fetchFailed])
    #expect(fileManager.fileExists(atPath: created.worktree.path))
    #expect(try git(["branch", "--list", "feature/x"], in: app).contains("feature/x"))
    #expect(fixture.store.state.pendingSetupScriptWorktreeIDs.contains(created.worktree.id))
    expectTheMacIsAsItWas(fixture)

    func expectTabTarget() {
      for reference in [created.worktree.id, created.worktree.path.trimmingTrailingSlash] {
        let contexts = ListRuntimeSnapshotBuilder.orderedWorktreeContexts(from: fixture.store.state)
        guard case .success(let target) = ProwlApp.resolveCLITabCreationTarget(reference, worktrees: contexts) else {
          Issue.record("create tab must resolve \(reference)")
          continue
        }
        #expect(target.worktreeID == created.worktree.id)
        #expect(
          ProwlApp.resolveCLITerminalWorktree(
            id: target.worktreeID, repositories: Array(fixture.store.state.repositories))?.name == "feature/x")
      }
    }

    expectTabTarget()
    fixture.store.send(.reloadRepositories(animated: false))
    await waitUntil {
      fixture.store.state.repositories[id: fixture.repositoryID]?.worktrees[id: created.worktree.id] != nil
        && !fixture.store.state.isRefreshingWorktrees
    }
    expectTabTarget()

    // The same name again is a structured failure, by the worktree and by the branch.
    let again = await send(fixture, WorktreeCreateInput(repository: "app", branch: "feature/x"))
    #expect(again.error?.code == CLIErrorCode.branchAlreadyExists)
    _ = try git(["branch", "only-a-branch"], in: app)
    let branch = await send(fixture, WorktreeCreateInput(repository: "app", branch: "only-a-branch"))
    #expect(branch.error?.code == CLIErrorCode.branchAlreadyExists)
    expectTheMacIsAsItWas(fixture)
  }

  @Test(.dependencies) func aBranchWithTheSameNameAsATagStillExists() async throws {
    let fixture = try await makeFixture()
    let app = "\(home)/code/app"
    _ = try git(["branch", "stable"], in: app)
    _ = try git(["tag", "stable"], in: app)
    let result = await send(fixture, WorktreeCreateInput(repository: "app", branch: "stable", base: "main"))
    #expect(result.error?.code == CLIErrorCode.branchAlreadyExists)
    expectTheMacIsAsItWas(fixture)
  }

  @Test(.dependencies) func aGeneratedNameUsesTheBaseRefOfTheRepository() async throws {
    let fixture = try await makeFixture()

    // The repository resolves by one of its worktrees, here the branch of the main worktree.
    let created = try payload(await send(fixture, WorktreeCreateInput(repository: "main")))

    #expect(!created.worktree.name.isEmpty)
    #expect(created.baseRef == "origin/main")
    #expect(created.warnings == nil)
    #expect(fileManager.fileExists(atPath: created.worktree.path))
    #expect(fixture.store.state.repositories[id: fixture.repositoryID]?.worktrees[id: created.worktree.id] != nil)
    expectTheMacIsAsItWas(fixture)
  }

  @Test(.dependencies) func aRefusedCreationLeavesNoFolderAndNoBranch() async throws {
    let fixture = try await makeFixture()
    let app = "\(home)/code/app"
    let cases: [(WorktreeCreateInput, String)] = [
      (WorktreeCreateInput(repository: "app", branch: "topic", base: "origin/gone"), CLIErrorCode.baseRefNotFound),
      // A ref that looks like an option of git is a ref that names no commit.
      (WorktreeCreateInput(repository: "app", branch: "topic", base: "--detach"), CLIErrorCode.baseRefNotFound),
      (WorktreeCreateInput(repository: "app", branch: "bad name"), CLIErrorCode.branchNameInvalid),
      (WorktreeCreateInput(repository: "app", branch: "bad..name"), CLIErrorCode.branchNameInvalid),
      (WorktreeCreateInput(repository: "app", branch: "-topic"), CLIErrorCode.branchNameInvalid),
      (WorktreeCreateInput(repository: "notes"), CLIErrorCode.notGitRepository),
      (WorktreeCreateInput(repository: "\(home)/code/missing"), CLIErrorCode.targetNotFound),
    ]

    for (input, code) in cases {
      let response = await send(fixture, input)
      #expect(response.error?.code == code, "\(input): \(String(describing: response.error))")
    }

    #expect(try git(["branch", "--format=%(refname:short)"], in: app) == "main\n")
    #expect(try git(["worktree", "list", "--porcelain"], in: app).components(separatedBy: "worktree ").count == 2)
    #expect(!fileManager.fileExists(atPath: fixture.baseDirectory.path(percentEncoded: false)))
    #expect(fixture.store.state.repositories[id: fixture.repositoryID]?.worktrees.count == 1)
    expectTheMacIsAsItWas(fixture)
  }

  /// A branch without a base ref starts at `HEAD`. A repository without a commit has none.
  @Test(.dependencies) func aBranchFromHeadNeedsACommit() async throws {
    let fixture = try await makeFixture()

    let refused = await send(fixture, WorktreeCreateInput(repository: "empty", branch: "topic"))
    #expect(refused.error?.code == CLIErrorCode.baseRefNotFound, "\(String(describing: refused.error))")
    #expect(refused.error?.message == "The base ref 'HEAD' does not name a commit. Nothing was created.")
    #expect(try git(["branch", "--format=%(refname:short)"], in: "\(home)/code/empty") == "")

    // A detached `HEAD` names a commit.
    let created = try payload(await send(fixture, WorktreeCreateInput(repository: "detached", branch: "topic")))
    #expect(created.worktree.name == "topic")
    #expect(created.baseRef == nil)
    #expect(fileManager.fileExists(atPath: created.worktree.path))
    expectTheMacIsAsItWas(fixture)
  }

  /// Git refuses a destination that is a folder with a file in it. Prowl refuses such a
  /// destination before git makes the branch.
  @Test(.dependencies) func aDestinationThatIsNotEmptyMakesNoBranch() async throws {
    let fixture = try await makeFixture()
    let app = "\(home)/code/app"
    let destination = fixture.baseDirectory.appending(path: "taken", directoryHint: .isDirectory)
    try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
    try Data("kept\n".utf8).write(to: destination.appending(path: "file.txt"))

    let response = await send(fixture, WorktreeCreateInput(repository: "app", branch: "taken"))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.worktreeCreateFailed)
    #expect(error.message.contains("is not an empty folder"), "\(error.message)")
    #expect(fileManager.fileExists(atPath: destination.appending(path: "file.txt").path(percentEncoded: false)))
    #expect(try git(["branch", "--list", "taken"], in: app) == "")
    #expect(try git(["worktree", "list", "--porcelain"], in: app).components(separatedBy: "worktree ").count == 2)
    expectTheMacIsAsItWas(fixture)
  }

  /// The creation made the branch, then `wt` failed: the cleanup deletes the branch, and
  /// the error has the end of the output.
  @Test(.dependencies) func aFailureOfGitCarriesTheEndOfItsOutput() async throws {
    let fixture = try await makeFixture()
    let app = "\(home)/code/app"
    // The parent of the destination is a file, so `wt` cannot make the folder. Prowl does
    // not check this before git runs, so `git branch` made the branch first.
    try fileManager.createDirectory(at: fixture.baseDirectory, withIntermediateDirectories: true)
    let parent = fixture.baseDirectory.appending(path: "taken")
    try Data("kept\n".utf8).write(to: parent)

    let response = await send(fixture, WorktreeCreateInput(repository: "app", branch: "taken/topic"))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.worktreeCreateFailed)
    let details = try #require(error.details).decode(as: WorktreeCreateFailedDetails.self)
    #expect(!details.outputTail.isEmpty)
    #expect(details.outputTail.contains { $0.contains("taken") }, "\(details.outputTail)")
    #expect(details.keptBranch == nil)
    #expect(fileManager.fileExists(atPath: parent.path(percentEncoded: false)))
    #expect(try git(["branch", "--list", "taken/topic"], in: app) == "")
    // `git update-ref -d` leaves the upstream that `git branch` set; the cleanup removes it.
    #expect(!(try git(["config", "--list"], in: app).contains("branch.taken/topic.")))
    #expect(try git(["worktree", "list", "--porcelain"], in: app).components(separatedBy: "worktree ").count == 2)
    expectTheMacIsAsItWas(fixture)
  }

  /// Another tool puts a commit on the branch after the checks of the cleanup and just before
  /// its deletion (the review of PR 1252). `git update-ref -d` with the old value refuses, so
  /// the branch, the commit, and the upstream config stay, and the error names the branch.
  @Test(.dependencies) func aBranchThatMovesBeforeItsDeletionKeepsTheNewCommit() async throws {
    let app = "\(home)/code/app"
    let moved = LockIsolated<String?>(nil)
    let fixture = try await makeFixture(beforeBranchDeletion: {
      let appURL = URL(filePath: app, directoryHint: .isDirectory)
      let commit = try runFixtureGit(
        [
          "-c", "user.name=Prowl", "-c", "user.email=prowl@example.com", "commit-tree", "HEAD^{tree}", "-p",
          "refs/heads/taken/topic", "-m", "theirs",
        ], in: appURL
      ).trimmingCharacters(in: .whitespacesAndNewlines)
      _ = try runFixtureGit(["update-ref", "refs/heads/taken/topic", commit], in: appURL)
      moved.setValue(commit)
    })
    // The parent of the destination is a file, so `wt` fails after `git branch` made the branch.
    try fileManager.createDirectory(at: fixture.baseDirectory, withIntermediateDirectories: true)
    try Data("kept\n".utf8).write(to: fixture.baseDirectory.appending(path: "taken"))

    let response = await send(fixture, WorktreeCreateInput(repository: "app", branch: "taken/topic"))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.worktreeCreateFailed)
    let details = try #require(error.details).decode(as: WorktreeCreateFailedDetails.self)
    #expect(details.keptBranch == "taken/topic")
    let commit = try #require(moved.value)
    #expect(try git(["rev-parse", "refs/heads/taken/topic"], in: app) == "\(commit)\n")
    #expect(try git(["cat-file", "-t", commit], in: app) == "commit\n")
    #expect(try git(["config", "branch.taken/topic.merge"], in: app) == "refs/heads/main\n")
    expectTheMacIsAsItWas(fixture)
  }

  /// `git branch` can fail after it wrote the ref (the review of PR 1252): with
  /// `.git/config.lock` held, it cannot write the upstream of a remote-tracking base and
  /// exits 1. The error stays `BRANCH_ALREADY_EXISTS`, with the error of git and the branch
  /// that can remain, and the branch stays.
  @Test(.dependencies) func aGitBranchThatFailsAfterItWroteTheRefNamesTheBranch() async throws {
    let app = "\(home)/code/app"
    let lock = "\(app)/.git/config.lock"
    defer { try? FileManager.default.removeItem(atPath: lock) }
    let fixture = try await makeFixture(anotherTool: {
      guard FileManager.default.createFile(atPath: lock, contents: nil) else {
        throw CocoaError(.fileWriteUnknown)
      }
    })

    let response = await send(
      fixture, WorktreeCreateInput(repository: "app", branch: "locked", base: "origin/main"))
    try FileManager.default.removeItem(atPath: lock)

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.branchAlreadyExists, "\(error)")
    #expect(error.message.contains("'locked' exists now"), "\(error.message)")
    let details = try #require(error.details).decode(as: WorktreeCreateFailedDetails.self)
    #expect(details.keptBranch == "locked")
    #expect(details.outputTail.contains { $0.contains("could not lock config file") }, "\(details.outputTail)")
    #expect(try git(["branch", "--list", "locked"], in: app).contains("locked"))
    #expect(try git(["worktree", "list", "--porcelain"], in: app).components(separatedBy: "worktree ").count == 2)
    expectTheMacIsAsItWas(fixture)
  }

  /// Another tool makes the branch after the checks of Prowl and before its `git branch` (the
  /// review of PR 1252). Git refuses the name: the creation fails with
  /// `BRANCH_ALREADY_EXISTS`, and the branch of that tool stays.
  @Test(.dependencies) func aBranchThatAnotherToolMakesDuringTheCreationStays() async throws {
    let app = "\(home)/code/app"
    let fixture = try await makeFixture(anotherTool: {
      _ = try runFixtureGit(["branch", "theirs"], in: URL(filePath: app, directoryHint: .isDirectory))
    })

    let response = await send(fixture, WorktreeCreateInput(repository: "app", branch: "theirs"))

    #expect(response.error?.code == CLIErrorCode.branchAlreadyExists, "\(String(describing: response.error))")
    // The attempt cannot tell whose branch it is, so the error names it.
    #expect(try response.error?.details?.decode(as: WorktreeCreateFailedDetails.self).keptBranch == "theirs")
    #expect(try git(["branch", "--list", "theirs"], in: app).contains("theirs"))
    #expect(try git(["worktree", "list", "--porcelain"], in: app).components(separatedBy: "worktree ").count == 2)
    #expect(
      !fileManager.fileExists(atPath: fixture.baseDirectory.appending(path: "theirs").path(percentEncoded: false)))
    expectTheMacIsAsItWas(fixture)
  }
}

extension String {
  fileprivate nonisolated var trimmingTrailingSlash: String {
    var value = self
    while value.count > 1, value.hasSuffix("/") { value.removeLast() }
    return value
  }
}
