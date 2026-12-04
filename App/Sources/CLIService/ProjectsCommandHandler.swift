import Foundation
import ProwlCLIShared

/// `projects suggest`, `projects resolve`, `projects add` and `folders list` (docs-ai 099 B2).
///
/// Each command reads folders through `LocalFolderBrowser`, which does not read inside a
/// location that macOS protects. `projects add` adds in the background
/// (`addRepositoriesInBackground`): the selection, the focus and the front window stay as
/// they are.
final class ProjectsCommandHandler: CommandHandler {
  struct Environment {
    /// The home folder of the Mac.
    var home: String = NSHomeDirectory()
    /// The roots of the local projects that the Mac has.
    var projectRoots: @MainActor () -> [String]
    /// True once the saved project list has loaded after launch.
    var isReady: @MainActor () -> Bool
    /// The entry that an add of the folder would save (`RepositoriesFeature.resolveRepositoryAdd`).
    var resolveAdd: @Sendable (URL) async -> RepositoryAddResolution
    var startBackgroundAdd: @MainActor (UUID, URL) -> Void
    var backgroundAddOutcomes: @MainActor (UUID) -> [RepositoryAddOutcome]?
    var consumeBackgroundAddOutcomes: @MainActor (UUID) -> Void
    /// The worktree for a new session in the loaded project with this root; nil while the
    /// project has not loaded.
    var worktreeID: @MainActor (String) -> String?
    /// The load failure of the project with this root, when its load failed.
    var loadFailure: @MainActor (String) -> String?
    var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    var pollInterval: Duration = .milliseconds(50)
    /// How long a folder command may read the disk.
    var folderTimeout: Duration = .seconds(10)
    /// How long `projects add` waits for the add and its load.
    var addTimeout: Duration = .seconds(30)
  }

  private let environment: Environment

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
        return try success(command: command, await resolve(path: input.path))
      case .projectsAdd(let input):
        return try success(command: command, await add(input))
      default:
        throw Failure.failed("This is not a projects or folders command.")
      }
    } catch let failure as Failure {
      return response(command: command, failure)
    } catch {
      return response(command: command, .failed("The command failed: \(error.localizedDescription)"))
    }
  }

  // MARK: - Commands

  private func suggest() async throws -> ProjectsSuggestCommandPayload {
    let browser = try await makeBrowser()
    let suggestions = try await withFolderTimeout { browser.suggestions() }
    let formatter = ISO8601DateFormatter()
    let items = suggestions.map {
      ProjectsSuggestion(
        path: $0.path, name: $0.name, parentPath: $0.parentPath,
        modifiedAt: $0.modifiedAt.map { formatter.string(from: $0) })
    }
    return ProjectsSuggestCommandPayload(count: items.count, suggestions: items)
  }

  private func listFolders(_ input: FoldersListInput) async throws -> FoldersListCommandPayload {
    let browser = try await makeBrowser()
    let path = input.path ?? browser.home
    let added = Set(browser.projectRoots.map { $0.lowercased() })
    let result = try await withFolderTimeout { () -> Result<LocalFolderBrowser.Listing, LocalFolderBrowser.ListError> in
      do throws(LocalFolderBrowser.ListError) {
        return .success(try browser.list(path))
      } catch {
        return .failure(error)
      }
    }
    let listing: LocalFolderBrowser.Listing
    switch result {
    case .success(let value):
      listing = value
    case .failure(.resolution(let resolution)):
      throw Failure(resolution: resolution, requestedPath: path)
    case .failure(.unreadable(let folder)):
      throw Failure.failed("The folder cannot be read: \(folder)")
    }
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
          alreadyAdded: entry.resolvedPath.map { added.contains($0.lowercased()) } ?? false,
          needsMac: entry.needsMac
        )
      },
      omittedCount: listing.omittedCount
    )
  }

  private func resolve(path: String) async throws -> ProjectsCommandProject {
    let browser = try await makeBrowser()
    let entry = try await resolvedEntry(path: path, browser: browser)
    let root = entry.path
    return ProjectsCommandProject(
      requestedPath: path,
      root: root,
      name: Repository.name(for: URL(fileURLWithPath: root, isDirectory: true)),
      kind: entry.kind.rawValue,
      alreadyAdded: browser.projectRoots.contains { $0.lowercased() == root.lowercased() }
    )
  }

  private func add(_ input: ProjectsAddInput) async throws -> ProjectsCommandProject {
    let deadline = ContinuousClock().now.advanced(by: environment.addTimeout)
    try await waitUntilReady(deadline: deadline)
    let project = try await resolve(path: input.path)
    // The default APFS volume ignores case, so a root that differs only in case is the same.
    if let expectedRoot = input.expectedRoot, expectedRoot.lowercased() != project.root.lowercased() {
      throw Failure.targetChanged(ProjectsTargetChangedDetails(expectedRoot: expectedRoot, root: project.root))
    }
    let requestID = UUID()
    await MainActor.run {
      environment.startBackgroundAdd(requestID, URL(fileURLWithPath: project.root, isDirectory: true))
    }
    // The outcome stays in the app state until it is taken, also when this wait ends early.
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
    let worktreeID = try await poll(until: deadline, what: "the project to load") { () -> Result<String, Failure>? in
      if let worktreeID = environment.worktreeID(root) { return .success(worktreeID) }
      if let message = environment.loadFailure(root) { return .failure(.failed(message)) }
      return nil
    }.get()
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

  /// The browser with the projects of the Mac. It waits for the project list to load after
  /// launch: before that, a folder inside a project would count as protected.
  private func makeBrowser() async throws -> LocalFolderBrowser {
    let deadline = ContinuousClock().now.advanced(by: environment.folderTimeout)
    try await waitUntilReady(deadline: deadline)
    let roots = await MainActor.run { environment.projectRoots() }
    return LocalFolderBrowser(home: environment.home, projectRoots: roots)
  }

  /// The entry that an add of `path` saves, after the folder policy holds for the folder and
  /// for its repository root.
  private func resolvedEntry(path: String, browser: LocalFolderBrowser) async throws -> PersistedRepositoryEntry {
    guard path.hasPrefix("/") else { throw Failure.invalidArgument("The path must be absolute: \(path)") }
    let resolution = try await withFolderTimeout { browser.resolve(path) }
    guard case .folder(let folder) = resolution else {
      throw Failure(resolution: resolution, requestedPath: path)
    }
    let addResolution = await environment.resolveAdd(URL(fileURLWithPath: folder, isDirectory: true))
    guard let entry = addResolution.entry else {
      throw Failure.failed(
        RepositoryAddOutcome(requestedPath: path, status: addResolution.failure ?? .invalid).failureMessage
          ?? "The folder cannot be added.")
    }
    // The repository root can be above the folder; the policy holds for it too.
    if browser.isProtected(entry.path) { throw Failure.needsMac(entry.path) }
    return entry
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
    let clock = ContinuousClock()
    while true {
      if let value = await MainActor.run(body: read) { return value }
      guard clock.now < deadline else { throw Failure.failed("Timed out while waiting for \(what).") }
      await environment.sleep(environment.pollInterval)
    }
  }

  /// Runs a read of the disk away from the main actor, and gives up after `folderTimeout`.
  /// A read that does not end keeps running, but the command answers.
  private func withFolderTimeout<Value: Sendable>(_ body: @escaping @Sendable () -> Value) async throws -> Value {
    let timeout = environment.folderTimeout
    return try await withThrowingTaskGroup(of: Value?.self) { group in
      group.addTask { await Task.detached(operation: body).value }
      group.addTask {
        try? await Task.sleep(for: timeout)
        return nil
      }
      defer { group.cancelAll() }
      guard let first = try await group.next(), let value = first else {
        throw Failure.failed("Timed out while reading the folder.")
      }
      return value
    }
  }

  private enum Failure: Error {
    case invalidArgument(String)
    case notFound(String)
    case notDirectory(String)
    case needsMac(String)
    case targetChanged(ProjectsTargetChangedDetails)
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
      case .failed(let message):
        CommandError(code: CLIErrorCode.projectsFailed, message: message)
      }
    return CommandResponse(ok: false, command: command, schemaVersion: "prowl.cli.\(command).v1", error: error)
  }
}
