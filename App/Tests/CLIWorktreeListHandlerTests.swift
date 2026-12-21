import ConcurrencyExtras
import Dependencies
import DependenciesTestSupport
import Foundation
import IdentifiedCollections
import ProwlCLIShared
import Sharing
import Testing

@testable import Prowl

/// `worktree list` (docs-ai 013.003): the repositories in the list, the order of the
/// worktrees, the archived worktrees, the errors, and the wait for the project list. Time is
/// the injected clock: each poll moves it.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CLIWorktreeListHandlerTests {
  typealias Reference = WorktreeCommandHandler.RepositoryReference
  typealias WorktreeReference = WorktreeCommandHandler.WorktreeReference

  private static let archivedAt = Date(timeIntervalSince1970: 1_765_000_000)
  private static let app = Reference(
    id: "/Users/me/Projects/app/", name: "app", path: "/Users/me/Projects/app/", host: nil, supportsWorktrees: true,
    worktrees: [
      WorktreeReference(id: "/Users/me/Projects/app/", name: "main", path: "/Users/me/Projects/app/", isMain: true),
      WorktreeReference(
        id: "/Users/me/Projects/app-worktrees/topic/", name: "topic", path: "/Users/me/Projects/app-worktrees/topic/"),
      WorktreeReference(
        id: "/Users/me/Projects/app-worktrees/old/", name: "old", path: "/Users/me/Projects/app-worktrees/old/",
        archivedAt: archivedAt),
    ])
  private static let notes = Reference(
    id: "/Users/me/notes/", name: "notes", path: "/Users/me/notes/", host: nil, supportsWorktrees: false,
    worktrees: [])
  private static let host = ListCommandHost(profileID: "5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42", label: "mini")
  private static let remote = Reference(
    id: "ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/lib", name: "lib", path: "/srv/lib", host: host,
    supportsWorktrees: true,
    worktrees: [
      WorktreeReference(
        id: "ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/lib", name: "main", path: "/srv/lib", isMain: true)
    ])

  /// The app side of the handler, in memory. Each write is an issue: the command reads only.
  @MainActor
  final class AppStub {
    var isReady = true
    var repositories = [CLIWorktreeListHandlerTests.app, CLIWorktreeListHandlerTests.notes]
    var polls = 0
    var onPoll: (AppStub) -> Void = { _ in }
  }

  private func makeHandler(_ stub: AppStub) -> WorktreeCommandHandler {
    let clock = LockIsolated(ContinuousClock.now)
    var environment = WorktreeCommandHandler.Environment(
      isReady: { stub.isReady },
      repositories: { stub.repositories },
      fetchesBeforeCreation: { false },
      startCreation: { _, _ in Issue.record("A list must not start a creation") },
      outcome: { _ in nil },
      consumeOutcome: { _ in Issue.record("A list must not consume an outcome") },
      hasTab: { _ in false },
      sleep: { duration in
        clock.withValue { $0 = $0.advanced(by: duration) }
        await MainActor.run {
          stub.polls += 1
          stub.onPoll(stub)
        }
      },
      now: { clock.value }
    )
    environment.startArchive = { _, _, _ in Issue.record("A list must not start an archive") }
    environment.consumeArchiveOutcome = { _ in Issue.record("A list must not consume an outcome") }
    return WorktreeCommandHandler(environment: environment)
  }

  private func send(
    _ handler: WorktreeCommandHandler, _ input: WorktreeListInput = WorktreeListInput()
  ) async -> CommandResponse {
    await handler.handle(envelope: CommandEnvelope(output: .json, command: .worktreeList(input)))
  }

  private func payload(_ response: CommandResponse) throws -> WorktreeListCommandPayload {
    #expect(response.ok, "\(String(describing: response.error))")
    return try JSONDecoder().decode(WorktreeListCommandPayload.self, from: try #require(response.data).bytes)
  }

  private static func item(
    _ worktree: WorktreeReference, of repository: Reference, archivedAt: String? = nil
  ) -> WorktreeListItem {
    WorktreeListItem(
      worktree: ListCommandWorktree(
        id: worktree.id, name: worktree.name, path: worktree.path, rootPath: repository.path, kind: .git,
        host: repository.host),
      isMain: worktree.isMain,
      archivedAt: archivedAt)
  }

  // MARK: - Success

  @Test func listWithoutARepositoryListsEachGitRepositoryWithoutTheArchivedWorktrees() async throws {
    let stub = AppStub()
    stub.repositories = [Self.app, Self.notes, Self.remote]

    let response = await send(makeHandler(stub))

    #expect(response.command == "worktree.list")
    #expect(response.schemaVersion == "prowl.cli.worktree.list.v1")
    #expect(
      try payload(response)
        == WorktreeListCommandPayload(items: [
          Self.item(Self.app.worktrees[0], of: Self.app),
          Self.item(Self.app.worktrees[1], of: Self.app),
          Self.item(Self.remote.worktrees[0], of: Self.remote),
        ]))
  }

  @Test func includeArchivedListsTheArchivedWorktreesWithTheirDate() async throws {
    let stub = AppStub()

    let listed = try payload(await send(makeHandler(stub), WorktreeListInput(includeArchived: true)))

    #expect(listed.count == 3)
    #expect(listed.items.map(\.worktree.name) == ["main", "topic", "old"])
    #expect(listed.items.map(\.archived) == [false, false, true])
    #expect(listed.items[2] == Self.item(Self.app.worktrees[2], of: Self.app, archivedAt: "2025-12-06T05:46:40Z"))
  }

  @Test func aRepositoryListsOnlyItsOwnWorktrees() async throws {
    let stub = AppStub()
    stub.repositories = [Self.app, Self.remote]

    let byWorktree = try payload(
      await send(makeHandler(stub), WorktreeListInput(repository: "/Users/me/Projects/app-worktrees/topic")))
    #expect(byWorktree.items.map(\.worktree.name) == ["main", "topic"])
    let remote = try payload(await send(makeHandler(stub), WorktreeListInput(repository: "mini:/srv/lib")))
    #expect(remote.items == [Self.item(Self.remote.worktrees[0], of: Self.remote)])
    #expect(remote.items.first?.worktree.host == Self.host)
  }

  @Test func noGitRepositoryIsAnEmptyList() async throws {
    let stub = AppStub()
    stub.repositories = [Self.notes]

    #expect(try payload(await send(makeHandler(stub))) == WorktreeListCommandPayload(items: []))
  }

  // MARK: - Errors

  @Test(arguments: ["notes", "/Users/me/notes"])
  func aPlainFolderOrAWorkspaceIsNotAGitRepository(reference: String) async throws {
    let stub = AppStub()

    let response = await send(makeHandler(stub), WorktreeListInput(repository: reference))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.notGitRepository)
    #expect(error.message == "notes is not a Git repository. A plain folder or a workspace has no worktrees.")
    #expect(response.schemaVersion == "prowl.cli.worktree.list.v1")
  }

  @Test func anUnknownRepositoryIsNotFound() async throws {
    let stub = AppStub()

    let response = await send(makeHandler(stub), WorktreeListInput(repository: "other"))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.targetNotFound)
    #expect(error.message == "No repository or worktree matches 'other'.")
  }

  @Test func aReferenceToTwoRepositoriesIsNotUniqueAndListsTheirIDs() async throws {
    let stub = AppStub()
    stub.repositories = [Self.app, Self.remote]

    let response = await send(makeHandler(stub), WorktreeListInput(repository: "main"))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.targetNotUnique)
    #expect(
      error.message
        == """
        'main' matches 2 repositories. Use one of these ids: /Users/me/Projects/app/, \
        ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/lib
        """)
    #expect(
      try #require(error.details).decode(as: WorktreeCandidatesDetails.self)
        == WorktreeCandidatesDetails(candidates: [
          .init(id: "/Users/me/Projects/app/", name: "app", path: "/Users/me/Projects/app/"),
          .init(id: "ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/lib", name: "lib", path: "mini:/srv/lib"),
        ]))
  }

  @Test(arguments: ["", "  "])
  func aBlankRepositoryIsInvalid(reference: String) async {
    let stub = AppStub()
    stub.isReady = false

    let response = await send(makeHandler(stub), WorktreeListInput(repository: reference))

    #expect(response.error?.code == CLIErrorCode.invalidArgument)
    #expect(response.error?.message == "The repository must not be empty.")
    // The check comes before the wait for the project list.
    #expect(stub.polls == 0)
  }

  // MARK: - Startup

  @Test func listWaitsUntilTheProjectListHasLoaded() async throws {
    let stub = AppStub()
    stub.isReady = false
    stub.repositories = []
    stub.onPoll = { stub in
      if stub.polls == 3 {
        stub.isReady = true
        stub.repositories = [CLIWorktreeListHandlerTests.app]
      }
    }

    let listed = try payload(await send(makeHandler(stub)))

    #expect(stub.polls == 3)
    #expect(listed.items.map(\.worktree.name) == ["main", "topic"])
  }

  @Test func aProjectListThatDoesNotLoadEndsTheCommand() async throws {
    let stub = AppStub()
    stub.isReady = false

    let response = await send(makeHandler(stub))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.worktreeListFailed)
    #expect(error.message == "Timed out while waiting for the project list to load.")
    #expect(response.command == "worktree.list")
  }

  // MARK: - Order

  private static let profile = HostProfile(
    id: RemoteRepositoryFixtures.hostProfileID, alias: "mini", recipe: SSHConnectionRecipe(destination: "mini"),
    connectionKey: ConnectionKey(user: "dev", hostname: "mini.local"))

  /// A Git repository with the worktrees `a` to `e`: `d` is pinned, `b` and `e` are
  /// archived, and the person moved `c` before `a`. A remote repository is first in the
  /// sidebar, and a pending creation adds a row.
  private static func state() -> RepositoriesFeature.State {
    let root = RepositoryLocation.local(URL(filePath: "/srv/app", directoryHint: .isDirectory))
    func worktree(_ name: String, _ folder: String) -> Worktree {
      Worktree(
        name: name, detail: "", location: .local(URL(filePath: folder, directoryHint: .isDirectory)),
        repositoryLocation: root)
    }
    let app = Repository(
      location: root, name: "app",
      worktrees: IdentifiedArray(
        uniqueElements: ["a", "b", "c", "d", "e"].map { worktree($0, "/srv/app-worktrees/\($0)") }
          + [worktree("main", "/srv/app")]))
    let remote = RemoteRepositoryFixtures.gitRepository(path: "/srv/lib", name: "lib")
    let id: (String) -> Worktree.ID = { name in app.worktrees.first { $0.name == name }!.id }
    var state = RepositoriesFeature.State()
    state.repositories = [app, remote]
    state.repositoryRoots = [app.location, remote.location]
    state.sidebarLayout = SidebarLayout(repositoryIDs: [remote.id, app.id])
    state.pinnedWorktreeIDs = [id("d")]
    state.worktreeOrderByRepository = [app.id: [id("c"), id("a")]]
    state.archivedWorktrees = [
      ArchivedWorktree(id: id("e"), archivedAt: Date(timeIntervalSince1970: 2_000)),
      ArchivedWorktree(id: id("b"), archivedAt: Date(timeIntervalSince1970: 1_000)),
    ]
    state.pendingWorktrees = [
      PendingWorktree(
        id: "/srv/app-worktrees/pending", repositoryID: app.id,
        progress: WorktreeCreationProgress(stage: .choosingWorktreeName, worktreeName: "pending"))
    ]
    return state
  }

  @Test(.dependencies) func theReferencesHaveTheOrderOfTheSidebarAndTheArchivedWorktreesLast() async throws {
    @Shared(.hostProfiles) var hostProfiles: [HostProfile]
    $hostProfiles.withLock { $0 = [Self.profile] }
    let state = Self.state()
    let stub = AppStub()
    stub.repositories = WorktreeCommandHandler.repositoryReferences(in: state)

    let all = try payload(await send(makeHandler(stub), WorktreeListInput(includeArchived: true)))

    #expect(all.items.map(\.worktree.rootPath) == ["/srv/lib"] + Array(repeating: "/srv/app/", count: 6))
    // Main, pinned, the order of the person, then the archived ones, the oldest first. The
    // pending creation is not in the list.
    #expect(all.items.map(\.worktree.name) == ["main", "main", "d", "c", "a", "b", "e"])
    #expect(all.items.map(\.isMain) == [true, true, false, false, false, false, false])
    #expect(all.items.map(\.archivedAt) == [nil, nil, nil, nil, nil, "1970-01-01T00:16:40Z", "1970-01-01T00:33:20Z"])
    #expect(
      all.items.first?.worktree.host
        == ListCommandHost(
          profileID: Self.profile.id.uuidString.lowercased(), label: "mini"))
    // The order of the visible worktrees is the order of the sidebar.
    let app = try #require(state.repositories.first { $0.name == "app" })
    let visible = try payload(await send(makeHandler(stub), WorktreeListInput(repository: "app")))
    #expect(visible.items.map(\.worktree.id) == state.orderedWorktrees(in: app).map(\.id))
  }
}
