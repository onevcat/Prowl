import Foundation
import IdentifiedCollections
import ProwlCLIShared
import Sharing

/// `worktree create`, `worktree archive` and `worktree list` (docs-ai 013.003).
///
/// The command starts the creation that the Mac uses, in the background: the selection, the
/// focus and the front window stay as they are. It answers when the worktree is in the
/// loaded repository list and its first tab exists, so the `id` of the answer is valid for
/// `create tab`, and that tab cannot take the place of the tab that runs the setup script.
final class WorktreeCommandHandler: CommandHandler {
  /// One worktree of a loaded repository.
  nonisolated struct WorktreeReference: Equatable, Sendable {
    let id: Worktree.ID
    let name: String
    let path: String
    var isMain = false
    /// When the worktree was archived; nil for a worktree that is not archived.
    var archivedAt: Date?
  }

  /// One loaded repository, as far as the resolution of a reference needs it.
  nonisolated struct RepositoryReference: Equatable, Sendable {
    let id: Repository.ID
    let name: String
    /// The path of the root on the host of the repository.
    let path: String
    /// The host of a remote folder; nil for a local repository.
    var host: ListCommandHost?
    let supportsWorktrees: Bool
    /// In the order of the sidebar: the main worktree, the pinned ones, and the rest; then
    /// the archived ones, the oldest archive first.
    let worktrees: [WorktreeReference]
  }

  /// What the handler asks the repositories reducer to create.
  struct CreationRequest: Equatable {
    let repositoryID: Repository.ID
    let nameSource: RepositoriesFeature.WorktreeCreationNameSource
    let baseRefSource: RepositoriesFeature.WorktreeCreationBaseRefSource
    let fetchRemote: Bool
  }

  struct Environment {
    /// True once the saved project list has loaded after launch.
    var isReady: @MainActor () -> Bool
    /// The loaded repositories, in the order of the sidebar.
    var repositories: @MainActor () -> [RepositoryReference]
    /// The global setting `fetchOriginBeforeWorktreeCreation`.
    var fetchesBeforeCreation: @MainActor () -> Bool
    /// Starts `createWorktreeInRepository` with `origin: .background(requestID)`.
    var startCreation: @MainActor (UUID, CreationRequest) -> Void
    var outcome: @MainActor (UUID) -> WorktreeCreationOutcome?
    /// Takes the outcome, or tells the app that nobody waits for it any more.
    var consumeOutcome: @MainActor (UUID) -> Void
    /// Whether the worktree has a terminal tab.
    var hasTab: @MainActor (Worktree.ID) -> Bool
    var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// The time that the deadlines compare to.
    var now: @Sendable () -> ContinuousClock.Instant = { .now }
    var pollInterval: Duration = .milliseconds(50)
    /// How long the command waits for the saved project list after launch.
    var readyTimeout: Duration = .seconds(30)
    /// How long the command waits, after git made the worktree, for a load that lists it.
    var loadTimeout: Duration = .seconds(30)
    /// How long the command waits for the first tab of the worktree.
    var initialTabTimeout: Duration = .seconds(10)

    // MARK: archive

    /// Whether an archive of the worktree can start now (`State.worktreeArchiveReadiness`).
    var archiveReadiness: @MainActor (Worktree.ID, Repository.ID) -> WorktreeArchiveReadiness = { _, _ in .ready }
    /// The terminal work of the worktree that an archive closes.
    var archiveTerminalWork: @MainActor (Worktree.ID) -> ArchiveTerminalWork = { _ in ArchiveTerminalWork() }
    /// Starts `archiveWorktreeInBackground` with the request.
    var startArchive: @MainActor (UUID, Worktree.ID, Repository.ID) -> Void = { _, _, _ in }
    var archiveOutcome: @MainActor (UUID) -> WorktreeArchiveOutcome? = { _ in nil }
    /// Takes the outcome, or tells the app that nobody waits for it any more.
    var consumeArchiveOutcome: @MainActor (UUID) -> Void = { _ in }
    /// Whether the app has a terminal state for the worktree. An archive removes it.
    var hasTerminalState: @MainActor (Worktree.ID) -> Bool = { _ in false }
    /// Whether the saved archived list has the worktree. It reads the saved list, so it is
    /// true for an archive of any caller, and of the app, only after its save.
    var isArchiveSaved: @MainActor (Worktree.ID) -> Bool = { _ in true }
    /// How long the command waits, after the archive, for the saved list and for the
    /// terminals of the worktree to close.
    var archiveSettleTimeout: Duration = .seconds(10)
  }

  let environment: Environment

  init(environment: Environment) {
    self.environment = environment
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    let command = envelope.command.name
    return await respond(to: command) {
      switch envelope.command {
      case .worktreeCreate(let input):
        return try success(command: command, await create(input))
      case .worktreeArchive(let input):
        return try success(command: command, await archive(input))
      case .worktreeList(let input):
        return try success(command: command, await list(input))
      default:
        throw Failure.failed("This is not a worktree command.")
      }
    }
  }

  /// `worktree create` for a caller with a rule about the repository. `check` gets the root of the one that Prowl
  /// uses, not the text of the caller: a name can mean a different repository when the project list changes.
  func create(
    _ input: WorktreeCreateInput, check: @escaping @MainActor @Sendable (_ root: String) throws -> Void
  ) async -> CommandResponse {
    let command = Command.worktreeCreate(input).name
    return await respond(to: command) { try success(command: command, await create(input, permits: check)) }
  }

  private func respond(to command: String, _ run: () async throws -> CommandResponse) async -> CommandResponse {
    do {
      return try await run()
    } catch let failure as Failure {
      return response(command: command, failure)
    } catch let failure as CommandFailure {
      return CommandResponse(
        ok: false, command: command, schemaVersion: "prowl.cli.\(command).v1", error: failure.error)
    } catch is CancellationError {
      return response(command: command, .failed("The command was cancelled."))
    } catch {
      return response(command: command, .failed("The command failed: \(error.localizedDescription)"))
    }
  }

  // MARK: - Commands

  private func create(
    _ input: WorktreeCreateInput, permits check: @MainActor @Sendable (_ root: String) throws -> Void = { _ in }
  ) async throws -> WorktreeCreateCommandPayload {
    let values: [(String?, String)] = [
      (input.repository, "The repository"), (input.branch, "--branch"), (input.base, "--base"),
    ]
    for (value, name) in values {
      if let value, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        throw Failure.invalidArgument("\(name) must not be empty.")
      }
    }
    try await waitForProjectList()
    let (repositories, fetchesBeforeCreation) = await MainActor.run {
      (environment.repositories(), environment.fetchesBeforeCreation())
    }
    let repository: RepositoryReference
    switch Self.resolveRepository(input.repository, in: repositories) {
    case .success(let resolved): repository = resolved
    case .failure(.notFound): throw Failure.targetNotFound(input.repository)
    case .failure(.notUnique(let matches)): throw Failure.targetNotUnique(input.repository, matches)
    }
    guard repository.supportsWorktrees else { throw Failure.notGitRepository(repository) }
    try await check(ListCommandHost.displayPath(repository.path, host: repository.host))
    // The caller can have given up while the project list loaded: then nothing starts.
    try Task.checkCancellation()

    let requestID = UUID()
    let request = CreationRequest(
      repositoryID: repository.id,
      nameSource: input.branch.map { .explicit($0) } ?? .random,
      baseRefSource: input.base.map { .explicit($0) } ?? .repositorySetting,
      fetchRemote: input.fetch || fetchesBeforeCreation
    )
    await MainActor.run { environment.startCreation(requestID, request) }
    // The app keeps an outcome only while somebody waits for it, so each way out ends the
    // wait before the command answers.
    let result: Result<WorktreeCreateCommandPayload, any Error>
    do {
      result = .success(try await finishCreation(requestID: requestID, repository: repository, input: input))
    } catch {
      result = .failure(error)
    }
    await MainActor.run { environment.consumeOutcome(requestID) }
    return try result.get()
  }

  /// Waits for the creation with `requestID`, for the load that lists its worktree, and for
  /// the first tab of the worktree.
  private func finishCreation(
    requestID: UUID,
    repository: RepositoryReference,
    input: WorktreeCreateInput
  ) async throws -> WorktreeCreateCommandPayload {
    // No deadline: a copy of many files can take minutes. The creation always ends with an
    // outcome, and a client that disconnects cancels this wait.
    let outcome = try await poll(until: nil, what: "the creation") { environment.outcome(requestID) }
    let created: WorktreeCreationOutcome.Created
    switch outcome {
    case .failed(let failure, let outputTail, let keptBranch):
      throw Failure.creation(failure, repository, input, outputTail: outputTail, keptBranch: keptBranch)
    case .created(let value):
      created = value
    }
    // The id that the caller gets must be the id after the reload that follows the creation.
    let loaded: WorktreeCreationOutcome.Created
    do {
      loaded = try await poll(
        until: environment.now().advanced(by: environment.loadTimeout), what: "the worktree to load"
      ) { () -> WorktreeCreationOutcome.Created? in
        guard case .created(let value) = environment.outcome(requestID), value.isLoaded else { return nil }
        return value
      }
    } catch Failure.failed {
      // No load listed the worktree, so the app has no id for it yet.
      throw Failure.createdButNotLoaded(
        WorktreeCreatedDetails(
          path: created.worktree.location.path, name: created.worktree.name, host: repository.host))
    }
    let worktree = loaded.worktree
    // The first tab runs the setup script, and `create tab` does not. A tab that the caller
    // creates before the first tab exists would take its place, so a success says that the
    // first tab exists.
    if worktree.availability(of: .terminalTab).isAvailable {
      do {
        _ = try await poll(
          until: environment.now().advanced(by: environment.initialTabTimeout), what: "the first tab"
        ) {
          environment.hasTab(worktree.id) ? true : nil
        }
      } catch Failure.failed {
        throw Failure.createdWithoutFirstTab(
          WorktreeCreatedDetails(
            path: worktree.location.path, name: worktree.name, id: worktree.id, host: repository.host))
      }
    }
    var warnings: [WorktreeCommandWarning] = []
    if let fetchFailure = loaded.fetchFailure {
      warnings.append(WorktreeCommandWarning(code: .fetchFailed, message: fetchFailure))
    }
    return WorktreeCreateCommandPayload(
      worktree: ListCommandWorktree(
        id: worktree.id,
        name: worktree.name,
        path: worktree.location.path,
        rootPath: worktree.repositoryLocation.path,
        kind: .git,
        host: repository.host
      ),
      baseRef: loaded.baseRef,
      warnings: warnings
    )
  }

  // MARK: - Helpers

  /// Before the saved project list has loaded after launch, a repository of the Mac would
  /// count as unknown.
  func waitForProjectList() async throws {
    _ = try await poll(
      until: environment.now().advanced(by: environment.readyTimeout), what: "the project list to load"
    ) {
      environment.isReady() ? true : nil
    }
  }

  /// Reads `read` on the main actor until it gives a value. `deadline` nil waits without a
  /// limit; a cancelled task ends the wait.
  func poll<Value: Sendable>(
    until deadline: ContinuousClock.Instant?,
    what: String,
    _ read: @MainActor () -> Value?
  ) async throws -> Value {
    while true {
      try Task.checkCancellation()
      if let value = await MainActor.run(body: read) { return value }
      if let deadline, environment.now() >= deadline {
        throw Failure.failed("Timed out while waiting for \(what).")
      }
      await environment.sleep(environment.pollInterval)
    }
  }

  enum Failure: Error {
    case invalidArgument(String)
    case targetNotFound(String)
    case targetNotUnique(String, [RepositoryReference])
    /// The repository is a plain folder or a workspace.
    case notGitRepository(RepositoryReference)
    /// The creation did not make a worktree: the cause, the repository, the request, the
    /// last lines that the creation printed, and the branch that can remain.
    case creation(
      WorktreeCreationFailure, RepositoryReference, WorktreeCreateInput, outputTail: [String], keptBranch: String?)
    /// More than one worktree matches the reference of an archive.
    case worktreeNotUnique(String, [ResolvedWorktree])
    /// The archive did not archive the worktree: the cause, the worktree, and the last lines
    /// that the archive script printed.
    case archive(WorktreeArchiveFailure, ResolvedWorktree, [String])
    /// The archive would close terminal work that Prowl protects.
    case protected([WorktreeProtectedPane])
    /// The app archived the worktree, but the list was not saved, or the terminals did not
    /// close, in time. The text says which.
    case archivedButNotSettled(WorktreeArchivedDetails, String)
    /// Git made the worktree, but no load listed it in time.
    case createdButNotLoaded(WorktreeCreatedDetails)
    /// The app has the worktree, but its first tab did not open in time.
    case createdWithoutFirstTab(WorktreeCreatedDetails)
    case failed(String)
  }

  func success(command: String, _ payload: some Encodable) throws -> CommandResponse {
    CommandResponse(
      ok: true,
      command: command,
      schemaVersion: "prowl.cli.\(command).v1",
      data: try RawJSON(encoding: payload)
    )
  }

  func response(command: String, _ failure: Failure) -> CommandResponse {
    let error: CommandError =
      switch failure {
      case .invalidArgument(let message):
        CommandError(code: CLIErrorCode.invalidArgument, message: message)
      case .targetNotFound(let reference):
        CommandError(
          code: CLIErrorCode.targetNotFound,
          message: command == "worktree.archive"
            ? "No worktree matches '\(reference)'." : "No repository or worktree matches '\(reference)'.")
      case .targetNotUnique(let reference, let matches):
        CommandError(
          code: CLIErrorCode.targetNotUnique,
          message: """
            '\(reference)' matches \(matches.count) repositories. Use one of these ids: \
            \(matches.map(\.id).joined(separator: ", "))
            """,
          details: try? RawJSON(
            encoding: WorktreeCandidatesDetails(
              candidates: matches.map {
                .init(id: $0.id, name: $0.name, path: ListCommandHost.displayPath($0.path, host: $0.host))
              }))
        )
      case .notGitRepository(let repository):
        Self.notGitRepositoryError(repository)
      case .creation(let failure, let repository, let input, let outputTail, let keptBranch):
        Self.error(for: failure, repository: repository, input: input, outputTail: outputTail, keptBranch: keptBranch)
      case .createdButNotLoaded(let details):
        CommandError(
          code: CLIErrorCode.worktreeCreateFailed,
          message: "git created the worktree at \(details.displayPath), but Prowl did not load it in time.",
          details: try? RawJSON(encoding: details)
        )
      case .createdWithoutFirstTab(let details):
        CommandError(
          code: CLIErrorCode.worktreeCreateFailed,
          message: """
            git created the worktree at \(details.displayPath), but its first tab did not open in time. A tab that you \
            create now can take its place, and then the setup script does not run.
            """,
          details: try? RawJSON(encoding: details)
        )
      case .worktreeNotUnique, .archive, .protected, .archivedButNotSettled:
        archiveError(for: failure)
      case .failed(let message):
        CommandError(code: Self.failureCode(command: command), message: message)
      }
    return CommandResponse(ok: false, command: command, schemaVersion: "prowl.cli.\(command).v1", error: error)
  }

  /// The code of a failure that has no code of its own.
  private static func failureCode(command: String) -> String {
    switch command {
    case "worktree.archive": CLIErrorCode.worktreeArchiveFailed
    case "worktree.list": CLIErrorCode.worktreeListFailed
    default: CLIErrorCode.worktreeCreateFailed
    }
  }

  private static func notGitRepositoryError(_ repository: RepositoryReference) -> CommandError {
    CommandError(
      code: CLIErrorCode.notGitRepository,
      message: "\(repository.name) is not a Git repository. A plain folder or a workspace has no worktrees.")
  }

  /// The error of a creation that made no worktree. The code comes from the case of the
  /// failure; the text is fixed English.
  private static func error(
    for failure: WorktreeCreationFailure,
    repository: RepositoryReference,
    input: WorktreeCreateInput,
    outputTail: [String],
    keptBranch: String?
  ) -> CommandError {
    let branch = input.branch ?? ""
    switch failure {
    case .repositoryNotFound:
      return CommandError(code: CLIErrorCode.targetNotFound, message: "The repository is not in Prowl any more.")
    case .notGitRepository:
      return notGitRepositoryError(repository)
    case .repositoryBeingRemoved:
      return CommandError(code: CLIErrorCode.worktreeCreateFailed, message: "The repository is being removed.")
    case .noAvailableName:
      return CommandError(
        code: CLIErrorCode.worktreeCreateFailed,
        message: "Each default worktree name is in use. Give a name with --branch.")
    case .branchNameInvalid:
      return CommandError(
        code: CLIErrorCode.branchNameInvalid,
        message: "'\(branch)' is not a valid branch name. A branch name has no spaces and follows the rules of Git.")
    case .branchAlreadyExists:
      // `git branch` failed, and then a branch with the name existed: git can have written it
      // before it failed, or another tool made it. The attempt does not claim it.
      if let keptBranch {
        return CommandError(
          code: CLIErrorCode.branchAlreadyExists,
          message: """
            git branch failed, and the branch '\(keptBranch)' exists now. It can be from this attempt or from \
            another tool, so Prowl did not delete it. Check it before you use or delete it.
            """,
          details: try? RawJSON(encoding: WorktreeOutputTailDetails(outputTail: outputTail, keptBranch: keptBranch))
        )
      }
      return CommandError(
        code: CLIErrorCode.branchAlreadyExists,
        message: "The repository already has a branch or a worktree with the name '\(branch)'.")
    case .baseRefNotFound(let ref):
      return CommandError(
        code: CLIErrorCode.baseRefNotFound,
        message: "The base ref '\(ref)' does not name a commit. Nothing was created.")
    case .creationFailed(let description):
      return CommandError(
        code: CLIErrorCode.worktreeCreateFailed,
        message: "The worktree could not be created: \(description)",
        details: outputTail.isEmpty && keptBranch == nil
          ? nil
          : try? RawJSON(encoding: WorktreeOutputTailDetails(outputTail: outputTail, keptBranch: keptBranch))
      )
    }
  }
}

// MARK: - Repository resolution

extension WorktreeCommandHandler {
  nonisolated enum ResolutionFailure: Error, Equatable {
    case notFound
    /// More than one repository matches, with the matches.
    case notUnique([RepositoryReference])
  }

  /// The repository that `reference` names: by its id or path, or by the id or path of one
  /// of its worktrees; else by its name, or by the name of one of its worktrees. A bare
  /// path matches a local folder only; a remote folder is `alias:/path`.
  static func resolveRepository(
    _ reference: String, in repositories: [RepositoryReference]
  ) -> Result<RepositoryReference, ResolutionFailure> {
    let references = WorktreePathSpelling.known(
      reference, in: repositories.filter { $0.host == nil }.flatMap { [$0.path] + $0.worktrees.map(\.path) })
    func names(_ id: String, _ path: String, host: ListCommandHost?) -> Bool {
      references.contains { id == $0 || ListCommandHost.selector($0, namesPath: path, host: host) }
    }
    // An id or a path names one folder, so it wins over a name.
    let exact = repositories.filter { repository in
      names(repository.id, repository.path, host: repository.host)
        || repository.worktrees.contains { names($0.id, $0.path, host: repository.host) }
    }
    let matches =
      exact.isEmpty
      ? repositories.filter { repository in
        repository.name == reference || repository.worktrees.contains { $0.name == reference }
      }
      : exact
    guard let repository = matches.first else { return .failure(.notFound) }
    guard matches.count == 1 else { return .failure(.notUnique(matches)) }
    return .success(repository)
  }

  /// The loaded repositories of the app state, in the order of the sidebar. Each has each
  /// of its loaded worktrees, also the archived ones; a pending creation has no worktree yet.
  @MainActor
  static func repositoryReferences(in state: RepositoriesFeature.State) -> [RepositoryReference] {
    @Shared(.hostProfiles) var hostProfiles: [HostProfile]
    let aliases = Dictionary(hostProfiles.map { ($0.id, $0.alias) }, uniquingKeysWith: { first, _ in first })
    let archivedAt = Dictionary(
      state.archivedWorktrees.map { ($0.id, $0.archivedAt) }, uniquingKeysWith: { first, _ in first })
    return state.orderedRepositoryIDs().compactMap { repositoryID in
      guard let repository = state.repositories[id: repositoryID] else { return nil }
      // A remote folder carries its host, so a bare path matches local folders only.
      let host = repository.location.hostProfileID.map { hostProfileID in
        ListCommandHost(
          profileID: hostProfileID.uuidString.lowercased(),
          label: aliases[hostProfileID] ?? hostProfileID.uuidString.lowercased())
      }
      return RepositoryReference(
        id: repository.id,
        name: repository.name,
        path: repository.location.path,
        host: host,
        supportsWorktrees: repository.capabilities.supportsWorktrees,
        worktrees: orderedWorktrees(of: repository, in: state, archivedAt: archivedAt).map {
          WorktreeReference(
            id: $0.id, name: $0.name, path: $0.location.path, isMain: $0.isMain, archivedAt: archivedAt[$0.id])
        }
      )
    }
  }

  /// The worktrees of `repository` in the order of the sidebar, then the archived ones, the
  /// oldest archive first.
  private static func orderedWorktrees(
    of repository: Repository, in state: RepositoriesFeature.State, archivedAt: [Worktree.ID: Date]
  ) -> [Worktree] {
    var ordered = state.orderedWorktrees(in: repository)
    var seen = Set(ordered.map(\.id))
    let archived = repository.worktrees
      .filter { archivedAt[$0.id] != nil && !seen.contains($0.id) }
      .sorted { lhs, rhs in
        let (left, right) = (archivedAt[lhs.id] ?? .distantPast, archivedAt[rhs.id] ?? .distantPast)
        return left == right ? lhs.id < rhs.id : left < right
      }
    ordered += archived
    seen.formUnion(archived.map(\.id))
    // The sidebar order has each worktree that is not archived. The rest keeps each loaded
    // worktree in the references, as the resolution needs.
    ordered += repository.worktrees.filter { !seen.contains($0.id) }
    return ordered
  }
}
