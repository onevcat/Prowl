import ConcurrencyExtras
import Foundation
import ProwlCLIShared

/// `projects suggest`, `projects resolve`, `projects add` and `folders list` (docs-ai 099 B2).
///
/// Each command reads folders through `LocalFolderBrowser`. A folder in a location that macOS
/// protects is tried only when the caller names it: the read works, macOS denies it, or it
/// does not return within the deadline while macOS asks on the Mac. The last two answer
/// `FOLDER_NEEDS_MAC` with the reason. `projects add` adds in the background: the selection,
/// the focus and the front window stay as they are.
final class ProjectsCommandHandler: CommandHandler {
  struct Environment {
    /// The home folder of the Mac.
    var home: String = NSHomeDirectory()
    var fileSystem: LocalFileSystem = .live
    /// The roots of the local projects that the Mac has.
    var projectRoots: @MainActor () -> [String]
    /// The kind of the loaded project with this root.
    var projectKind: @MainActor (String) -> Repository.Kind? = { _ in nil }
    /// True once the saved project list has loaded after launch.
    var isReady: @MainActor () -> Bool
    /// The entry that an add of the folder would save (`RepositoriesFeature.resolveRepositoryAdd`).
    var resolveAdd: @Sendable (URL) async -> RepositoryAddResolution
    /// Saves the checked entry in the background (`addRepositoryEntriesInBackground`).
    var startBackgroundAdd: @MainActor (UUID, PersistedRepositoryEntry) -> Void
    var backgroundAddOutcomes: @MainActor (UUID) -> [RepositoryAddOutcome]?
    /// Takes the outcome, or tells the app that nobody waits for it any more.
    var consumeBackgroundAddOutcomes: @MainActor (UUID) -> Void
    /// The worktree for a new session in the loaded project with this root; nil while the
    /// project has not loaded.
    var worktreeID: @MainActor (String) -> String?
    /// The load failure of the project with this root, when its load failed.
    var loadFailure: @MainActor (String) -> String?
    var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// The time that the deadlines of `projects add` and of the folder commands compare to.
    var now: @Sendable () -> ContinuousClock.Instant = { .now }
    var pollInterval: Duration = .milliseconds(50)
    /// How long a folder command may read the disk or ask Git.
    var folderTimeout: Duration = .seconds(10)
    /// How long `projects add` waits for the add and its load.
    var addTimeout: Duration = .seconds(30)
    /// How long the open of a protected folder may take before it counts as waiting for the
    /// person at the Mac (`LocalFolderAttempts`).
    var promptDelay: Duration = .seconds(1)
  }

  /// Reads of the disk that run at the same time, also the ones past their deadline (for
  /// example on a volume that does not answer).
  nonisolated static let maximumReads = 4

  private let environment: Environment
  private let reads = LockIsolated(0)
  private let attempts: LocalFolderAttempts

  init(environment: Environment) {
    self.environment = environment
    attempts = LocalFolderAttempts(promptDelay: environment.promptDelay)
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    let command = envelope.command.name
    do {
      switch envelope.command {
      case .projectsSuggest:
        return try success(command: command, await suggest())
      case .foldersList(let input):
        return try success(command: command, await listFolders(input))
      case .projectsResolve(let input):
        return try success(command: command, await resolve(path: input.path).project)
      case .projectsAdd(let input):
        return try success(command: command, await add(input))
      default:
        throw Failure.failed("This is not a projects or folders command.")
      }
    } catch let failure as Failure {
      return response(command: command, failure)
    } catch is CancellationError {
      return response(command: command, .failed("The command was cancelled."))
    } catch {
      return response(command: command, .failed("The command failed: \(error.localizedDescription)"))
    }
  }

  // MARK: - Commands

  private func suggest() async throws -> ProjectsSuggestCommandPayload {
    // No attempt: the suggestions open no protected folder.
    let suggestions = try await withBrowser(attempt: nil) { $0.suggestions() }
    let formatter = ISO8601DateFormatter()
    let items = suggestions.map {
      ProjectsSuggestion(
        path: $0.path, name: $0.name, parentPath: $0.parentPath,
        modifiedAt: $0.modifiedAt.map { formatter.string(from: $0) })
    }
    return ProjectsSuggestCommandPayload(count: items.count, suggestions: items)
  }

  private func listFolders(_ input: FoldersListInput) async throws -> FoldersListCommandPayload {
    let requestedPath = input.path
    let attempt = makeAttempt()
    let browser: LocalFolderBrowser
    let result: Result<LocalFolderBrowser.Listing, LocalFolderBrowser.ListError>
    do {
      (browser, result) = try await withBrowser(attempt: attempt) { browser in
        let path = requestedPath ?? browser.home
        do throws(LocalFolderBrowser.ListError) {
          return (browser, .success(try browser.list(path)))
        } catch {
          return (browser, .failure(error))
        }
      }
    } catch Failure.readTimedOut {
      throw Failure(timedOutAfter: attempt)
    }
    let listing: LocalFolderBrowser.Listing
    switch result {
    case .success(let value):
      listing = value
    case .failure(.resolution(let resolution)):
      throw Failure(resolution: resolution, requestedPath: requestedPath ?? browser.home)
    case .failure(.unreadable(let folder)):
      throw Failure.failed("The folder cannot be read: \(folder)")
    }
    let added = Set(browser.projectRoots)
    let parent = listing.path == "/" ? nil : (listing.path as NSString).deletingLastPathComponent
    return FoldersListCommandPayload(
      path: listing.path,
      home: browser.home,
      parentPath: parent,
      entries: listing.entries.map { entry in
        FoldersListEntry(
          name: entry.name,
          path: entry.path,
          isRepository: entry.isRepository,
          isAccessible: entry.isAccessible,
          isHidden: entry.isHidden,
          alreadyAdded: entry.resolvedPath.map(added.contains) ?? false,
          needsMac: entry.needsMac
        )
      },
      omittedCount: listing.omittedCount
    )
  }

  /// The project that `path` makes, with the entry that an add saves. The folder policy
  /// holds for the folder and for its repository root.
  private func resolve(path: String) async throws -> ResolvedProject {
    guard path.hasPrefix("/") else { throw Failure.invalidArgument("The path must be absolute: \(path)") }
    let attempt = makeAttempt()
    do {
      return try await resolve(path: path, attempt: attempt)
    } catch Failure.readTimedOut {
      throw Failure(timedOutAfter: attempt)
    }
  }

  private func resolve(path: String, attempt: LocalFolderAttempt) async throws -> ResolvedProject {
    let (browser, resolution, unreadableGitMetadata) = try await withBrowser(attempt: attempt) { browser in
      let resolution = browser.resolve(path, attempting: true)
      guard case .folder(let folder) = resolution else { return (browser, resolution, String?.none) }
      return (browser, resolution, browser.unreadableGitMetadata(for: folder))
    }
    guard case .folder(let folder) = resolution else {
      throw Failure(resolution: resolution, requestedPath: path)
    }
    let entry: PersistedRepositoryEntry
    let alreadyAdded: Bool
    if browser.isInProtectedLocation(folder), let root = browser.registeredRoot(folder),
      let kind = await MainActor.run(body: { environment.projectKind(root) })
    {
      // The root of a project that the Mac has, in a protected location: the app state has
      // its kind, and Git is not asked.
      entry = PersistedRepositoryEntry(path: root, kind: kind)
      alreadyAdded = true
    } else {
      // The browser can read the folder: it is not protected, or macOS allowed it. `git` can
      // still read a Git folder elsewhere (a linked worktree, a submodule): that one must be
      // readable too, and it is not tried, as the caller did not name it. Then the app's own
      // resolution reads nothing that it must not, and the add and each later load agree on
      // the root (`wt root` gives the main root for a linked worktree).
      if let unreadableGitMetadata { throw Failure.needsMac(unreadableGitMetadata, .notTried) }
      let resolveAdd = environment.resolveAdd
      let addResolution = try await withDeadline {
        await resolveAdd(URL(fileURLWithPath: folder, isDirectory: true))
      }
      // The entry as the saved list stores it, so the root that the caller confirms is the
      // root that the add saves and the app shows.
      guard let resolved = addResolution.entry.flatMap({ RepositoryEntryNormalizer.normalize([$0]).first }) else {
        throw Failure.failed(
          RepositoryAddOutcome(requestedPath: path, status: addResolution.failure ?? .invalid).failureMessage
            ?? "The folder cannot be added.")
      }
      // The stored form can differ from the resolved form (`/var` for `/private/var`).
      let fileSystem = browser.fileSystem
      let storedPath = resolved.path
      let resolvedRoot = try await withDeadline {
        await Self.offConcurrencyPool { fileSystem.realPath(storedPath) ?? storedPath }
      }
      if !browser.canRead(resolvedRoot) { throw Failure.needsMac(resolved.path, .notTried) }
      entry = resolved
      let savedRoots = await MainActor.run { environment.projectRoots() }
      alreadyAdded = browser.registeredRoot(resolvedRoot) != nil || savedRoots.contains(resolved.path)
    }
    let project = ProjectsCommandProject(
      requestedPath: path,
      root: entry.path,
      name: Repository.name(for: URL(fileURLWithPath: entry.path, isDirectory: true)),
      kind: entry.kind.rawValue,
      alreadyAdded: alreadyAdded
    )
    return ResolvedProject(project: project, entry: entry)
  }

  private struct ResolvedProject {
    let project: ProjectsCommandProject
    let entry: PersistedRepositoryEntry
  }

  private func add(_ input: ProjectsAddInput) async throws -> ProjectsCommandProject {
    let deadline = environment.now().advanced(by: environment.addTimeout)
    try await waitUntilReady(deadline: deadline)
    let resolved = try await resolve(path: input.path)
    let project = resolved.project
    let entry = resolved.entry
    // A root is the folder that `git` names, so it compares as it is. On a volume that
    // tells case apart, two roots that differ only in case are two folders.
    if let expectedRoot = input.expectedRoot, expectedRoot != project.root {
      throw Failure.targetChanged(ProjectsTargetChangedDetails(expectedRoot: expectedRoot, root: project.root))
    }
    // A project that the Mac has and shows needs no add, and no load of every project.
    if project.alreadyAdded,
      let worktreeID = await MainActor.run(body: { environment.worktreeID(project.root) })
    {
      return ProjectsCommandProject(
        requestedPath: input.path, root: project.root, name: project.name, kind: project.kind,
        alreadyAdded: true, worktreeID: worktreeID)
    }
    // The caller can have given up while the folder resolved: then nothing starts.
    try Task.checkCancellation()
    guard environment.now() < deadline else { throw Failure.failed("Timed out while waiting for the add.") }
    let requestID = UUID()
    // A remote caller learns of the save when it ends, also after this command answered.
    if let receiver = RemoteChangeReceiver.current {
      let name = project.name
      BackgroundRepositoryAddEvents.listen(to: requestID) { outcomes in
        if outcomes.contains(where: { if case .added = $0.status { true } else { false } }) {
          receiver(.projectAdded(name: name))
        }
      }
    }
    // The add saves this entry as it is: the root that was compared is the root that is saved.
    await MainActor.run { environment.startBackgroundAdd(requestID, entry) }
    // The app keeps an outcome only while somebody waits for it, so each way out ends the wait.
    defer {
      Task { @MainActor [environment] in environment.consumeBackgroundAddOutcomes(requestID) }
    }
    let outcomes = try await poll(until: deadline, what: "the add") {
      environment.backgroundAddOutcomes(requestID)
    }
    guard let outcome = outcomes.first else { throw Failure.failed("The add returned no result.") }
    let alreadyAdded: Bool
    switch outcome.status {
    case .added: alreadyAdded = false
    case .alreadyAdded: alreadyAdded = true
    case .invalid, .failed: throw Failure.failed(outcome.failureMessage ?? "The folder could not be added.")
    }
    let root = outcome.entry?.path ?? project.root
    let worktreeID: String
    do {
      worktreeID = try await poll(until: deadline, what: "the project to load") { () -> Result<String, Failure>? in
        if let worktreeID = environment.worktreeID(root) { return .success(worktreeID) }
        if let message = environment.loadFailure(root) { return .failure(.failed(message)) }
        return nil
      }.get()
    } catch  where !alreadyAdded {
      // The Mac stored the project; only its load failed, is late, or the caller left. The
      // error says that it was added, so the caller and the Mac know that the list changed.
      let message =
        if case Failure.failed(let message) = error { message } else { "The command was cancelled." }
      throw Failure.addedButNotLoaded(ProjectsAddedDetails(root: root, name: project.name), message)
    }
    return ProjectsCommandProject(
      requestedPath: input.path,
      root: root,
      name: project.name,
      kind: project.kind,
      alreadyAdded: alreadyAdded,
      worktreeID: worktreeID
    )
  }

  // MARK: - Helpers

  /// The attempts of one command. While an open waits for its turn it reads nothing, so it
  /// gives its read place back for that time: requests that wait behind a macOS prompt
  /// leave the places to folders that need no prompt. When the wait ends, the command counts
  /// as a read again, and it may read on only when a place was free: else the reads after
  /// the open (a listing on a slow disk) could pass `maximumReads`. A command that may not
  /// read on ends at once, so its count is exact again when it has answered.
  private func makeAttempt() -> LocalFolderAttempt {
    let reads = reads
    return LocalFolderAttempt(attempts) { waiting in
      reads.withValue { count in
        if waiting {
          count -= 1
          return true
        }
        defer { count += 1 }
        return count < Self.maximumReads
      }
    }
  }

  /// Runs `body` with a browser that knows the projects of the Mac, within the folder
  /// deadline. It waits for the project list to load after launch: before that, a folder
  /// inside a project would count as protected. With an `attempt`, the browser tries a
  /// protected folder that the caller named.
  private func withBrowser<Value: Sendable>(
    attempt: LocalFolderAttempt?,
    _ body: @escaping @Sendable (LocalFolderBrowser) -> Value
  ) async throws -> Value {
    let deadline = environment.now().advanced(by: environment.folderTimeout)
    try await waitUntilReady(deadline: deadline)
    let roots = await MainActor.run { environment.projectRoots() }
    let home = environment.home
    let fileSystem = environment.fileSystem
    return try await withDeadline {
      await Self.offConcurrencyPool {
        body(LocalFolderBrowser(home: home, projectRoots: roots, fileSystem: fileSystem, attempt: attempt))
      }
    }
  }

  /// Runs blocking reads of the disk on a Dispatch thread, so that a volume that does not
  /// answer holds no thread of the Swift concurrency pool.
  private static func offConcurrencyPool<Value: Sendable>(_ body: @escaping @Sendable () -> Value) async -> Value {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(returning: body())
      }
    }
  }

  private func waitUntilReady(deadline: ContinuousClock.Instant) async throws {
    _ = try await poll(until: deadline, what: "the project list to load") {
      environment.isReady() ? true : nil
    }
  }

  private func poll<Value: Sendable>(
    until deadline: ContinuousClock.Instant,
    what: String,
    _ read: @MainActor () -> Value?
  ) async throws -> Value {
    while true {
      try Task.checkCancellation()
      if let value = await MainActor.run(body: read) { return value }
      guard environment.now() < deadline else { throw Failure.failed("Timed out while waiting for \(what).") }
      await environment.sleep(environment.pollInterval)
    }
  }

  /// Runs a read of the disk, or a question to Git, away from the main actor. The command
  /// answers at `folderTimeout` also when the read does not end; the read keeps running. Each
  /// read holds one of `maximumReads` places until it ends, so reads that do not end cannot
  /// pile up: when no place is free, the command fails at once and starts no read.
  private func withDeadline<Value: Sendable>(_ body: @escaping @Sendable () async -> Value) async throws -> Value {
    let reads = reads
    let reserved = reads.withValue { count -> Bool in
      guard count < Self.maximumReads else { return false }
      count += 1
      return true
    }
    guard reserved else {
      throw Failure.failed(Failure.busyMessage)
    }
    let timeout = environment.folderTimeout
    return try await withCheckedThrowingContinuation { continuation in
      let finished = LockIsolated(false)
      let finish: @Sendable () -> Bool = {
        finished.withValue { finished in
          defer { finished = true }
          return !finished
        }
      }
      let timer = Task {
        try? await Task.sleep(for: timeout)
        guard !Task.isCancelled, finish() else { return }
        continuation.resume(throwing: Failure.readTimedOut)
      }
      Task.detached {
        let value = await body()
        reads.withValue { $0 -= 1 }
        timer.cancel()
        if finish() { continuation.resume(returning: value) }
      }
    }
  }

  private enum Failure: Error {
    case invalidArgument(String)
    case notFound(String)
    case notDirectory(String)
    case needsMac(String, ProjectsFolderNeedsMacDetails.Reason)
    /// A read of the disk, or a question to Git, passed the folder deadline.
    case readTimedOut
    case targetChanged(ProjectsTargetChangedDetails)
    static let busyMessage = "Earlier folder reads on the Mac have not ended. Try again later."
    case addedButNotLoaded(ProjectsAddedDetails, String)
    case failed(String)

    init(resolution: LocalFolderBrowser.Resolution, requestedPath: String) {
      switch resolution {
      case .needsMac(let path): self = .needsMac(path, .notTried)
      case .denied(let path): self = .needsMac(path, .denied)
      case .noAnswer(let path): self = .needsMac(path, .noAnswer)
      case .unreadable(let path): self = .failed("The folder cannot be read: \(path)")
      case .busy: self = .failed(Self.busyMessage)
      case .notFound(let path): self = .notFound(path)
      case .notDirectory(let path): self = .notDirectory(path)
      case .invalid: self = .invalidArgument("The path must be absolute: \(requestedPath)")
      case .folder: self = .failed("The folder resolved without a failure.")
      }
    }

    /// The deadline passed. When the open of a protected folder has not returned, it most
    /// likely waits for the person to answer macOS on the Mac. A read that is slow after its
    /// folder opened is a plain timeout: macOS had allowed that folder.
    init(timedOutAfter attempt: LocalFolderAttempt) {
      self = attempt.waitingPath.map { .needsMac($0, .noAnswer) } ?? .readTimedOut
    }
  }

  private static func needsMacMessage(path: String, reason: ProjectsFolderNeedsMacDetails.Reason) -> String {
    switch reason {
    case .denied:
      """
      macOS does not let Prowl read \(path). Allow Prowl in System Settings > Privacy & Security on \
      the Mac (Files and Folders, or Full Disk Access for a folder of another app).
      """
    case .noAnswer:
      """
      The Mac did not answer for \(path) in time. macOS is probably asking on the Mac whether Prowl \
      may read the folder, or another folder before it: answer there, then try again.
      """
    case .notTried:
      "\(path) is in a location that macOS protects. Add the folder in Prowl on the Mac once."
    }
  }

  private func success(command: String, _ payload: some Encodable) throws -> CommandResponse {
    CommandResponse(
      ok: true,
      command: command,
      schemaVersion: "prowl.cli.\(command).v1",
      data: try RawJSON(encoding: payload)
    )
  }

  private func response(command: String, _ failure: Failure) -> CommandResponse {
    let error: CommandError =
      switch failure {
      case .invalidArgument(let message):
        CommandError(code: CLIErrorCode.invalidArgument, message: message)
      case .notFound(let path):
        CommandError(code: CLIErrorCode.pathNotFound, message: "No folder at \(path).")
      case .notDirectory(let path):
        CommandError(code: CLIErrorCode.pathNotDirectory, message: "\(path) is not a folder.")
      case .needsMac(let path, let reason):
        CommandError(
          code: CLIErrorCode.folderNeedsMac,
          message: Self.needsMacMessage(path: path, reason: reason),
          details: try? RawJSON(encoding: ProjectsFolderNeedsMacDetails(path: path, reason: reason))
        )
      case .readTimedOut:
        CommandError(code: CLIErrorCode.projectsFailed, message: "Timed out while reading folders on the Mac.")
      case .targetChanged(let details):
        CommandError(
          code: CLIErrorCode.projectTargetChanged,
          message: "The folder now makes the project \(details.root), not \(details.expectedRoot). Check it again.",
          details: try? RawJSON(encoding: details)
        )
      case .addedButNotLoaded(let details, let message):
        CommandError(
          code: CLIErrorCode.projectsFailed,
          message: "The project \(details.name) was added on the Mac, but it did not load: \(message)",
          details: try? RawJSON(encoding: details)
        )
      case .failed(let message):
        CommandError(code: CLIErrorCode.projectsFailed, message: message)
      }
    return CommandResponse(ok: false, command: command, schemaVersion: "prowl.cli.\(command).v1", error: error)
  }
}
