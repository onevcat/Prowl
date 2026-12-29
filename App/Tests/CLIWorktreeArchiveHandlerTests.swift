import ConcurrencyExtras
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// `worktree archive` (docs-ai 013.003): the resolution of the worktree, the refusals, the
/// protection of terminal work, the error codes, and the waits before the answer. Time is
/// the injected clock: each poll moves it.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CLIWorktreeArchiveHandlerTests {
  typealias Reference = WorktreeCommandHandler.RepositoryReference
  typealias WorktreeReference = WorktreeCommandHandler.WorktreeReference

  private static let root = "/Users/me/Projects/app/"
  private static let topicID = "/Users/me/Projects/app-worktrees/topic/"
  private static let app = Reference(
    id: root, name: "app", path: root, host: nil, supportsWorktrees: true,
    worktrees: [
      WorktreeReference(id: root, name: "main", path: root),
      WorktreeReference(id: topicID, name: "topic", path: topicID),
    ])
  private static let pane = WorktreeProtectedPane(
    id: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764", tabID: "2FC00CF0-3974-4E1B-BEF8-7A08A8E3B7C0",
    reasons: [.longRunningCommand])

  /// One archive that the handler started.
  struct Start {
    let id: UUID
    let worktreeID: Worktree.ID
    let repositoryID: Repository.ID
  }

  /// The app side of the handler, in memory.
  @MainActor
  final class AppStub {
    var isReady = true
    var repositories = [CLIWorktreeArchiveHandlerTests.app]
    var readiness: [Worktree.ID: WorktreeArchiveReadiness] = [:]
    var protectedPanes: [Worktree.ID: [WorktreeProtectedPane]] = [:]
    var unseenResultPaneIDs: [Worktree.ID: [String]] = [:]
    var started: [Start] = []
    var outcomes: [UUID: WorktreeArchiveOutcome] = [:]
    var consumed: [UUID] = []
    var terminalStates: Set<Worktree.ID> = []
    /// The worktrees in the saved archived list. Nil: each archive is saved at once.
    var savedArchives: Set<Worktree.ID>?
    /// The calls of the handler, in order, with the number of polls at each call.
    var calls: [(name: String, polls: Int)] = []
    var polls = 0
    /// What the archive does when it starts: by default it ends at once, the list is saved,
    /// and the terminals are closed.
    var onStart: (AppStub, UUID) -> Void = { stub, id in
      stub.outcomes[id] = .archived(.init())
    }
    var onPoll: (AppStub) -> Void = { _ in }
  }

  private func makeHandler(_ stub: AppStub, pollInterval: Duration = .milliseconds(50)) -> WorktreeCommandHandler {
    let clock = LockIsolated(ContinuousClock.now)
    var environment = WorktreeCommandHandler.Environment(
      isReady: { stub.isReady },
      repositories: { stub.repositories },
      fetchesBeforeCreation: { false },
      startCreation: { _, _ in Issue.record("An archive must not start a creation") },
      outcome: { _ in nil },
      consumeOutcome: { _ in },
      hasTab: { _ in false },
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
    environment.archiveReadiness = { worktreeID, _ in
      stub.calls.append(("readiness", stub.polls))
      return stub.readiness[worktreeID] ?? .ready
    }
    environment.archiveTerminalWork = { worktreeID in
      stub.calls.append(("protected", stub.polls))
      return .init(
        protectedPanes: stub.protectedPanes[worktreeID] ?? [],
        unseenResultPaneIDs: stub.unseenResultPaneIDs[worktreeID] ?? [])
    }
    environment.startArchive = { id, worktreeID, repositoryID in
      stub.calls.append(("start", stub.polls))
      stub.started.append(Start(id: id, worktreeID: worktreeID, repositoryID: repositoryID))
      stub.onStart(stub, id)
    }
    environment.archiveOutcome = { stub.outcomes[$0] }
    environment.consumeArchiveOutcome = { stub.consumed.append($0) }
    environment.hasTerminalState = { stub.terminalStates.contains($0) }
    environment.isArchiveSaved = { stub.savedArchives?.contains($0) ?? true }
    return WorktreeCommandHandler(environment: environment)
  }

  private func send(
    _ handler: WorktreeCommandHandler, _ input: WorktreeArchiveInput = WorktreeArchiveInput(worktree: "topic")
  ) async -> CommandResponse {
    await handler.handle(envelope: CommandEnvelope(output: .json, command: .worktreeArchive(input)))
  }

  private func payload(_ response: CommandResponse) throws -> WorktreeArchiveCommandPayload {
    #expect(response.ok, "\(String(describing: response.error))")
    return try JSONDecoder().decode(WorktreeArchiveCommandPayload.self, from: try #require(response.data).bytes)
  }

  // MARK: - Success

  @Test func archiveStartsABackgroundArchiveAndReturnsTheWorktree() async throws {
    let stub = AppStub()

    let response = await send(makeHandler(stub))

    #expect(response.command == "worktree.archive")
    #expect(response.schemaVersion == "prowl.cli.worktree.archive.v1")
    #expect(
      try payload(response)
        == WorktreeArchiveCommandPayload(
          worktree: ListCommandWorktree(
            id: Self.topicID, name: "topic", path: Self.topicID, rootPath: Self.root, kind: .git)))
    #expect(stub.started.map(\.worktreeID) == [Self.topicID])
    #expect(stub.started.map(\.repositoryID) == [Self.root])
    // The outcome does not stay in the app state.
    #expect(stub.consumed == stub.started.map(\.id))
  }

  /// The check of the terminals and the start of the archive are one step on the main
  /// actor: nothing can start terminal work between them.
  @Test func theCheckAndTheStartHaveNoSuspensionBetweenThem() async throws {
    let stub = AppStub()
    stub.isReady = false
    stub.onPoll = { stub in
      if stub.polls == 2 { stub.isReady = true }
    }

    _ = try payload(await send(makeHandler(stub)))

    #expect(stub.calls.map(\.name) == ["readiness", "protected", "start"])
    #expect(Set(stub.calls.map(\.polls)) == [2])
  }

  @Test func anArchivedWorktreeIsASuccessWithAWarning() async throws {
    let stub = AppStub()
    stub.readiness[Self.topicID] = .alreadyArchived

    let payload = try payload(await send(makeHandler(stub)))

    #expect(payload.worktree.id == Self.topicID)
    #expect(payload.warnings?.map(\.code) == [.alreadyArchived])
    // Nothing starts, so a retry after a disconnect runs no script.
    #expect(stub.started.isEmpty)
    #expect(stub.calls.map(\.name) == ["readiness"])
  }

  /// The archive of another caller, or of the app, can be in flight: its list is not saved
  /// yet, or its terminals are not closed yet. A success says both, also for this caller.
  @Test func anArchivedWorktreeWaitsForTheSavedListAndTheTerminals() async throws {
    let stub = AppStub()
    stub.readiness[Self.topicID] = .alreadyArchived
    stub.savedArchives = []
    stub.terminalStates = [Self.topicID]
    stub.onPoll = { stub in
      if stub.polls == 3 { stub.savedArchives = [Self.topicID] }
      if stub.polls == 6 { stub.terminalStates = [] }
    }

    let payload = try payload(await send(makeHandler(stub)))

    #expect(payload.warnings?.map(\.code) == [.alreadyArchived])
    #expect(stub.polls == 6)
    #expect(stub.started.isEmpty)
    #expect(stub.consumed.isEmpty)
  }

  @Test(arguments: [true, false])
  func anArchivedWorktreeThatDoesNotSettleIsAnErrorThatSaysArchived(isSaved: Bool) async throws {
    let stub = AppStub()
    stub.readiness[Self.topicID] = .alreadyArchived
    stub.savedArchives = isSaved ? [Self.topicID] : []
    stub.terminalStates = isSaved ? [Self.topicID] : []

    let response = await send(makeHandler(stub))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.worktreeArchiveFailed)
    #expect(
      error.message
        == (isSaved
          ? "Prowl archived the worktree topic, but its terminals did not close in time."
          : "Prowl archived the worktree topic, but the archived list was not saved in time."))
    #expect(
      try #require(error.details).decode(as: WorktreeArchivedDetails.self)
        == WorktreeArchivedDetails(id: Self.topicID, path: Self.topicID, name: "topic"))
    // 10 seconds of the injected clock.
    #expect(stub.polls == 200)
    #expect(stub.started.isEmpty)
  }

  /// The worktree was archived between the check and the reducer (another request ended).
  @Test func anOutcomeThatSaysAlreadyArchivedIsTheSameWarning() async throws {
    let stub = AppStub()
    stub.onStart = { stub, id in stub.outcomes[id] = .archived(.init(alreadyArchived: true)) }

    #expect(try payload(await send(makeHandler(stub))).warnings?.map(\.code) == [.alreadyArchived])
  }

  @Test func aSkippedArchiveScriptIsAWarning() async throws {
    let host = ListCommandHost(profileID: "5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42", label: "mini")
    let rootID = RemoteRepositoryFixtures.location("/srv/app").id
    let topicID = RemoteRepositoryFixtures.location("/srv/app-worktrees/topic").id
    let stub = AppStub()
    stub.repositories = [
      Reference(
        id: rootID, name: "app", path: "/srv/app", host: host, supportsWorktrees: true,
        worktrees: [
          WorktreeReference(id: rootID, name: "main", path: "/srv/app"),
          WorktreeReference(id: topicID, name: "topic", path: "/srv/app-worktrees/topic"),
        ])
    ]
    stub.onStart = { stub, id in
      stub.outcomes[id] = .archived(.init(skippedArchiveScript: true))
    }

    let payload = try payload(
      await send(makeHandler(stub), WorktreeArchiveInput(worktree: "mini:/srv/app-worktrees/topic")))

    #expect(
      payload.worktree
        == ListCommandWorktree(
          id: topicID, name: "topic", path: "/srv/app-worktrees/topic", rootPath: "/srv/app", kind: .git, host: host))
    #expect(payload.warnings?.map(\.code) == [.archiveScriptSkipped])
  }

  // MARK: - Protected terminal work

  @Test func protectedTerminalWorkRefusesTheArchive() async throws {
    let stub = AppStub()
    let agent = WorktreeProtectedPane(id: "pane-2", tabID: "tab-2", reasons: [.agentActive, .recentInput])
    stub.protectedPanes[Self.topicID] = [Self.pane, agent]

    let response = await send(makeHandler(stub))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.worktreeProtected)
    #expect(
      error.message == """
        The archive would close 2 panes with terminal work that Prowl protects. Nothing changed. \
        Use --force to archive.
        """)
    #expect(
      try #require(error.details).decode(as: WorktreeProtectedDetails.self)
        == WorktreeProtectedDetails(panes: [Self.pane, agent]))
    // No archive, so no script and no closed terminal.
    #expect(stub.started.isEmpty)
    #expect(stub.consumed.isEmpty)
  }

  @Test func forceSkipsTheProtectionAndNothingElse() async throws {
    let stub = AppStub()
    stub.protectedPanes[Self.topicID] = [Self.pane]
    let handler = makeHandler(stub)

    _ = try payload(await send(handler, WorktreeArchiveInput(worktree: "topic", force: true)))
    #expect(stub.started.count == 1)
    // The check still runs, for the warnings, but it refuses nothing.
    #expect(stub.calls.map(\.name) == ["readiness", "protected", "start"])

    // `--force` does not skip a refusal.
    stub.readiness[Self.root] = .refused(.mainWorktree)
    let main = await send(handler, WorktreeArchiveInput(worktree: "main", force: true))
    #expect(main.error?.code == CLIErrorCode.worktreeIsMain)
    #expect(stub.started.count == 1)
  }

  /// An agent that is done, with a result that nobody viewed in Prowl, does not stop the
  /// archive. The success names its panes in an `unseen_result` warning.
  @Test func anUnseenResultArchivesWithAWarning() async throws {
    let stub = AppStub()
    stub.unseenResultPaneIDs[Self.topicID] = ["pane-1", "pane-2"]

    let payload = try payload(await send(makeHandler(stub)))

    #expect(stub.started.count == 1)
    #expect(
      payload.warnings == [
        WorktreeCommandWarning(
          code: .unseenResult,
          message: "The archive closed 2 panes with an agent result that nobody viewed in Prowl: pane-1, pane-2")
      ])
  }

  /// Work that runs or waits still refuses the archive, also next to an unseen result.
  @Test func anUnseenResultDoesNotHideProtectedWork() async throws {
    let stub = AppStub()
    let agent = WorktreeProtectedPane(id: "pane-2", tabID: "tab-2", reasons: [.agentActive])
    stub.protectedPanes[Self.topicID] = [agent]
    stub.unseenResultPaneIDs[Self.topicID] = ["pane-1"]

    let response = await send(makeHandler(stub))

    #expect(response.error?.code == CLIErrorCode.worktreeProtected)
    #expect(
      try #require(response.error?.details).decode(as: WorktreeProtectedDetails.self)
        == WorktreeProtectedDetails(panes: [agent]))
    #expect(stub.started.isEmpty)
  }

  /// A refusal says more than the protection: it does not go away with `--force`.
  @Test func aRefusalComesBeforeTheProtection() async {
    let stub = AppStub()
    stub.protectedPanes[Self.root] = [Self.pane]
    stub.readiness[Self.root] = .refused(.mainWorktree)

    let response = await send(makeHandler(stub), WorktreeArchiveInput(worktree: "main"))

    #expect(response.error?.code == CLIErrorCode.worktreeIsMain)
    #expect(stub.calls.map(\.name) == ["readiness"])
  }

  // MARK: - Refusals and failures

  @Test(arguments: [
    FailureCase(
      .mainWorktree, CLIErrorCode.worktreeIsMain, nil,
      "topic is the main worktree of app. A main worktree cannot be archived."),
    FailureCase(
      .notGitRepository, CLIErrorCode.notGitRepository, nil,
      "app is not a Git repository. A plain folder or a workspace has no worktrees to archive."),
    FailureCase(.archiving, CLIErrorCode.worktreeBusy, .archiving, "An archive of topic runs now."),
    FailureCase(.deleting, CLIErrorCode.worktreeBusy, .deleting, "topic is being deleted."),
    FailureCase(
      .creating, CLIErrorCode.worktreeBusy, .creating, "topic is being created: its creation has not ended yet."),
    FailureCase(
      .repositoryBeingRemoved, CLIErrorCode.worktreeBusy, .repositoryRemoving, "The repository app is being removed."),
    FailureCase(
      .missionInUse(["m2", "m1"]), CLIErrorCode.worktreeBusy, .mission,
      "Open Missions prevent the archive of topic: m2, m1. The list includes child Missions in other worktrees. "
        + "With Missions on, each parent can use prowl mission close <id> in the order shown, or the person can "
        + "choose Close Missions… in the worktree context menu. Even with Missions off, the person can choose "
        + "Close Missions when Prowl blocks a request to archive or delete the worktree. The worktree stays in place."),
    FailureCase(.worktreeNotFound, CLIErrorCode.targetNotFound, nil, "The worktree topic is not in Prowl any more."),
    FailureCase(
      .interrupted, CLIErrorCode.worktreeArchiveFailed, nil,
      "The worktree topic was removed while its archive ran. It is not archived."),
  ])
  func eachFailureHasItsCode(_ failureCase: FailureCase) async throws {
    // Once as a refusal before the start, once as the outcome of the reducer.
    for asOutcome in [false, true] {
      let stub = AppStub()
      if asOutcome {
        stub.onStart = { stub, id in stub.outcomes[id] = .failed(failureCase.failure, outputTail: []) }
      } else {
        stub.readiness[Self.topicID] = .refused(failureCase.failure)
      }

      let response = await send(makeHandler(stub))

      let error = try #require(response.error)
      #expect(error.code == failureCase.code, "asOutcome: \(asOutcome)")
      #expect(error.message == failureCase.message)
      #expect(try error.details?.decode(as: WorktreeBusyDetails.self).reason == failureCase.busy)
      #expect(stub.started.count == (asOutcome ? 1 : 0))
      #expect(stub.consumed == stub.started.map(\.id))
    }
  }

  @Test func aFailedScriptCarriesItsExitCodeAndTheEndOfItsOutput() async throws {
    let stub = AppStub()
    stub.onStart = { stub, id in
      stub.outcomes[id] = .failed(.scriptFailed(exitCode: 7), outputTail: ["cleaning", "make: *** [clean] Error 7"])
    }

    let response = await send(makeHandler(stub))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.archiveScriptFailed)
    #expect(
      error.message
        == "The archive script failed with exit code 7. The worktree is not archived, and its terminals stay.")
    #expect(
      try #require(error.details).decode(as: WorktreeOutputTailDetails.self)
        == WorktreeOutputTailDetails(outputTail: ["cleaning", "make: *** [clean] Error 7"], exitCode: 7))

    // A script that gave no exit code and no output.
    stub.onStart = { stub, id in stub.outcomes[id] = .failed(.scriptFailed(exitCode: nil), outputTail: []) }
    let silent = try #require(await send(makeHandler(stub)).error)
    #expect(silent.code == CLIErrorCode.archiveScriptFailed)
    #expect(silent.message == "The archive script failed. The worktree is not archived, and its terminals stay.")
    #expect(silent.details == nil)
  }

  // MARK: - Waits

  @Test func aProjectListThatDoesNotLoadEndsTheCommandAndStartsNothing() async {
    let stub = AppStub()
    stub.isReady = false

    let response = await send(makeHandler(stub))

    #expect(response.error?.code == CLIErrorCode.worktreeArchiveFailed)
    #expect(response.error?.message == "Timed out while waiting for the project list to load.")
    #expect(stub.started.isEmpty)
    #expect(stub.polls == 600)
  }

  /// An archive script can run for a long time: the archive itself has no deadline.
  @Test func theArchiveItselfHasNoDeadline() async throws {
    let stub = AppStub()
    stub.onStart = { _, _ in }
    stub.onPoll = { stub in
      guard stub.polls == 240, let id = stub.started.first?.id else { return }
      stub.outcomes[id] = .archived(.init())
    }

    _ = try payload(await send(makeHandler(stub, pollInterval: .seconds(60))))

    #expect(stub.polls == 240)
  }

  /// A success says that the archived list is saved and that the terminals are closed.
  @Test func archiveAnswersAfterTheListIsSavedAndTheTerminalsAreClosed() async throws {
    let stub = AppStub()
    stub.terminalStates = [Self.topicID]
    stub.savedArchives = []
    stub.onPoll = { stub in
      if stub.polls == 3 { stub.savedArchives = [Self.topicID] }
      if stub.polls == 6 { stub.terminalStates = [] }
    }

    _ = try payload(await send(makeHandler(stub)))

    #expect(stub.polls == 6)
    #expect(stub.terminalStates.isEmpty)
  }

  @Test(arguments: [true, false])
  func anArchiveThatDoesNotSettleIsAnErrorThatSaysArchived(isSaved: Bool) async throws {
    let stub = AppStub()
    stub.terminalStates = isSaved ? [Self.topicID] : []
    stub.savedArchives = isSaved ? [Self.topicID] : []

    let response = await send(makeHandler(stub))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.worktreeArchiveFailed)
    #expect(
      error.message
        == (isSaved
          ? "Prowl archived the worktree topic, but its terminals did not close in time."
          : "Prowl archived the worktree topic, but the archived list was not saved in time."))
    #expect(
      try #require(error.details).decode(as: WorktreeArchivedDetails.self)
        == WorktreeArchivedDetails(id: Self.topicID, path: Self.topicID, name: "topic"))
    // 10 seconds of the injected clock.
    #expect(stub.polls == 200)
    #expect(stub.consumed == stub.started.map(\.id))
  }

  /// The client disconnected: the handler stops and gives the outcome up. The archive is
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
    #expect(response.error?.code == CLIErrorCode.worktreeArchiveFailed)
    #expect(stub.consumed == stub.started.map(\.id))
  }

  @Test func anEmptyWorktreeIsInvalid() async {
    let stub = AppStub()

    let response = await send(makeHandler(stub), WorktreeArchiveInput(worktree: "  "))

    #expect(response.error?.code == CLIErrorCode.invalidArgument)
    #expect(stub.calls.isEmpty)
  }

  // MARK: - Worktree resolution

  private static let lib = Reference(
    id: "/srv/lib/", name: "lib", path: "/srv/lib/", host: nil, supportsWorktrees: true,
    worktrees: [
      WorktreeReference(id: "/srv/lib/", name: "main", path: "/srv/lib/"),
      WorktreeReference(id: "/srv/lib-worktrees/topic/", name: "topic", path: "/srv/lib-worktrees/topic/"),
      WorktreeReference(id: "/srv/lib-worktrees/only/", name: "only", path: "/srv/lib-worktrees/only/"),
    ])
  private static let notes = Reference(
    id: "/srv/notes/", name: "notes", path: "/srv/notes/", host: nil, supportsWorktrees: false, worktrees: [])
  private static let remoteHost = ListCommandHost(profileID: "5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42", label: "mini")
  private static let remote = Reference(
    id: "ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/lib", name: "lib", path: "/srv/lib", host: remoteHost,
    supportsWorktrees: true,
    worktrees: [
      WorktreeReference(id: "ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/lib", name: "main", path: "/srv/lib"),
      WorktreeReference(
        id: "ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/lib-worktrees/only", name: "only",
        path: "/srv/lib-worktrees/only"),
    ])
  private static let all = [app, lib, notes, remote]

  private func resolve(_ reference: String) -> Result<Worktree.ID, WorktreeCommandHandler.WorktreeResolutionFailure> {
    WorktreeCommandHandler.resolveWorktree(reference, in: Self.all).map(\.worktree.id)
  }

  @Test func aWorktreeResolvesByItsIDItsPathAndItsName() {
    #expect(resolve("/srv/lib-worktrees/topic/") == .success("/srv/lib-worktrees/topic/"))
    // A person types the path without the trailing slash that Prowl stores.
    #expect(resolve("/srv/lib-worktrees/topic") == .success("/srv/lib-worktrees/topic/"))
    #expect(resolve(Self.topicID) == .success(Self.topicID))
    // The repository root is the path of the main worktree.
    #expect(resolve("/srv/lib") == .success("/srv/lib/"))
  }

  /// A bare path is a folder of this Mac. A remote worktree is `alias:/path`, or its id.
  @Test func aBarePathMatchesLocalOnlyAndAliasPathMatchesRemote() {
    #expect(resolve("/srv/lib-worktrees/only") == .success("/srv/lib-worktrees/only/"))
    #expect(
      resolve("mini:/srv/lib-worktrees/only")
        == .success("ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/lib-worktrees/only"))
    #expect(
      resolve("ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/lib-worktrees/only")
        == .success("ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/lib-worktrees/only"))
    #expect(resolve("other:/srv/lib") == .failure(.notFound))
  }

  /// A plain folder resolves, so that the command can say that it has no worktrees.
  @Test func aPlainFolderResolvesToItself() {
    #expect(resolve("/srv/notes") == .success("/srv/notes/"))
    #expect(resolve("notes") == .success("/srv/notes/"))
  }

  /// The name of a worktree is its branch. The name of a Git repository is no worktree.
  @Test func aReferenceThatNamesNoWorktreeIsNotFound() {
    #expect(resolve("app") == .failure(.notFound))
    #expect(resolve("missing") == .failure(.notFound))
    #expect(resolve("/srv/lib-worktrees") == .failure(.notFound))
    #expect(resolve("") == .failure(.notFound))
  }

  /// Unlike `worktree create`, the matches are not merged by repository: a name in two
  /// worktrees is ambiguous, also in a local and in a remote repository.
  @Test func aNameInTwoWorktreesIsNotUnique() {
    func ids(_ reference: String) -> [Worktree.ID]? {
      guard case .failure(.notUnique(let matches)) = WorktreeCommandHandler.resolveWorktree(reference, in: Self.all)
      else { return nil }
      return matches.map(\.worktree.id)
    }

    #expect(ids("topic") == [Self.topicID, "/srv/lib-worktrees/topic/"])
    #expect(
      ids("only") == ["/srv/lib-worktrees/only/", "ssh:5c1f0a8e-7d1b-4c63-9a3e-2f1b6c9d0e42:/srv/lib-worktrees/only"])
    #expect(ids("main")?.count == 3)
  }

  @Test func anAmbiguousNameListsTheIDsOfTheWorktrees() async throws {
    let stub = AppStub()
    stub.repositories = Self.all

    let response = await send(makeHandler(stub), WorktreeArchiveInput(worktree: "topic"))

    let error = try #require(response.error)
    #expect(error.code == CLIErrorCode.targetNotUnique)
    #expect(
      error.message
        == "'topic' matches 2 worktrees. Use one of these ids: \(Self.topicID), /srv/lib-worktrees/topic/")
    #expect(
      try #require(error.details).decode(as: WorktreeCandidatesDetails.self)
        == WorktreeCandidatesDetails(candidates: [
          .init(id: Self.topicID, name: "topic", path: Self.topicID),
          .init(id: "/srv/lib-worktrees/topic/", name: "topic", path: "/srv/lib-worktrees/topic/"),
        ]))
    #expect(stub.calls.isEmpty)

    let missing = await send(makeHandler(stub), WorktreeArchiveInput(worktree: "nope"))
    #expect(missing.error?.code == CLIErrorCode.targetNotFound)
    #expect(missing.error?.message == "No worktree matches 'nope'.")
  }

  nonisolated struct FailureCase: Sendable, CustomTestStringConvertible {
    let failure: WorktreeArchiveFailure
    let code: String
    let busy: WorktreeBusyDetails.Reason?
    let message: String

    init(_ failure: WorktreeArchiveFailure, _ code: String, _ busy: WorktreeBusyDetails.Reason?, _ message: String) {
      self.failure = failure
      self.code = code
      self.busy = busy
      self.message = message
    }

    var testDescription: String { "\(code) for \(failure)" }
  }
}
