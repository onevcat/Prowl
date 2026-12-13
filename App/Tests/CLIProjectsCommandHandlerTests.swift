import ConcurrencyExtras
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// `projects resolve`, `projects add`, `projects suggest` and `folders list` (docs-ai 099 B2).
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CLIProjectsCommandHandlerTests {
  private let home: String
  private let project: String
  private let fileManager = FileManager.default

  init() throws {
    let folder = fileManager.temporaryDirectory.appending(path: "prowl-projects-\(UUID().uuidString)")
    try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
    home = folder.realPath.path(percentEncoded: false).trimmingTrailingSlash
    project = "\(home)/code/app"
    try fileManager.createDirectory(atPath: "\(project)/Sources", withIntermediateDirectories: true)
    try fileManager.createDirectory(atPath: "\(home)/Documents/secret", withIntermediateDirectories: true)
  }

  /// The app side of the handler, in memory.
  @MainActor
  final class AppStub {
    var projectRoots: [String] = []
    var projectKinds: [String: Repository.Kind] = [:]
    var isReady = true
    var started: [(UUID, PersistedRepositoryEntry)] = []
    var resolveCount = 0
    var outcomes: [UUID: [RepositoryAddOutcome]] = [:]
    var consumed: [UUID] = []
    var worktreeIDs: [String: String] = [:]
    var loadFailures: [String: String] = [:]
    /// What the add does when it starts: by default it saves the folder and loads it.
    var onStart: (AppStub, UUID, PersistedRepositoryEntry) -> Void = { stub, id, entry in
      let path = entry.path
      let wasThere = stub.projectRoots.contains(path)
      stub.outcomes[id] = [
        RepositoryAddOutcome(requestedPath: path, status: wasThere ? .alreadyAdded(entry) : .added(entry))
      ]
      stub.projectRoots.append(path)
      stub.worktreeIDs[path] = path
    }
  }

  private func makeHandler(
    _ stub: AppStub, root: String? = nil, roots: [String]? = nil, fileSystem: LocalFileSystem = .live,
    folderTimeout: Duration = .seconds(10), addTimeout: Duration = .seconds(30),
    promptDelay: Duration = .seconds(1), now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
  ) -> ProjectsCommandHandler {
    // Each resolution of a folder takes the next root of `roots`, or else `root`.
    let resolvedRoots = LockIsolated(roots ?? [])
    let resolvedRoot = root
    return ProjectsCommandHandler(
      environment: .init(
        home: home,
        fileSystem: fileSystem,
        projectRoots: { stub.projectRoots },
        projectKind: { stub.projectKinds[$0] },
        isReady: { stub.isReady },
        resolveAdd: { url in
          await MainActor.run { stub.resolveCount += 1 }
          let path = url.path(percentEncoded: false).trimmingTrailingSlash
          let next = resolvedRoots.withValue { $0.isEmpty ? nil : $0.removeFirst() }
          return RepositoryAddResolution(
            requestedPath: path, entry: PersistedRepositoryEntry(path: next ?? resolvedRoot ?? path, kind: .git))
        },
        startBackgroundAdd: { id, entry in
          stub.started.append((id, entry))
          stub.onStart(stub, id, entry)
        },
        backgroundAddOutcomes: { stub.outcomes[$0] },
        consumeBackgroundAddOutcomes: { stub.consumed.append($0) },
        worktreeID: { stub.worktreeIDs[$0] },
        loadFailure: { stub.loadFailures[$0] },
        sleep: { _ in await Task.yield() },
        now: now,
        pollInterval: .zero,
        folderTimeout: folderTimeout,
        addTimeout: addTimeout,
        promptDelay: promptDelay
      )
    )
  }

  /// The path as the saved list stores it: `RepositoryEntryNormalizer` gives `/var` for
  /// `/private/var`, and a trailing slash for a folder.
  private func stored(_ path: String) -> String {
    RepositoryEntryNormalizer.normalize([PersistedRepositoryEntry(path: path, kind: .git)]).first?.path ?? path
  }

  private func send(_ handler: ProjectsCommandHandler, _ command: Command) async -> CommandResponse {
    await handler.handle(envelope: CommandEnvelope(output: .json, command: command))
  }

  private func decode<T: Decodable>(_ type: T.Type, _ response: CommandResponse) throws -> T {
    try JSONDecoder().decode(T.self, from: try #require(response.data).bytes)
  }

  @Test func resolveReportsTheRootAndWhetherTheMacHasIt() async throws {
    let stub = AppStub()
    let handler = makeHandler(stub, root: project)

    let response = await send(handler, .projectsResolve(ProjectsResolveInput(path: "\(project)/Sources")))

    #expect(response.ok)
    #expect(response.schemaVersion == "prowl.cli.projects.resolve.v1")
    let payload = try decode(ProjectsCommandProject.self, response)
    #expect(payload.root == stored(project))
    #expect(payload.name == "app")
    #expect(payload.kind == "git")
    #expect(!payload.alreadyAdded)
    #expect(stub.started.isEmpty)
  }

  /// A file system on which macOS answers an open of `folder` with `result`.
  private func fileSystem(opening folder: String, gives result: LocalFileSystem.OpenResult) -> LocalFileSystem {
    var fileSystem = LocalFileSystem.live
    let live = LocalFileSystem.live
    fileSystem.open = { $0 == folder ? result : live.open($0) }
    return fileSystem
  }

  private func needsMacDetails(_ response: CommandResponse) throws -> ProjectsFolderNeedsMacDetails {
    #expect(response.error?.code == CLIErrorCode.folderNeedsMac)
    return try JSONDecoder().decode(
      ProjectsFolderNeedsMacDetails.self, from: try #require(response.error?.details).bytes)
  }

  /// The caller named a protected folder, and macOS allows it: the command reads it as any
  /// other folder.
  @Test func aProtectedFolderThatMacOSAllowsResolves() async throws {
    let stub = AppStub()
    let handler = makeHandler(stub)

    let response = await send(handler, .projectsResolve(ProjectsResolveInput(path: "\(home)/Documents/secret")))
    let listing = await send(handler, .foldersList(FoldersListInput(path: "\(home)/Documents")))

    let project = try decode(ProjectsCommandProject.self, response)
    #expect(project.root == stored("\(home)/Documents/secret"))
    #expect(!project.alreadyAdded)
    #expect(stub.resolveCount == 1)
    #expect(try decode(FoldersListCommandPayload.self, listing).entries.map(\.name) == ["secret"])
  }

  @Test func aProtectedFolderThatMacOSDeniesNeedsTheMac() async throws {
    let stub = AppStub()
    let handler = makeHandler(stub, fileSystem: fileSystem(opening: "\(home)/Documents", gives: .denied))

    let resolve = await send(handler, .projectsResolve(ProjectsResolveInput(path: "\(home)/Documents/secret")))
    let listing = await send(handler, .foldersList(FoldersListInput(path: "\(home)/Documents")))
    let add = await send(handler, .projectsAdd(ProjectsAddInput(path: "\(home)/Documents/secret")))

    for response in [resolve, listing, add] {
      #expect(!response.ok)
      let details = try needsMacDetails(response)
      #expect(details == .init(path: "\(home)/Documents", reason: .denied))
    }
    #expect(resolve.error?.message.contains("Privacy & Security") == true)
    #expect(stub.resolveCount == 0)
    #expect(stub.started.isEmpty)
  }

  /// macOS asks about one protected folder, and requests for protected folders arrive until
  /// every read place is taken. One open runs; the others wait for their turn
  /// without a read place, then answer `no_answer`. A folder that is not protected lists
  /// in that window, and so does Library, which macOS never asks about.
  @Test func foldersThatAreNotProtectedListWhileProtectedOnesWait() async throws {
    for name in ["Desktop", "Downloads", "Library"] {
      try fileManager.createDirectory(atPath: "\(home)/\(name)", withIntermediateDirectories: true)
    }
    let gate = DispatchSemaphore(value: 0)
    let opens = LockIsolated<[String]>([])
    let library = "\(home)/Library"
    var fileSystem = LocalFileSystem.live
    let live = LocalFileSystem.live
    fileSystem.open = { path in
      opens.withValue { $0.append(path) }
      guard path != library else { return live.open(path) }
      gate.wait()
      return .opened
    }
    let handler = makeHandler(
      AppStub(), fileSystem: fileSystem, folderTimeout: .seconds(5), promptDelay: .milliseconds(600))

    let first = Task { await send(handler, .foldersList(FoldersListInput(path: "\(home)/Documents"))) }
    while opens.value.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    // With the open that waits, these fill every read place until they wait for their turn.
    let waiters = ["Desktop", "Downloads", "Documents/secret"]
    #expect(waiters.count + 1 == ProjectsCommandHandler.maximumReads)
    let others = waiters.map { name in
      Task { await send(handler, .foldersList(FoldersListInput(path: "\(home)/\(name)"))) }
    }
    // The requests are in the wait for their turn now.
    try await Task.sleep(for: .milliseconds(150))
    let ordinary = await send(handler, .foldersList(FoldersListInput(path: "\(home)/code")))
    let libraryListing = await send(handler, .foldersList(FoldersListInput(path: library)))

    #expect(ordinary.ok, "\(String(describing: ordinary.error))")
    #expect(libraryListing.ok, "\(String(describing: libraryListing.error))")
    for task in others {
      #expect(try needsMacDetails(await task.value).reason == .noAnswer)
    }
    #expect(opens.value == ["\(home)/Documents", library])
    gate.signal()
    #expect(await first.value.ok)
  }

  /// A request waited for its turn without a read place. When its turn comes and every
  /// place is taken by slow reads, it opens nothing and answers that the Mac is busy: the
  /// reads that run never pass the limit.
  @Test func aTurnThatComesWhenEveryReadPlaceIsTakenOpensNothing() async throws {
    try fileManager.createDirectory(atPath: "\(home)/Desktop", withIntermediateDirectories: true)
    let openGate = DispatchSemaphore(value: 0)
    let contentsGate = DispatchSemaphore(value: 0)
    let opens = LockIsolated<[String]>([])
    let listings = LockIsolated(0)
    var fileSystem = LocalFileSystem.live
    let live = LocalFileSystem.live
    fileSystem.open = { path in
      opens.withValue { $0.append(path) }
      openGate.wait()
      return .opened
    }
    fileSystem.contents = { path in
      listings.withValue { $0 += 1 }
      contentsGate.wait()
      return try live.contents(path)
    }
    let handler = makeHandler(
      AppStub(), fileSystem: fileSystem, folderTimeout: .seconds(20), promptDelay: .seconds(10))

    // macOS asks about Documents. A request for Desktop waits for its turn.
    let first = Task { await send(handler, .foldersList(FoldersListInput(path: "\(home)/Documents"))) }
    while opens.value.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    let waiter = Task { await send(handler, .foldersList(FoldersListInput(path: "\(home)/Desktop"))) }
    try await Task.sleep(for: .milliseconds(150))
    // Slow reads of other folders take the places that are left.
    let slow = (1..<ProjectsCommandHandler.maximumReads).map { _ in
      Task { await send(handler, .foldersList(FoldersListInput(path: "\(home)/code"))) }
    }
    while listings.value < slow.count { try await Task.sleep(for: .milliseconds(5)) }

    // The person answers. Documents goes on to its listing, which is slow too, so every
    // place is taken when the turn of Desktop comes.
    openGate.signal()
    let refused = await waiter.value

    #expect(refused.error?.code == CLIErrorCode.projectsFailed)
    #expect(refused.error?.message == "Earlier folder reads on the Mac have not ended. Try again later.")
    #expect(opens.value == ["\(home)/Documents"])
    for _ in 0..<ProjectsCommandHandler.maximumReads { contentsGate.signal() }
    #expect(await first.value.ok)
    for task in slow { #expect(await task.value.ok) }
    // The turn was given back: a protected folder opens again.
    openGate.signal()
    contentsGate.signal()
    #expect(await send(handler, .foldersList(FoldersListInput(path: "\(home)/Desktop"))).ok)
  }

  /// Library itself never makes macOS ask. An open of it that is slow is a plain timeout.
  @Test func aSlowOpenOfLibraryIsAPlainTimeout() async throws {
    try fileManager.createDirectory(atPath: "\(home)/Library", withIntermediateDirectories: true)
    let gate = DispatchSemaphore(value: 0)
    var fileSystem = LocalFileSystem.live
    fileSystem.open = { _ in
      gate.wait()
      return .opened
    }
    let handler = makeHandler(AppStub(), fileSystem: fileSystem, folderTimeout: .milliseconds(100))

    let response = await send(handler, .foldersList(FoldersListInput(path: "\(home)/Library")))

    #expect(response.error?.code == CLIErrorCode.projectsFailed)
    #expect(response.error?.message == "Timed out while reading folders on the Mac.")
    gate.signal()
  }

  /// macOS allowed the folder (its open works), and a later read of it is slow. That is a
  /// plain timeout, not a folder that waits for an answer on the Mac.
  @Test func aSlowReadOfAnAllowedProtectedFolderIsAPlainTimeout() async {
    let gate = DispatchSemaphore(value: 0)
    var fileSystem = LocalFileSystem.live
    let live = LocalFileSystem.live
    fileSystem.contents = { path in
      gate.wait()
      return try live.contents(path)
    }
    let handler = makeHandler(AppStub(), fileSystem: fileSystem, folderTimeout: .milliseconds(100))

    let response = await send(handler, .foldersList(FoldersListInput(path: "\(home)/Documents")))

    #expect(response.error?.code == CLIErrorCode.projectsFailed)
    #expect(response.error?.message == "Timed out while reading folders on the Mac.")
    gate.signal()
  }

  /// A listing does not open the protected folders that it shows: the home folder would
  /// else make macOS ask for each of them.
  @Test func aListingOpensNoProtectedSubfolder() async throws {
    let opened = LockIsolated<[String]>([])
    var fileSystem = LocalFileSystem.live
    let live = LocalFileSystem.live
    fileSystem.open = { path in
      opened.withValue { $0.append(path) }
      return live.open(path)
    }
    let handler = makeHandler(AppStub(), fileSystem: fileSystem)

    let response = await send(handler, .foldersList(FoldersListInput(path: home)))

    let entries = try decode(FoldersListCommandPayload.self, response).entries
    let documents = try #require(entries.first { $0.name == "Documents" })
    #expect(documents.needsMac && !documents.isAccessible)
    #expect(opened.value.isEmpty)
  }

  /// macOS asks on the Mac and nobody answers: the open does not return. The command
  /// answers at the deadline with the reason. While that open waits, the next command for
  /// the folder answers at once and starts no second read.
  @Test func aProtectedFolderThatWaitsForAnAnswerOnTheMacSaysSo() async throws {
    let gate = DispatchSemaphore(value: 0)
    let opens = LockIsolated(0)
    let answered = LockIsolated(false)
    let documents = "\(home)/Documents"
    var fileSystem = LocalFileSystem.live
    let live = LocalFileSystem.live
    fileSystem.open = { path in
      guard path == documents else { return live.open(path) }
      opens.withValue { $0 += 1 }
      if !answered.value { gate.wait() }
      return .opened
    }
    // The second command must answer well before the deadline. The gap between them is wide,
    // so a busy CI machine cannot make a quick answer look like a wait for the deadline.
    let handler = makeHandler(
      AppStub(), fileSystem: fileSystem, folderTimeout: .seconds(1), promptDelay: .milliseconds(50))

    let first = await send(handler, .foldersList(FoldersListInput(path: documents)))
    let started = ContinuousClock.now
    let second = await send(handler, .projectsResolve(ProjectsResolveInput(path: "\(documents)/secret")))
    let elapsed = ContinuousClock.now - started

    for response in [first, second] {
      #expect(try needsMacDetails(response) == .init(path: documents, reason: .noAnswer))
    }
    #expect(first.error?.message.contains("asking on the Mac") == true)
    #expect(opens.value == 1)
    #expect(elapsed < .milliseconds(500))
    // The open that waits holds one read place: a folder that is not protected still lists.
    #expect(await send(handler, .foldersList(FoldersListInput(path: "\(home)/code"))).ok)

    // The person answers on the Mac: the open returns, and the next command reads the folder.
    answered.setValue(true)
    gate.signal()
    var third = await send(handler, .foldersList(FoldersListInput(path: documents)))
    // The first open ends on its own thread, a moment after the signal.
    for _ in 0..<100 where !third.ok {
      try await Task.sleep(for: .milliseconds(20))
      third = await send(handler, .foldersList(FoldersListInput(path: documents)))
    }
    #expect(third.ok)
  }

  @Test func aRepositoryRootInAProtectedLocationNeedsTheMac() async {
    let handler = makeHandler(AppStub(), root: "\(home)/Documents")

    let response = await send(handler, .projectsResolve(ProjectsResolveInput(path: project)))

    #expect(response.error?.code == CLIErrorCode.folderNeedsMac)
  }

  @Test func pathsThatAreNotFoldersFail() async {
    let handler = makeHandler(AppStub())
    fileManager.createFile(atPath: "\(home)/notes.txt", contents: Data())

    #expect(
      await send(handler, .projectsResolve(ProjectsResolveInput(path: "\(home)/missing"))).error?.code
        == CLIErrorCode.pathNotFound)
    #expect(
      await send(handler, .projectsResolve(ProjectsResolveInput(path: "\(home)/notes.txt"))).error?.code
        == CLIErrorCode.pathNotDirectory)
    #expect(
      await send(handler, .projectsResolve(ProjectsResolveInput(path: "code/app"))).error?.code
        == CLIErrorCode.invalidArgument)
  }

  @Test func addAddsInTheBackgroundAndReturnsTheWorktree() async throws {
    let stub = AppStub()
    let handler = makeHandler(stub, root: project)

    let response = await send(
      handler, .projectsAdd(ProjectsAddInput(path: "\(project)/Sources", expectedRoot: stored(project))))

    #expect(response.ok, "\(String(describing: response.error))")
    let payload = try decode(ProjectsCommandProject.self, response)
    #expect(payload.root == stored(project))
    #expect(payload.worktreeID == stored(project))
    #expect(!payload.alreadyAdded)
    #expect(stub.started.map(\.1) == [PersistedRepositoryEntry(path: stored(project), kind: .git)])
    // The add saves the entry that was checked: no other resolution after the check.
    #expect(stub.resolveCount == 1)
    while stub.consumed.isEmpty { await Task.yield() }
    #expect(stub.consumed == stub.started.map(\.0))
  }

  /// The Git folder of a linked worktree in a protected location: `git` would read it, so the
  /// folder needs the Mac and Git is not asked.
  @Test func aLinkedWorktreeWithItsGitFolderInAProtectedLocationNeedsTheMac() async throws {
    let worktree = "\(home)/code/wt"
    try fileManager.createDirectory(atPath: worktree, withIntermediateDirectories: true)
    try "gitdir: \(home)/Documents/secret/.git/worktrees/wt\n"
      .write(toFile: "\(worktree)/.git", atomically: true, encoding: .utf8)
    let stub = AppStub()
    let handler = makeHandler(stub)

    let response = await send(handler, .projectsAdd(ProjectsAddInput(path: worktree)))

    #expect(response.error?.code == CLIErrorCode.folderNeedsMac)
    #expect(stub.resolveCount == 0)
    #expect(stub.started.isEmpty)
  }

  /// A project that the Mac has and shows is returned as it is: no add, and no load of
  /// every project.
  @Test func aLoadedProjectIsReturnedWithoutAnAdd() async throws {
    let stub = AppStub()
    stub.projectRoots = [stored(project)]
    stub.worktreeIDs[stored(project)] = stored(project)
    let handler = makeHandler(stub, root: project)

    let response = await send(
      handler, .projectsAdd(ProjectsAddInput(path: project, expectedRoot: stored(project))))

    let payload = try decode(ProjectsCommandProject.self, response)
    #expect(payload.alreadyAdded)
    #expect(payload.worktreeID == stored(project))
    #expect(stub.started.isEmpty)
  }

  @Test func aRepeatedAddReportsThatTheMacHadIt() async throws {
    let stub = AppStub()
    stub.projectRoots = [stored(project)]
    stub.worktreeIDs[stored(project)] = stored(project)
    let handler = makeHandler(stub, root: project)

    let response = await send(handler, .projectsAdd(ProjectsAddInput(path: project)))

    let payload = try decode(ProjectsCommandProject.self, response)
    #expect(payload.alreadyAdded)
  }

  @Test func addRefusesAnotherRootThanTheCallerSaw() async throws {
    let stub = AppStub()
    let handler = makeHandler(stub, root: project)

    let response = await send(
      handler, .projectsAdd(ProjectsAddInput(path: "\(project)/Sources", expectedRoot: "\(project)/Sources")))

    #expect(response.error?.code == CLIErrorCode.projectTargetChanged)
    let details = try JSONDecoder().decode(
      ProjectsTargetChangedDetails.self, from: try #require(response.error?.details).bytes)
    #expect(details.root == stored(project))
    #expect(stub.started.isEmpty)
  }

  @Test func aFailedAddReportsItsMessageAndTakesTheOutcome() async {
    let stub = AppStub()
    stub.onStart = { stub, id, entry in
      stub.outcomes[id] = [RepositoryAddOutcome(requestedPath: entry.path, status: .failed("app: The disk is full."))]
    }
    let handler = makeHandler(stub, root: project)

    let response = await send(handler, .projectsAdd(ProjectsAddInput(path: project)))

    #expect(response.error?.code == CLIErrorCode.projectsFailed)
    #expect(response.error?.message == "app: The disk is full.")
    while stub.consumed.isEmpty { await Task.yield() }
    #expect(stub.consumed.count == 1)
  }

  @Test func addWaitsForTheLaunchLoadAndTimesOut() async {
    let stub = AppStub()
    stub.isReady = false
    let handler = makeHandler(stub, root: project, addTimeout: .milliseconds(200))

    let response = await send(handler, .projectsAdd(ProjectsAddInput(path: project)))

    #expect(response.error?.code == CLIErrorCode.projectsFailed)
    #expect(stub.started.isEmpty)
  }

  @Test func addTakesTheOutcomeAlsoWhenTheLoadTimesOut() async {
    let stub = AppStub()
    // The time moves only when the add starts. It then moves past the add timeout, so the add
    // times out after it started, however long the folder took to resolve.
    let now = LockIsolated(ContinuousClock.now)
    let addTimeout = Duration.seconds(30)
    stub.onStart = { stub, id, entry in
      stub.outcomes[id] = [RepositoryAddOutcome(requestedPath: entry.path, status: .added(entry))]
      now.withValue { $0 = $0.advanced(by: addTimeout) }
    }
    // The load never ends, so the add waits until the deadline.
    let handler = makeHandler(stub, root: project, addTimeout: addTimeout, now: { now.value })

    let response = await send(handler, .projectsAdd(ProjectsAddInput(path: project)))

    #expect(response.error?.code == CLIErrorCode.projectsFailed)
    #expect(
      response.error?.message
        == "The project app was added on the Mac, but it did not load: Timed out while waiting for the project to load."
    )
    while stub.consumed.isEmpty { await Task.yield() }
    #expect(stub.consumed.count == 1)
  }

  /// The person confirmed the root that `resolve` showed. When the folder makes another root
  /// at the add, nothing is saved.
  @Test func addSavesNothingWhenTheRootChangedAfterThePreview() async throws {
    let stub = AppStub()
    let handler = makeHandler(stub, roots: [project, "\(project)/Sources"])

    let preview = try decode(
      ProjectsCommandProject.self,
      await send(handler, .projectsResolve(ProjectsResolveInput(path: "\(project)/Sources"))))
    let response = await send(
      handler, .projectsAdd(ProjectsAddInput(path: "\(project)/Sources", expectedRoot: preview.root)))

    #expect(response.error?.code == CLIErrorCode.projectTargetChanged)
    #expect(stub.started.isEmpty)
  }

  /// The save ends after the command answered. A remote caller still learns of the added
  /// project, once, when the save ends; a local caller has no receiver.
  @Test func aSaveThatEndsAfterTheAnswerReachesTheRemoteReceiverOnce() async throws {
    let stub = AppStub()
    let now = LockIsolated(ContinuousClock.now)
    let addTimeout = Duration.seconds(30)
    let save = LockIsolated<(@MainActor @Sendable () -> Void)?>(nil)
    stub.onStart = { stub, id, entry in
      now.withValue { $0 = $0.advanced(by: addTimeout) }
      save.setValue { @MainActor in
        let outcomes = [RepositoryAddOutcome(requestedPath: entry.path, status: .added(entry))]
        stub.outcomes[id] = outcomes
        BackgroundRepositoryAddEvents.saved(id, outcomes: outcomes)
      }
    }
    let handler = makeHandler(stub, root: project, addTimeout: addTimeout, now: { now.value })
    let changes = LockIsolated<[MirrorRemoteChange]>([])
    let receiver: @Sendable (MirrorRemoteChange) -> Void = { change in changes.withValue { $0.append(change) } }

    let response = await RemoteChangeReceiver.$current.withValue(
      receiver,
      operation: {
        await send(handler, .projectsAdd(ProjectsAddInput(path: project)))
      })
    #expect(response.error?.code == CLIErrorCode.projectsFailed)
    #expect(response.error?.message == "Timed out while waiting for the add.")
    #expect(changes.value.isEmpty)

    // The save calls the receiver before it returns: no wait.
    let finishSave = try #require(save.value)
    finishSave()
    #expect(changes.value == [.projectAdded(name: "app")])
  }

  @Test func aCancelledAddTellsTheAppThatNobodyWaits() async {
    let stub = AppStub()
    stub.onStart = { _, _, _ in }
    let handler = makeHandler(stub, root: project)

    let task = Task { await send(handler, .projectsAdd(ProjectsAddInput(path: project))) }
    while stub.started.isEmpty { await Task.yield() }
    task.cancel()
    let response = await task.value
    while stub.consumed.isEmpty { await Task.yield() }

    #expect(response.ok == false)
    #expect(stub.consumed == stub.started.map(\.0))
  }

  /// A read that does not end does not hold the command: it answers at the deadline, before
  /// the read ends.
  @Test func aReadThatDoesNotEndTimesOut() async {
    let gate = DispatchSemaphore(value: 0)
    var fileSystem = LocalFileSystem.live
    let live = LocalFileSystem.live
    fileSystem.contents = { path in
      gate.wait()
      return try live.contents(path)
    }
    let handler = makeHandler(AppStub(), fileSystem: fileSystem, folderTimeout: .milliseconds(100))

    let response = await send(handler, .foldersList(FoldersListInput(path: home)))

    #expect(response.error?.code == CLIErrorCode.projectsFailed)
    #expect(response.error?.message == "Timed out while reading folders on the Mac.")
    gate.signal()
  }

  /// Reads that run at the same time hold a place each, also before any of them passes its
  /// deadline: the next command fails at once and starts no read.
  @Test func readsThatRunAtTheSameTimeAreLimited() async {
    let gate = DispatchSemaphore(value: 0)
    let started = LockIsolated(0)
    var fileSystem = LocalFileSystem.live
    let live = LocalFileSystem.live
    fileSystem.contents = { path in
      started.withValue { $0 += 1 }
      gate.wait()
      return try live.contents(path)
    }
    let handler = makeHandler(AppStub(), fileSystem: fileSystem, folderTimeout: .seconds(30))

    let waiting = (0..<ProjectsCommandHandler.maximumReads).map { _ in
      Task { await send(handler, .foldersList(FoldersListInput(path: home))) }
    }
    while started.value < ProjectsCommandHandler.maximumReads { await Task.yield() }
    let refused = await send(handler, .foldersList(FoldersListInput(path: home)))

    #expect(refused.error?.message == "Earlier folder reads on the Mac have not ended. Try again later.")
    #expect(started.value == ProjectsCommandHandler.maximumReads)
    for _ in waiting { gate.signal() }
    for task in waiting { #expect(await task.value.ok) }
  }

  /// The root of a project that the Mac has, in a protected location, resolves from the app
  /// state, and Git is not asked. A folder inside the project resolves as any folder that
  /// the app can read, with no try: the Mac reads its projects anyway.
  @Test func aProjectInAProtectedLocationResolvesWithoutATry() async throws {
    let registered = "\(home)/Documents/secret"
    let stub = AppStub()
    stub.projectRoots = [registered]
    stub.projectKinds[registered] = .plain
    try fileManager.createDirectory(atPath: "\(registered)/Sources", withIntermediateDirectories: true)
    // An open of Documents would be denied: no command here may need it.
    let handler = makeHandler(
      stub, root: registered, fileSystem: fileSystem(opening: "\(home)/Documents", gives: .denied))

    let root = await send(handler, .projectsResolve(ProjectsResolveInput(path: registered)))
    #expect(stub.resolveCount == 0)
    let inside = await send(handler, .projectsResolve(ProjectsResolveInput(path: "\(registered)/Sources")))

    let project = try decode(ProjectsCommandProject.self, root)
    #expect(project.root == registered)
    #expect(project.kind == "plain")
    #expect(project.alreadyAdded)
    let insideProject = try decode(ProjectsCommandProject.self, inside)
    #expect(insideProject.root == stored(registered))
    #expect(insideProject.alreadyAdded)
    #expect(stub.resolveCount == 1)
  }

  @Test func foldersListMarksTheProjectsTheMacHas() async throws {
    let stub = AppStub()
    stub.projectRoots = [project]
    let handler = makeHandler(stub)

    let response = await send(handler, .foldersList(FoldersListInput(path: "\(home)/code")))

    let payload = try decode(FoldersListCommandPayload.self, response)
    #expect(payload.path == "\(home)/code")
    #expect(payload.parentPath == home)
    #expect(payload.home == home)
    #expect(payload.entries.map(\.name) == ["app"])
    #expect(payload.entries.first?.alreadyAdded == true)
  }

  @Test func foldersListWithoutAPathListsTheHomeFolder() async throws {
    let handler = makeHandler(AppStub())

    let response = await send(handler, .foldersList(FoldersListInput()))

    let payload = try decode(FoldersListCommandPayload.self, response)
    #expect(payload.path == home)
    #expect(payload.entries.first { $0.name == "Documents" }?.needsMac == true)
  }

  @Test func suggestListsRepositoriesNextToTheProjects() async throws {
    try fileManager.createDirectory(atPath: "\(home)/code/lib/.git", withIntermediateDirectories: true)
    let stub = AppStub()
    stub.projectRoots = [project]
    let handler = makeHandler(stub)

    let response = await send(handler, .projectsSuggest(ProjectsSuggestInput()))

    let payload = try decode(ProjectsSuggestCommandPayload.self, response)
    #expect(payload.suggestions.map(\.path) == ["\(home)/code/lib"])
    #expect(payload.suggestions.first?.modifiedAt != nil)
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
