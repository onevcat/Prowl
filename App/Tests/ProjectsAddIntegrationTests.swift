import ComposableArchitecture
import ConcurrencyExtras
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// `projects resolve` and `projects add` against the real repositories reducer and real Git,
/// in temporary folders (docs-ai 099 B2): the preview, the add and the reload after it agree on
/// the root and the kind, and a project in a protected location resolves without Git.
@MainActor
struct ProjectsAddIntegrationTests {
  private let home: String
  private let fileManager = FileManager.default

  init() throws {
    let folder = fileManager.temporaryDirectory.appending(path: "prowl-projects-add-\(UUID().uuidString)")
    try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
    guard let resolved = realpath(folder.path(percentEncoded: false), nil) else {
      throw CocoaError(.fileNoSuchFile)
    }
    home = String(cString: resolved)
    free(resolved)
  }

  private func git(_ arguments: [String], in directory: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git", "-c", "user.name=Prowl", "-c", "user.email=prowl@example.com"] + arguments
    process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
  }

  @Test func previewAddAndReloadAgreeOnTheRootAndTheKind() async throws {
    let main = "\(home)/code/main"
    let worktree = "\(home)/code/wt"
    let plain = "\(home)/code/plain"
    let kept = "\(home)/Documents/kept"
    // The app stores a path as `standardizedFileURL` gives it: `/private/var` is `/var`.
    func stored(_ path: String) -> String {
      let standardized = URL(fileURLWithPath: path).standardizedFileURL.path(percentEncoded: false)
      return RepositoryEntryNormalizer.normalize([PersistedRepositoryEntry(path: standardized, kind: .plain)])
        .first?.path ?? standardized
    }
    for folder in [main, plain, kept] {
      try fileManager.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }
    try git(["init", "-q", "-b", "main"], in: main)
    try git(["commit", "-q", "--allow-empty", "-m", "start"], in: main)
    try git(["worktree", "add", "-q", "-b", "topic", worktree], in: main)

    let saved = LockIsolated([PersistedRepositoryEntry(path: kept, kind: .plain)])
    let gitRoots = LockIsolated<[String]>([])
    let store = Store(initialState: RepositoriesFeature.State()) {
      RepositoriesFeature()
    } withDependencies: {
      $0.repositoryPersistence.loadRepositoryEntries = { saved.value }
      $0.repositoryPersistence.saveRepositoryEntries = { saved.setValue($0) }
      $0.repositoryPersistence.saveRepositorySnapshot = { _ in }
      $0.repositoryIconDetector.detect = { _ in nil }
    }
    store.send(.loadPersistedRepositories)
    try await waitUntil { store.state.snapshotPersistencePhase.hasLoadedLiveRepositories }
    let feature = withDependencies {
      $0.gitClient.repoRoot = { url in
        gitRoots.withValue { $0.append(url.path(percentEncoded: false)) }
        return try await GitClientDependency.liveValue.repoRoot(url)
      }
    } operation: {
      RepositoriesFeature()
    }

    let handler = ProjectsCommandHandler(
      environment: .init(
        home: home,
        projectRoots: { store.state.repositoryRoots.compactMap { $0.localURL?.path(percentEncoded: false) } },
        projectKind: { store.state.repositories[id: $0]?.kind },
        isReady: { store.state.snapshotPersistencePhase.hasLoadedLiveRepositories },
        resolveAdd: { await feature.resolveRepositoryAdd($0) },
        startBackgroundAdd: { id, entry in
          store.send(.repositoryManagement(.addRepositoryEntriesInBackground(requestID: id, [entry])))
        },
        backgroundAddOutcomes: { store.state.backgroundRepositoryAddOutcomes[$0] },
        consumeBackgroundAddOutcomes: { id in
          store.send(.repositoryManagement(.backgroundRepositoryAddOutcomesConsumed(id)))
        },
        worktreeID: { root in
          guard let repository = store.state.repositories[id: root] else { return nil }
          return repository.terminalWorktree?.id
            ?? repository.worktrees.first { $0.localURL?.path(percentEncoded: false) == root }?.id
            ?? repository.worktrees.first?.id
        },
        loadFailure: { store.state.loadFailuresByID[$0] },
        sleep: { try? await Task.sleep(for: $0) },
        addTimeout: .seconds(60)
      )
    )
    func send(_ command: Command) async throws -> ProjectsCommandProject {
      let response = await handler.handle(envelope: CommandEnvelope(output: .json, command: command))
      #expect(response.ok, "\(String(describing: response.error))")
      return try JSONDecoder().decode(ProjectsCommandProject.self, from: try #require(response.data).bytes)
    }

    // A plain folder.
    let plainPreview = try await send(.projectsResolve(ProjectsResolveInput(path: plain)))
    let plainAdd = try await send(.projectsAdd(ProjectsAddInput(path: plain, expectedRoot: plainPreview.root)))
    #expect(plainPreview.root == stored(plain))
    #expect(plainPreview.kind == "plain")
    #expect(plainAdd.root == stored(plain))
    #expect(plainAdd.worktreeID == stored(plain))

    // A linked worktree: Prowl's root is the main worktree, as when it is added on the Mac.
    let worktreePreview = try await send(.projectsResolve(ProjectsResolveInput(path: worktree)))
    let worktreeAdd = try await send(
      .projectsAdd(ProjectsAddInput(path: worktree, expectedRoot: worktreePreview.root)))
    #expect(worktreePreview.root == stored(main))
    #expect(worktreePreview.kind == "git")
    #expect(worktreeAdd.root == stored(main))
    #expect(worktreeAdd.worktreeID != nil)

    // A reload keeps both entries as they were added.
    let loaded = store.state.repositories.count
    store.send(.reloadRepositories(animated: false))
    try await waitUntil { !store.state.isRefreshingWorktrees && store.state.repositories.count == loaded }
    #expect(
      saved.value == [
        PersistedRepositoryEntry(path: stored(kept), kind: .plain),
        PersistedRepositoryEntry(path: stored(plain), kind: .plain),
        PersistedRepositoryEntry(path: stored(main), kind: .git),
      ])

    // A project in a protected location resolves from the app state, without Git. (Only the
    // resolution of the command is recorded: a load of every project asks Git about each
    // one, as each reload in the app does.)
    gitRoots.setValue([])
    let keptPreview = try await send(.projectsResolve(ProjectsResolveInput(path: kept)))
    #expect(keptPreview.root == stored(kept))
    #expect(keptPreview.alreadyAdded)
    #expect(gitRoots.value.isEmpty)
  }

  private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock().now.advanced(by: .seconds(30))
    while !condition() {
      guard ContinuousClock().now < deadline else { throw CancellationError() }
      try await Task.sleep(for: .milliseconds(20))
    }
  }
}
