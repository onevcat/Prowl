import ConcurrencyExtras
import Foundation
import ProwlCLIShared

/// `projects suggest`, `projects resolve`, `projects add` and `folders list` (docs-ai 099 B2).
///
/// Each command reads folders through `LocalFolderBrowser`, which does not read inside a
/// location that macOS protects. `projects add` adds in the background: the selection, the
/// focus and the front window stay as they are.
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
    var pollInterval: Duration = .milliseconds(50)
    /// How long a folder command may read the disk or ask Git.
    var folderTimeout: Duration = .seconds(10)
    /// How long `projects add` waits for the add and its load.
    var addTimeout: Duration = .seconds(30)
    /// How long `projects add` waits for the outcome of the save, which ends soon unless the
    /// app does not run its effects any more.
    var outcomeTimeout: Duration = .seconds(300)
  }

  /// Reads of the disk that run at the same time, also the ones past their deadline (for
  /// example on a volume that does not answer).
  nonisolated static let maximumReads = 4

  private let environment: Environment
  private let reads = LockIsolated(0)

  init(environment: Environment) {
    self.environment = environment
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
    let suggestions = try await withBrowser { $0.suggestions() }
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
    let (browser, result) = try await withBrowser { browser in
      let path = requestedPath ?? browser.home
      do throws(LocalFolderBrowser.ListError) {
        return (
          browser, Result<LocalFolderBrowser.Listing, LocalFolderBrowser.ListError>.success(try browser.list(path))
        )
      } catch {
        return (browser, .failure(error))
      }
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
    let (browser, resolution, unreadableGitMetadata) = try await withBrowser { browser in
      let resolution = browser.resolve(path)
      guard case .folder(let folder) = resolution else { return (browser, resolution, String?.none) }
      return (browser, resolution, browser.unreadableGitMetadata(for: folder))
    }
    guard case .folder(let folder) = resolution else {
      throw Failure(resolution: resolution, requestedPath: path)
    }
    let entry: PersistedRepositoryEntry
    let alreadyAdded: Bool
    if browser.isInProtectedLocation(folder) {
      // `git` and the app's check of a plain folder read the folders above, which macOS
      // protects here. Only the root of a project that the Mac has resolves without them.
      guard let root = browser.registeredRoot(folder),
        let kind = await MainActor.run(body: { environment.projectKind(root) })
      else { throw Failure.needsMac(folder) }
      entry = PersistedRepositoryEntry(path: root, kind: kind)
      alreadyAdded = true
    } else {
      // Outside a protected location the folders above are not protected either. `git` can
      // still read a Git folder elsewhere (a linked worktree, a submodule): that one must be
      // readable too. Then the app's own resolution reads nothing that it must not, and the
      // add and each later load agree on the root (`wt root` gives the main root for a linked
      // worktree).
      if let unreadableGitMetadata { throw Failure.needsMac(unreadableGitMetadata) }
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
      if !browser.canRead(resolvedRoot) { throw Failure.needsMac(resolved.path) }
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
    let deadline = ContinuousClock().now.advanced(by: environment.addTimeout)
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
    guard ContinuousClock().now < deadline else { throw Failure.failed("Timed out while waiting for the add.") }
    let requestID = UUID()
    // The add saves this entry as it is: the root that was compared is the root that is saved.
    await MainActor.run { environment.startBackgroundAdd(requestID, entry) }
    // The app keeps an outcome only while somebody waits for it, so each way out ends the wait.
    defer {
      Task { @MainActor [environment] in environment.consumeBackgroundAddOutcomes(requestID) }
    }
    // The add saves one entry through the lane: it ends soon, also when the caller left. So
    // the command waits for its outcome past the deadline and past a cancellation, and
    // always knows whether the list of the Mac changed (the Mirror Host shows each change).
    let outcomes = try await poll(
      until: ContinuousClock().now.advanced(by: environment.outcomeTimeout), what: "the add",
      stopsOnCancellation: false
    ) {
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

  /// Runs `body` with a browser that knows the projects of the Mac, within the folder
  /// deadline. It waits for the project list to load after launch: before that, a folder
  /// inside a project would count as protected.
  private func withBrowser<Value: Sendable>(
    _ body: @escaping @Sendable (LocalFolderBrowser) -> Value
  ) async throws -> Value {
    let deadline = ContinuousClock().now.advanced(by: environment.folderTimeout)
    try await waitUntilReady(deadline: deadline)
    let roots = await MainActor.run { environment.projectRoots() }
    let home = environment.home
    let fileSystem = environment.fileSystem
    return try await withDeadline {
      await Self.offConcurrencyPool {
        body(LocalFolderBrowser(home: home, projectRoots: roots, fileSystem: fileSystem))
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
    stopsOnCancellation: Bool = true,
    _ read: @MainActor () -> Value?
  ) async throws -> Value {
    let clock = ContinuousClock()
    while true {
      if stopsOnCancellation { try Task.checkCancellation() }
      if let value = await MainActor.run(body: read) { return value }
      guard clock.now < deadline else { throw Failure.failed("Timed out while waiting for \(what).") }
      if Task.isCancelled {
        // A cancelled task does not sleep: wait in a task that is not cancelled.
        let sleep = environment.sleep
        let interval = environment.pollInterval
        await Task.detached { await sleep(interval) }.value
      } else {
        await environment.sleep(environment.pollInterval)
      }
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
      throw Failure.failed("Earlier folder reads on the Mac have not ended. Try again later.")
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
        continuation.resume(throwing: Failure.failed("Timed out while reading folders on the Mac."))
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
    case needsMac(String)
    case targetChanged(ProjectsTargetChangedDetails)
    case addedButNotLoaded(ProjectsAddedDetails, String)
    case failed(String)

    init(resolution: LocalFolderBrowser.Resolution, requestedPath: String) {
      switch resolution {
      case .needsMac(let path): self = .needsMac(path)
      case .notFound(let path): self = .notFound(path)
      case .notDirectory(let path): self = .notDirectory(path)
      case .invalid: self = .invalidArgument("The path must be absolute: \(requestedPath)")
      case .folder: self = .failed("The folder resolved without a failure.")
      }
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
      case .needsMac(let path):
        CommandError(
          code: CLIErrorCode.folderNeedsMac,
          message: "\(path) is in a location that macOS protects. Add the folder in Prowl on the Mac once.",
          details: try? RawJSON(encoding: ProjectsFolderNeedsMacDetails(path: path))
        )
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
