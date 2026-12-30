import ConcurrencyExtras
import DependenciesTestSupport
import Foundation
import IdentifiedCollections
import ProwlCLIShared
import Sharing
import Testing

@testable import Prowl

/// `worktree create` (docs-ai 013.003): the resolution of the repository, the error codes, and
/// the waits before the answer. Time is the injected clock: each poll moves it.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CLIWorktreeCommandHandlerTests {
  typealias Reference = WorktreeCommandHandler.RepositoryReference

  private static let root = "/Users/me/Projects/app/"
  private static let app = Reference(
    id: root, name: "app", path: root, host: nil, supportsWorktrees: true,
    worktrees: [.init(id: root, name: "main", path: root)])

  private static func worktree(_ path: String = "/Users/me/Projects/app-worktrees/swift-otter/") -> Worktree {
    Worktree(
      id: path, name: "swift-otter", detail: "", workingDirectory: URL(fileURLWithPath: path, isDirectory: true),
      repositoryRootURL: URL(fileURLWithPath: root, isDirectory: true))
  }

  private static func created(
    _ worktree: Worktree = worktree(), baseRef: String = "origin/main", fetchFailure: String? = nil,
    isLoaded: Bool = true
  ) -> WorktreeCreationOutcome {
    .created(
      WorktreeCreationOutcome.Created(
        worktree: worktree, repositoryID: root, baseRef: baseRef, fetchFailure: fetchFailure, isLoaded: isLoaded))
  }

  /// The app side of the handler, in memory.
  @MainActor
  final class AppStub {
    var isReady = true
    var repositories = [CLIWorktreeCommandHandlerTests.app]
    var fetchesBeforeCreation = false
    var started: [(id: UUID, request: WorktreeCommandHandler.CreationRequest)] = []
    var outcomes: [UUID: WorktreeCreationOutcome] = [:]
    var consumed: [UUID] = []
    var tabs: Set<Worktree.ID> = []
    /// The polls that waited, each one `pollInterval` of the injected clock.
    var polls = 0
    /// What the creation does when it starts: by default it ends at once, the load lists the
    /// worktree, and the first tab exists.
    var onStart: (AppStub, UUID) -> Void = { stub, id in
      stub.outcomes[id] = CLIWorktreeCommandHandlerTests.created()
      stub.tabs.insert(CLIWorktreeCommandHandlerTests.worktree().id)
    }
    var onPoll: (AppStub) -> Void = { _ in }
  }

  private func makeHandler(_ stub: AppStub, pollInterval: Duration = .milliseconds(50)) -> WorktreeCommandHandler {
    let clock = LockIsolated(ContinuousClock.now)
    return WorktreeCommandHandler(
      environment: .init(
        isReady: { stub.isReady },
        repositories: { stub.repositories },
        fetchesBeforeCreation: { stub.fetchesBeforeCreation },
        startCreation: { id, request in
          stub.started.append((id, request))
          stub.onStart(stub, id)
        },
        outcome: { stub.outcomes[$0] },
        consumeOutcome: { stub.consumed.append($0) },
        hasTab: { stub.tabs.contains($0) },
        sleep: { duration in
          clock.withValue { $0 = $0.advanced(by: duration) }
          await MainActor.run {
            stub.polls += 1
            stub.onPoll(stub)
          }
        },
        now: { clock.value },
        pollInterval: pollInterval
      )
    )
  }

  private func send(
    _ handler: WorktreeCommandHandler, _ input: WorktreeCreateInput = WorktreeCreateInput(repository: "app")
  ) async -> CommandResponse {
    await handler.handle(envelope: CommandEnvelope(output: .json, command: .worktreeCreate(input)))
  }

  private func payload(_ response: CommandResponse) throws -> WorktreeCreateCommandPayload {
    #expect(response.ok, "\(String(describing: response.error))")
    return try JSONDecoder().decode(WorktreeCreateCommandPayload.self, from: try #require(response.data).bytes)
  }

  // MARK: - Check of the caller

  /// The project list changes while the command waits for it, and the name means a different repository then.
  @Test func theCheckGetsTheRepositoryThatTheCommandUses() async throws {
    let other = "/Users/me/Other/app/"
    let stub = AppStub()
    stub.isReady = false
    stub.onPoll = {
      $0.isReady = true
      $0.repositories = [Reference(id: other, name: "app", path: other, supportsWorktrees: true, worktrees: [])]
    }
    let roots = LockIsolated<[String]>([])
    let response = await makeHandler(stub).create(WorktreeCreateInput(repository: "app")) { root in
      roots.withValue { $0.append(root) }
      guard root == Self.root else { throw CommandFailure(CLIErrorCode.missionNotPermitted, "No") }
    }
    #expect(roots.value == [other] && response.error?.code == CLIErrorCode.missionNotPermitted)
    #expect(stub.started.isEmpty)

    stub.repositories = [Self.app]
    let permitted = await makeHandler(stub).create(WorktreeCreateInput(repository: "app")) { root in
      roots.withValue { $0.append(root) }
    }
    #expect(permitted.ok && roots.value == [other, Self.root] && stub.started.count == 1)
  }

  // MARK: - Success

  @Test func createStartsABackgroundCreationAndReturnsTheWorktree() async throws {
    let stub = AppStub()

    let response = await send(makeHandler(stub))

    #expect(response.command == "worktree.create")
    #expect(response.schemaVersion == "prowl.cli.worktree.create.v1")
    let payload = try payload(response)
    #expect(
      payload
        == WorktreeCreateCommandPayload(
          worktree: ListCommandWorktree(
            id: "/Users/me/Projects/app-worktrees/swift-otter/", name: "swift-otter",
            path: "/Users/me/Projects/app-worktrees/swift-otter/", rootPath: Self.root, kind: .git),
          baseRef: "origin/main"))
    #expect(
      stub.started.map(\.request) == [
        WorktreeCommandHandler.CreationRequest(
          repositoryID: Self.root, nameSource: .random, baseRefSource: .repositorySetting, fetchRemote: false)
      ])
    // The outcome does not stay in the app state.
    #expect(stub.consumed == stub.started.map(\.id))
  }

  @Test func theBranchTheBaseAndTheFetchGoToTheCreation() async throws {
    let stub = AppStub()
    let handler = makeHandler(stub)

    _ = try payload(
      await send(
        handler, WorktreeCreateInput(repository: "app", branch: "feature/x", base: "origin/dev", fetch: true)))
    stub.fetchesBeforeCreation = true
    _ = try payload(await send(handler, WorktreeCreateInput(repository: "app")))
    _ = try payload(await send(handler, WorktreeCreateInput(repository: "app", fetch: true)))

    #expect(
      stub.started.map(\.request) == [
        .init(
          repositoryID: Self.root, nameSource: .explicit("feature/x"), baseRefSource: .explicit("origin/dev"),
          fetchRemote: true),
        // Without `--fetch`, the setting of the Mac decides.
        .init(repositoryID: Self.root, nameSource: .random, baseRefSource: .repositorySetting, fetchRemote: true),
        .init(repositoryID: Self.root, nameSource: .random, baseRefSource: .repositorySetting, fetchRemote: true),
      ])
  }

  @Test func aBranchFromHeadHasNoBaseRef() async throws {
    let stub = AppStub()
    stub.onStart = { stub, id in
      stub.outcomes[id] = Self.created(baseRef: "")
      stub.tabs.insert(Self.worktree().id)
    }

    let payload = try payload(await send(makeHandler(stub)))

    #expect(payload.baseRef == nil)
    #expect(payload.warnings == nil)
  }

  @Test func aFailedFetchIsAWarningOfTheSuccess() async throws {
    let stub = AppStub()
    stub.onStart = { stub, id in
      stub.outcomes[id] = Self.created(fetchFailure: "git fetch failed: network unreachable")
      stub.tabs.insert(Self.worktree().id)
    }

    let payload = try payload(await send(makeHandler(stub), WorktreeCreateInput(repository: "app", fetch: true)))

    #expect(
      payload.warnings == [
        WorktreeCommandWarning(code: .fetchFailed, message: "git fetch failed: network unreachable")
      ])
  }

  @Test func aRemoteWorktreeCarriesItsHost() async throws {
    let host = ListCommandHost(profileID: "5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42", label: "mini")
    let location = RemoteRepositoryFixtures.location("/srv/app")
    let created = Worktree(
      name: "swift-otter", detail: "", location: RemoteRepositoryFixtures.location("/srv/app-worktrees/swift-otter"),
      repositoryLocation: location)
    let stub = AppStub()
    stub.repositories = [
      Reference(
        id: location.id, name: "app", path: "/srv/app", host: host, supportsWorktrees: true,
        worktrees: [.init(id: location.id, name: "main", path: "/srv/app")])
    ]
    stub.onStart = { stub, id in
      stub.outcomes[id] = .created(
        .init(worktree: created, repositoryID: location.id, baseRef: "", fetchFailure: nil, isLoaded: true))
      stub.tabs.insert(created.id)
    }

    let payload = try payload(await send(makeHandler(stub), WorktreeCreateInput(repository: "mini:/srv/app")))

    #expect(
      payload.worktree
        == ListCommandWorktree(
          id: created.id, name: "swift-otter", path: "/srv/app-worktrees/swift-otter", rootPath: "/srv/app",
          kind: .git, host: host))
  }

  // MARK: - Waits

  @Test func createWaitsUntilTheProjectListHasLoaded() async throws {
    let stub = AppStub()
    stub.isReady = false
    stub.repositories = []
    stub.onPoll = { stub in
      guard stub.polls == 3 else { return }
      stub.isReady = true
      stub.repositories = [Self.app]
    }

    _ = try payload(await send(makeHandler(stub)))

    #expect(stub.polls == 3)
    #expect(stub.started.count == 1)
  }

  @Test func aProjectListThatDoesNotLoadEndsTheCommandAndStartsNothing() async {
    let stub = AppStub()
    stub.isReady = false

    let response = await send(makeHandler(stub))

    #expect(response.error?.code == CLIErrorCode.worktreeCreateFailed)
    #expect(response.error?.message == "Timed out while waiting for the project list to load.")
    #expect(stub.started.isEmpty)
    #expect(stub.consumed.isEmpty)
    // 30 seconds of the injected clock.
    #expect(stub.polls == 600)
  }

  /// A copy of many files can take minutes: the creation itself has no deadline.
  @Test func theCreationItselfHasNoDeadline() async throws {
    let stub = AppStub()
    stub.onStart = { _, _ in }
    stub.onPoll = { stub in
      guard stub.polls == 240, let id = stub.started.first?.id else { return }
      stub.outcomes[id] = Self.created()
      stub.tabs.insert(Self.worktree().id)
    }

    // Each poll is one minute: the creation ends after four hours.
    _ = try payload(await send(makeHandler(stub, pollInterval: .seconds(60))))

    #expect(stub.polls == 240)
  }

  /// The id of the answer is the id of the worktree as the load after the creation lists it.
  @Test func createAnswersWithTheWorktreeOfTheLoad() async throws {
    let loaded = Self.worktree("/private/var/app-worktrees/swift-otter/")
    let stub = AppStub()
    stub.onStart = { stub, id in
      stub.outcomes[id] = Self.created(Self.worktree("/var/app-worktrees/swift-otter"), isLoaded: false)
    }
    stub.onPoll = { stub in
      guard stub.polls == 5, let id = stub.started.first?.id else { return }
      stub.outcomes[id] = Self.created(loaded, isLoaded: true)
      stub.tabs.insert(loaded.id)
    }

    let payload = try payload(await send(makeHandler(stub)))

    #expect(payload.worktree.id == loaded.id)
    #expect(payload.worktree.path == "/private/var/app-worktrees/swift-otter/")
    #expect(stub.polls == 5)
  }

  /// Git made the worktree, but no load listed it in time: the error says so and gives the
  /// folder, so the caller can find the worktree.
  @Test func aWorktreeThatDoesNotLoadIsAnErrorWithItsFolder() async throws {
    let stub = AppStub()
    stub.onStart = { stub, id in stub.outcomes[id] = Self.created(isLoaded: false) }

    let response = await send(makeHandler(stub))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.worktreeCreateFailed)
    let folder = "/Users/me/Projects/app-worktrees/swift-otter/"
    #expect(error.message == "git created the worktree at \(folder), but Prowl did not load it in time.")
    #expect(
      try #require(error.details).decode(as: WorktreeCreatedDetails.self)
        == WorktreeCreatedDetails(path: "/Users/me/Projects/app-worktrees/swift-otter/", name: "swift-otter"))
    // 30 seconds of the injected clock.
    #expect(stub.polls == 600)
    #expect(stub.consumed == stub.started.map(\.id))
  }

  /// A remote folder and a local folder can have the same path. The details of both
  /// already-created errors name the remote worktree: the id when the app has it, else the
  /// host, so that `label:path` names it. A bare path would name the local folder.
  @Test func theCreatedDetailsOfARemoteWorktreeNameItsHost() async throws {
    let host = ListCommandHost(profileID: "5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42", label: "mini")
    let location = RemoteRepositoryFixtures.location("/srv/app")
    let created = Worktree(
      name: "topic", detail: "", location: RemoteRepositoryFixtures.location("/srv/app-worktrees/topic"),
      repositoryLocation: location)
    func makeStub(isLoaded: Bool) -> AppStub {
      let stub = AppStub()
      stub.repositories = [
        Reference(
          id: location.id, name: "app", path: "/srv/app", host: host, supportsWorktrees: true,
          worktrees: [.init(id: location.id, name: "main", path: "/srv/app")])
      ]
      stub.onStart = { stub, id in
        stub.outcomes[id] = .created(
          .init(worktree: created, repositoryID: location.id, baseRef: "", fetchFailure: nil, isLoaded: isLoaded))
      }
      return stub
    }
    let input = WorktreeCreateInput(repository: "mini:/srv/app")

    // No load listed the worktree: no id yet, the host names it.
    let notLoaded = try #require(await send(makeHandler(makeStub(isLoaded: false)), input).error)
    #expect(
      try #require(notLoaded.details).decode(as: WorktreeCreatedDetails.self)
        == WorktreeCreatedDetails(path: "/srv/app-worktrees/topic", name: "topic", host: host))
    #expect(
      notLoaded.message
        == "git created the worktree at mini:/srv/app-worktrees/topic, but Prowl did not load it in time.")

    // The app has the worktree, but its first tab did not open: the id is known.
    let noTab = try #require(await send(makeHandler(makeStub(isLoaded: true)), input).error)
    let details = try #require(noTab.details).decode(as: WorktreeCreatedDetails.self)
    #expect(
      details
        == WorktreeCreatedDetails(path: "/srv/app-worktrees/topic", name: "topic", id: created.id, host: host))
    #expect(noTab.message.hasPrefix("git created the worktree at mini:/srv/app-worktrees/topic, but its first tab"))

    // What the details give for `create tab` names the remote worktree, never a local
    // worktree with the same path.
    let contexts = [
      ListRuntimeSnapshotBuilder.WorktreeContext(
        id: "/srv/app-worktrees/topic", name: "topic", path: "/srv/app-worktrees/topic", rootPath: "/srv/app",
        kind: .git),
      ListRuntimeSnapshotBuilder.WorktreeContext(
        id: created.id, name: "topic", path: "/srv/app-worktrees/topic", rootPath: "/srv/app", kind: .git,
        host: host),
    ]
    for selector in [try #require(details.id), details.displayPath] {
      guard case .success(let target) = ProwlApp.resolveCLITabCreationTarget(selector, worktrees: contexts) else {
        Issue.record("\(selector) must name one worktree")
        continue
      }
      #expect(target.worktreeID == created.id)
    }
  }

  /// The first tab runs the setup script. A `create tab` before it exists would take its
  /// place, so the command answers only when the tab exists.
  @Test func createAnswersAfterTheFirstTabExists() async throws {
    let stub = AppStub()
    stub.onStart = { stub, id in stub.outcomes[id] = Self.created() }
    stub.onPoll = { stub in
      if stub.polls == 7 { stub.tabs.insert(Self.worktree().id) }
    }

    let payload = try payload(await send(makeHandler(stub)))

    #expect(stub.polls == 7)
    #expect(stub.tabs.contains(payload.worktree.id))
    #expect(payload.warnings == nil)
  }

  /// A success says that `create tab` is safe. When the first tab does not open in time, the
  /// answer is an error that says that the worktree exists, with its folder.
  @Test func aFirstTabThatDoesNotOpenIsAnErrorWithTheFolder() async throws {
    let stub = AppStub()
    stub.onStart = { stub, id in
      stub.outcomes[id] = Self.created(fetchFailure: "git fetch failed: offline")
    }

    let response = await send(makeHandler(stub))

    let error = try #require(response.error)
    #expect(response.ok == false)
    #expect(error.code == CLIErrorCode.worktreeCreateFailed)
    let folder = "/Users/me/Projects/app-worktrees/swift-otter/"
    #expect(
      error.message == """
        git created the worktree at \(folder), but its first tab did not open in time. A tab that you create \
        now can take its place, and then the setup script does not run.
        """)
    #expect(
      try #require(error.details).decode(as: WorktreeCreatedDetails.self)
        == WorktreeCreatedDetails(path: folder, name: "swift-otter", id: folder))
    // 10 seconds of the injected clock.
    #expect(stub.polls == 200)
    #expect(stub.consumed == stub.started.map(\.id))
  }

  /// The client disconnected: the handler stops and gives the outcome up. The creation is
  /// the business of the app.
  @Test func aCancelledCommandGivesTheOutcomeUp() async {
    let stub = AppStub()
    stub.onStart = { _, _ in }
    let handler = makeHandler(stub)
    let started = LockIsolated(false)
    stub.onPoll = { stub in
      if !stub.started.isEmpty { started.setValue(true) }
    }

    let task = Task { await send(handler) }
    while !started.value { await Task.yield() }
    task.cancel()
    let response = await task.value

    #expect(response.ok == false)
    #expect(response.error?.code == CLIErrorCode.worktreeCreateFailed)
    #expect(stub.consumed == stub.started.map(\.id))
  }

  // MARK: - Errors

  @Test func emptyValuesAreInvalid() async {
    let stub = AppStub()
    let handler = makeHandler(stub)

    for input in [
      WorktreeCreateInput(repository: " "),
      WorktreeCreateInput(repository: "app", branch: ""),
      WorktreeCreateInput(repository: "app", base: "  "),
    ] {
      let response = await send(handler, input)
      #expect(response.error?.code == CLIErrorCode.invalidArgument, "\(input)")
    }
    #expect(stub.started.isEmpty)
  }

  @Test(arguments: [
    FailureCase(.repositoryNotFound, CLIErrorCode.targetNotFound, "The repository is not in Prowl any more."),
    FailureCase(
      .notGitRepository, CLIErrorCode.notGitRepository,
      "app is not a Git repository. A plain folder or a workspace has no worktrees."),
    FailureCase(.repositoryBeingRemoved, CLIErrorCode.worktreeCreateFailed, "The repository is being removed."),
    FailureCase(
      .noAvailableName, CLIErrorCode.worktreeCreateFailed,
      "Each default worktree name is in use. Give a name with --branch."),
    FailureCase(
      .branchNameInvalid, CLIErrorCode.branchNameInvalid,
      "'feature/x' is not a valid branch name. A branch name has no spaces and follows the rules of Git."),
    FailureCase(
      .branchAlreadyExists, CLIErrorCode.branchAlreadyExists,
      "The repository already has a branch or a worktree with the name 'feature/x'."),
    FailureCase(
      .baseRefNotFound("origin/gone"), CLIErrorCode.baseRefNotFound,
      "The base ref 'origin/gone' does not name a commit. Nothing was created."),
    FailureCase(
      .creationFailed("Git command failed: wt sw\nboom"), CLIErrorCode.worktreeCreateFailed,
      "The worktree could not be created: Git command failed: wt sw\nboom"),
  ])
  func eachFailureHasItsCode(_ failureCase: FailureCase) async throws {
    let stub = AppStub()
    stub.onStart = { stub, id in stub.outcomes[id] = .failed(failureCase.failure, outputTail: []) }

    let response = await send(makeHandler(stub), WorktreeCreateInput(repository: "app", branch: "feature/x"))

    #expect(response.ok == false)
    #expect(response.data == nil)
    #expect(response.error?.code == failureCase.code)
    #expect(response.error?.message == failureCase.message)
    #expect(response.error?.details == nil)
    #expect(stub.consumed == stub.started.map(\.id))
  }

  @Test func aFailedCreationCarriesTheEndOfTheGitOutput() async throws {
    let stub = AppStub()
    stub.onStart = { stub, id in
      stub.outcomes[id] = .failed(
        .creationFailed("Git command failed: wt sw"),
        outputTail: ["Preparing worktree (new branch 'x')", "fatal: could not create leading directories"])
    }

    let response = await send(makeHandler(stub))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.worktreeCreateFailed)
    #expect(
      try #require(error.details).decode(as: WorktreeOutputTailDetails.self)
        == WorktreeOutputTailDetails(outputTail: [
          "Preparing worktree (new branch 'x')", "fatal: could not create leading directories",
        ]))
  }

  /// A branch that can remain after the cleanup is in the details, also without output.
  @Test func aFailedCreationNamesTheBranchThatCanRemain() async throws {
    let stub = AppStub()
    stub.onStart = { stub, id in
      stub.outcomes[id] = .failed(
        .creationFailed("The remote host could not be reached."), outputTail: [], keptBranch: "topic")
    }

    let response = await send(makeHandler(stub))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.worktreeCreateFailed)
    #expect(
      try #require(error.details).decode(as: WorktreeOutputTailDetails.self)
        == WorktreeOutputTailDetails(outputTail: [], keptBranch: "topic"))
  }

  /// `git branch` failed, and then a branch with the name existed: the code stays
  /// `BRANCH_ALREADY_EXISTS`, and the error has the output of git and the branch that can
  /// remain, without a claim that the attempt made it.
  @Test func aBranchThatExistsAfterAFailedGitBranchIsNamed() async throws {
    let stub = AppStub()
    stub.onStart = { stub, id in
      stub.outcomes[id] = .failed(
        .branchAlreadyExists, outputTail: ["error: could not lock config file .git/config: File exists"],
        keptBranch: "feature/x")
    }

    let response = await send(makeHandler(stub), WorktreeCreateInput(repository: "app", branch: "feature/x"))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.branchAlreadyExists)
    #expect(
      error.message == """
        git branch failed, and the branch 'feature/x' exists now. It can be from this attempt or from another tool, \
        so Prowl did not delete it. Check it before you use or delete it.
        """)
    #expect(
      try #require(error.details).decode(as: WorktreeOutputTailDetails.self)
        == WorktreeOutputTailDetails(
          outputTail: ["error: could not lock config file .git/config: File exists"], keptBranch: "feature/x"))
  }

  @Test func aPlainFolderIsNotAGitRepository() async {
    let stub = AppStub()
    stub.repositories = [
      Reference(
        id: "/Users/me/notes/", name: "notes", path: "/Users/me/notes/", host: nil, supportsWorktrees: false,
        worktrees: [])
    ]

    let response = await send(makeHandler(stub), WorktreeCreateInput(repository: "notes"))

    #expect(response.error?.code == CLIErrorCode.notGitRepository)
    #expect(stub.started.isEmpty)
  }

  @Test func anUnknownRepositoryIsNotFound() async {
    let stub = AppStub()

    let response = await send(makeHandler(stub), WorktreeCreateInput(repository: "other"))

    #expect(response.error?.code == CLIErrorCode.targetNotFound)
    #expect(response.error?.message == "No repository or worktree matches 'other'.")
    #expect(stub.started.isEmpty)
  }

  /// The error lists an id for each repository, so the caller can try again with one.
  @Test func aReferenceToTwoRepositoriesIsNotUniqueAndListsTheirIDs() async throws {
    let other = Reference(
      id: "/Users/me/Projects/lib/", name: "lib", path: "/Users/me/Projects/lib/", host: nil,
      supportsWorktrees: true,
      worktrees: [.init(id: "/Users/me/Projects/lib/", name: "main", path: "/Users/me/Projects/lib/")])
    let stub = AppStub()
    stub.repositories = [Self.app, other]

    let response = await send(makeHandler(stub), WorktreeCreateInput(repository: "main"))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.targetNotUnique)
    #expect(
      error.message
        == "'main' matches 2 repositories. Use one of these ids: /Users/me/Projects/app/, /Users/me/Projects/lib/")
    #expect(
      try #require(error.details).decode(as: WorktreeCandidatesDetails.self)
        == WorktreeCandidatesDetails(candidates: [
          .init(id: "/Users/me/Projects/app/", name: "app", path: "/Users/me/Projects/app/"),
          .init(id: "/Users/me/Projects/lib/", name: "lib", path: "/Users/me/Projects/lib/"),
        ]))
    #expect(stub.started.isEmpty)
  }

  // MARK: - Repository resolution

  private static let profile = HostProfile(
    id: RemoteRepositoryFixtures.hostProfileID, alias: "mini", recipe: SSHConnectionRecipe(destination: "mini"),
    connectionKey: ConnectionKey(user: "dev", hostname: "mini.local"))

  /// Two local Git repositories, a plain folder, and a remote Git repository with the path
  /// and the name of the first.
  private static func state() -> RepositoriesFeature.State {
    func local(_ path: String, name: String, branches: [(String, String)]) -> Repository {
      let root = RepositoryLocation.local(URL(filePath: path, directoryHint: .isDirectory))
      return Repository(
        location: root, name: name,
        worktrees: IdentifiedArray(
          uniqueElements: branches.map { branch, folder in
            Worktree(
              name: branch, detail: "",
              location: .local(URL(filePath: folder, directoryHint: .isDirectory)), repositoryLocation: root)
          }))
    }
    let app = local(
      "/srv/app", name: "app", branches: [("main", "/srv/app"), ("feature/x", "/srv/app-worktrees/feature/x")])
    let lib = local("/srv/lib", name: "lib", branches: [("main", "/srv/lib"), ("app", "/srv/lib-worktrees/app")])
    let notes = Repository(
      location: .local(URL(filePath: "/srv/notes", directoryHint: .isDirectory)), name: "notes", kind: .plain,
      worktrees: [])
    let remote = RemoteRepositoryFixtures.gitRepository(path: "/srv/app", name: "remote-app")
    var state = RepositoriesFeature.State()
    state.repositories = [app, lib, notes, remote]
    state.repositoryRoots = [app.location, lib.location, notes.location, remote.location]
    return state
  }

  private func resolve(_ reference: String) -> Result<String, WorktreeCommandHandler.ResolutionFailure> {
    @Shared(.hostProfiles) var hostProfiles: [HostProfile]
    $hostProfiles.withLock { $0 = [Self.profile] }
    let references = WorktreeCommandHandler.repositoryReferences(in: Self.state())
    return WorktreeCommandHandler.resolveRepository(reference, in: references).map(\.name)
  }

  @Test(.dependencies) func theReferencesDescribeEachLoadedRepository() {
    @Shared(.hostProfiles) var hostProfiles: [HostProfile]
    $hostProfiles.withLock { $0 = [Self.profile] }

    let references = WorktreeCommandHandler.repositoryReferences(in: Self.state())

    #expect(references.map(\.name) == ["app", "lib", "notes", "remote-app"])
    #expect(references.map(\.supportsWorktrees) == [true, true, false, true])
    #expect(references.map(\.path) == ["/srv/app/", "/srv/lib/", "/srv/notes/", "/srv/app"])
    #expect(references[0].worktrees.map(\.name) == ["main", "feature/x"])
    #expect(references[0].host == nil)
    #expect(
      references[3].host
        == ListCommandHost(profileID: Self.profile.id.uuidString.lowercased(), label: "mini"))
  }

  @Test(.dependencies) func aRepositoryResolvesByItsIDItsPathAndItsName() {
    #expect(resolve("/srv/lib/") == .success("lib"))
    // A person types the path without the trailing slash that Prowl stores.
    #expect(resolve("/srv/lib") == .success("lib"))
    #expect(resolve("lib") == .success("lib"))
    #expect(resolve("remote-app") == .success("remote-app"))
  }

  @Test(.dependencies) func aRepositoryResolvesByOneOfItsWorktrees() {
    #expect(resolve("/srv/app-worktrees/feature/x") == .success("app"))
    #expect(resolve("/srv/app-worktrees/feature/x/") == .success("app"))
    #expect(resolve("feature/x") == .success("app"))
    #expect(resolve("/srv/lib-worktrees/app") == .success("lib"))
  }

  /// A bare path is a folder of this Mac. A remote folder is `alias:/path`, or its id.
  @Test(.dependencies) func aBarePathMatchesLocalOnlyAndAliasPathMatchesRemote() {
    #expect(resolve("/srv/app") == .success("app"))
    #expect(resolve("mini:/srv/app") == .success("remote-app"))
    #expect(resolve("mini:/srv/app/") == .success("remote-app"))
    #expect(resolve(RemoteRepositoryFixtures.location("/srv/app").id) == .success("remote-app"))
    #expect(resolve("other:/srv/app") == .failure(.notFound))
  }

  /// A plain folder resolves, so that the command can say that it is no Git repository.
  @Test(.dependencies) func aPlainFolderResolvesToItsRepository() {
    #expect(resolve("/srv/notes") == .success("notes"))
    #expect(resolve("notes") == .success("notes"))
  }

  @Test(.dependencies) func aReferenceThatNamesNothingIsNotFound() {
    #expect(resolve("missing") == .failure(.notFound))
    #expect(resolve("/srv") == .failure(.notFound))
    #expect(resolve("/srv/app/Sources") == .failure(.notFound))
    #expect(resolve("") == .failure(.notFound))
  }

  /// `app` is the name of a repository and the branch of a worktree in another one; `main`
  /// is a branch in three repositories, one of them remote. Unlike `create tab`, a local
  /// repository does not win over a remote one.
  @Test(.dependencies) func aNameInTwoRepositoriesIsNotUnique() {
    func names(_ reference: String) -> [String]? {
      @Shared(.hostProfiles) var hostProfiles: [HostProfile]
      $hostProfiles.withLock { $0 = [Self.profile] }
      let references = WorktreeCommandHandler.repositoryReferences(in: Self.state())
      guard case .failure(.notUnique(let matches)) = WorktreeCommandHandler.resolveRepository(reference, in: references)
      else { return nil }
      return matches.map(\.name)
    }

    #expect(names("app") == ["app", "lib"])
    #expect(names("main") == ["app", "lib", "remote-app"])
  }

  /// Two worktrees of one repository with the reference are one repository.
  @Test func matchesInOneRepositoryAreOneRepository() {
    let repository = Reference(
      id: "/srv/app/", name: "app", path: "/srv/app/", host: nil, supportsWorktrees: true,
      worktrees: [
        .init(id: "/srv/app/", name: "app", path: "/srv/app/"),
        .init(id: "/srv/app-worktrees/app/", name: "app", path: "/srv/app-worktrees/app/"),
      ])

    #expect(WorktreeCommandHandler.resolveRepository("app", in: [repository]) == .success(repository))
  }

  /// An id or a path names one folder, so it wins over a name that is spelled the same.
  @Test func anIDOrAPathWinsOverAName() {
    let named = Reference(
      id: "/srv/other/", name: "/srv/app", path: "/srv/other/", host: nil, supportsWorktrees: true,
      worktrees: [.init(id: "/srv/other/", name: "/srv/app/", path: "/srv/other/")])

    #expect(WorktreeCommandHandler.resolveRepository("/srv/app", in: [named, Self.srvApp]) == .success(Self.srvApp))
    #expect(WorktreeCommandHandler.resolveRepository("/srv/app/", in: [named, Self.srvApp]) == .success(Self.srvApp))
    #expect(WorktreeCommandHandler.resolveRepository("/srv/app", in: [named]) == .success(named))
  }

  private static let srvApp = Reference(
    id: "/srv/app/", name: "app", path: "/srv/app/", host: nil, supportsWorktrees: true,
    worktrees: [.init(id: "/srv/app/", name: "main", path: "/srv/app/")])

  nonisolated struct FailureCase: Sendable, CustomTestStringConvertible {
    let failure: WorktreeCreationFailure
    let code: String
    let message: String

    init(_ failure: WorktreeCreationFailure, _ code: String, _ message: String) {
      self.failure = failure
      self.code = code
      self.message = message
    }

    var testDescription: String { code + " for \(failure)" }
  }
}
