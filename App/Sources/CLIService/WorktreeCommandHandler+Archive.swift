import Foundation
import ProwlCLIShared

/// `worktree archive` (docs-ai 013.003).
///
/// The command starts the archive of the app, in the background: no alert and no toast, and
/// an alert that shows stays. Without `--force` it archives nothing when the worktree has
/// terminal work that the close confirmation protects, because the archive closes each
/// terminal of the worktree and nobody is there to confirm. It answers when the worktree is
/// archived, the archived list is saved, and the terminals are closed.
extension WorktreeCommandHandler {
  /// A worktree with its repository.
  nonisolated struct ResolvedWorktree: Equatable, Sendable {
    let worktree: WorktreeReference
    let repository: RepositoryReference
  }

  /// The terminal work of a worktree that an archive closes. A close from an agent also uses it.
  nonisolated struct ArchiveTerminalWork: Equatable, Sendable {
    /// The panes that Prowl does not close without a confirmation, or `--force`.
    var protectedPanes: [WorktreeProtectedPane] = []
    /// The ids of the panes with an agent result that nobody saw in Prowl. They do not stop
    /// the archive; the success has an `unseen_result` warning for them.
    var unseenResultPaneIDs: [String] = []
  }

  nonisolated enum WorktreeResolutionFailure: Error, Equatable {
    case notFound
    /// More than one worktree matches, with the matches.
    case notUnique([ResolvedWorktree])
  }

  /// The worktree that `reference` names: by its id or path, else by its name (the branch).
  /// The matches are not merged by repository. A plain folder or a workspace is its own
  /// worktree, so that the command can refuse it by name. A bare path matches a local
  /// folder only; a remote folder is `alias:/path`.
  static func resolveWorktree(
    _ reference: String, in repositories: [RepositoryReference]
  ) -> Result<ResolvedWorktree, WorktreeResolutionFailure> {
    let worktrees = repositories.flatMap { repository -> [ResolvedWorktree] in
      // A plain folder or a workspace has no worktrees: its root stands for it.
      let references =
        repository.supportsWorktrees
        ? repository.worktrees
        : [WorktreeReference(id: repository.id, name: repository.name, path: repository.path)]
      return references.map { ResolvedWorktree(worktree: $0, repository: repository) }
    }
    let references = WorktreePathSpelling.known(
      reference, in: worktrees.filter { $0.repository.host == nil }.map(\.worktree.path))
    // An id or a path names one folder, so it wins over a name.
    let exact = worktrees.filter { candidate in
      references.contains {
        candidate.worktree.id == $0
          || ListCommandHost.selector($0, namesPath: candidate.worktree.path, host: candidate.repository.host)
      }
    }
    let matches = exact.isEmpty ? worktrees.filter { $0.worktree.name == reference } : exact
    guard let worktree = matches.first else { return .failure(.notFound) }
    guard matches.count == 1 else { return .failure(.notUnique(matches)) }
    return .success(worktree)
  }

  // MARK: - Command

  func archive(_ input: WorktreeArchiveInput) async throws -> WorktreeArchiveCommandPayload {
    guard !input.worktree.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw Failure.invalidArgument("The worktree must not be empty.")
    }
    try await waitForProjectList()
    // The caller can have given up while the project list loaded: then nothing starts.
    try Task.checkCancellation()
    let requestID = UUID()
    // One step on the main actor, without a suspension: the resolution, the refusals, the
    // check of the terminals, and the start. So no terminal work can start between the
    // check and the archive, which closes each terminal of the worktree.
    let start = try startArchive(input, requestID: requestID)
    let target: ResolvedWorktree
    let unseenResultPaneIDs: [String]
    switch start {
    case .alreadyArchived(let resolved):
      // Nothing starts. The archive that put the worktree in the list can be in flight, for
      // another caller or for the app: a success waits for its save and its terminals too.
      try await waitUntilArchiveSettles(resolved)
      return payload(for: resolved, archived: .init(alreadyArchived: true))
    case .started(let resolved, let ids):
      target = resolved
      unseenResultPaneIDs = ids
    }
    // The app keeps an outcome only while somebody waits for it, so each way out ends the
    // wait before the command answers.
    let result: Result<WorktreeArchiveOutcome.Archived, any Error>
    do {
      result = .success(try await finishArchive(requestID: requestID, target: target))
    } catch {
      result = .failure(error)
    }
    await MainActor.run { environment.consumeArchiveOutcome(requestID) }
    return payload(for: target, archived: try result.get(), unseenResultPaneIDs: unseenResultPaneIDs)
  }

  private enum ArchiveStart {
    case alreadyArchived(ResolvedWorktree)
    /// With the ids of the panes with an agent result that nobody saw.
    case started(ResolvedWorktree, unseenResultPaneIDs: [String])
  }

  /// Resolves the worktree, applies the refusals and the protection of terminal work, and
  /// starts the archive. It is synchronous on the main actor: it cannot suspend.
  private func startArchive(_ input: WorktreeArchiveInput, requestID: UUID) throws -> ArchiveStart {
    let target: ResolvedWorktree
    switch Self.resolveWorktree(input.worktree, in: environment.repositories()) {
    case .success(let resolved): target = resolved
    case .failure(.notFound): throw Failure.targetNotFound(input.worktree)
    case .failure(.notUnique(let matches)): throw Failure.worktreeNotUnique(input.worktree, matches)
    }
    switch environment.archiveReadiness(target.worktree.id, target.repository.id) {
    case .refused(let failure):
      throw Failure.archive(failure, target, [])
    case .alreadyArchived:
      return .alreadyArchived(target)
    case .ready:
      break
    }
    // Nobody is there to confirm the close of terminal work, so the caller must say that it
    // may close: `--force`, as for `prowl close`.
    let work = environment.archiveTerminalWork(target.worktree.id)
    if !input.force, !work.protectedPanes.isEmpty {
      throw Failure.protected(work.protectedPanes)
    }
    environment.startArchive(requestID, target.worktree.id, target.repository.id)
    return .started(target, unseenResultPaneIDs: work.unseenResultPaneIDs)
  }

  /// Waits for the archive with `requestID`, then for the saved list and for the terminals
  /// of the worktree to close.
  private func finishArchive(
    requestID: UUID, target: ResolvedWorktree
  ) async throws -> WorktreeArchiveOutcome.Archived {
    // No deadline: an archive script can run for a long time. The archive always ends with
    // an outcome, and a client that disconnects cancels this wait.
    let outcome = try await poll(until: nil, what: "the archive") { environment.archiveOutcome(requestID) }
    guard case .archived(let archived) = outcome else {
      if case .failed(let failure, let outputTail) = outcome {
        throw Failure.archive(failure, target, outputTail)
      }
      throw Failure.failed("The archive returned no result.")
    }
    try await waitUntilArchiveSettles(target)
    return archived
  }

  /// Waits, with a limit, until the saved archived list has the worktree and the app has no
  /// terminal state for it. The save and the close of the terminals are effects of an
  /// archive, and a success says that both are done. The wait reads the saved list and the
  /// terminal state, not a record of one request: it holds for the archive of any caller.
  private func waitUntilArchiveSettles(_ target: ResolvedWorktree) async throws {
    let worktreeID = target.worktree.id
    do {
      try await poll(
        until: environment.now().advanced(by: environment.archiveSettleTimeout), what: "the archive to settle"
      ) { () -> Void? in
        environment.isArchiveSaved(worktreeID) && !environment.hasTerminalState(worktreeID) ? () : nil
      }
    } catch Failure.failed {
      let isSaved = environment.isArchiveSaved(worktreeID)
      let name = target.worktree.name
      throw Failure.archivedButNotSettled(
        WorktreeArchivedDetails(
          id: worktreeID, path: target.worktree.path, name: name, host: target.repository.host),
        isSaved
          ? "Prowl archived the worktree \(name), but its terminals did not close in time."
          : "Prowl archived the worktree \(name), but the archived list was not saved in time.")
    }
  }

  private func payload(
    for target: ResolvedWorktree, archived: WorktreeArchiveOutcome.Archived, unseenResultPaneIDs: [String] = []
  ) -> WorktreeArchiveCommandPayload {
    var warnings: [WorktreeCommandWarning] = []
    if archived.alreadyArchived {
      warnings.append(
        WorktreeCommandWarning(
          code: .alreadyArchived,
          message: "The worktree was archived before this command. Nothing changed, and no archive script ran."))
    }
    if archived.skippedArchiveScript {
      warnings.append(
        WorktreeCommandWarning(
          code: .archiveScriptSkipped,
          message: "The archive script of the repository did not run: Prowl does not run it on a remote host."))
    }
    if !unseenResultPaneIDs.isEmpty {
      let noun = unseenResultPaneIDs.count == 1 ? "pane" : "panes"
      warnings.append(
        WorktreeCommandWarning(
          code: .unseenResult,
          message: """
            The archive closed \(unseenResultPaneIDs.count) \(noun) with an agent result that nobody viewed in Prowl: \
            \(unseenResultPaneIDs.joined(separator: ", "))
            """))
    }
    return WorktreeArchiveCommandPayload(
      worktree: ListCommandWorktree(
        id: target.worktree.id,
        name: target.worktree.name,
        path: target.worktree.path,
        rootPath: target.repository.path,
        kind: .git,
        host: target.repository.host
      ),
      warnings: warnings
    )
  }

  // MARK: - Errors

  /// The error of an archive failure. The code comes from the case of the failure; the text
  /// is fixed English.
  func archiveError(for failure: Failure) -> CommandError {
    switch failure {
    case .worktreeNotUnique(let reference, let matches):
      return CommandError(
        code: CLIErrorCode.targetNotUnique,
        message: """
          '\(reference)' matches \(matches.count) worktrees. Use one of these ids: \
          \(matches.map(\.worktree.id).joined(separator: ", "))
          """,
        details: try? RawJSON(
          encoding: WorktreeCandidatesDetails(
            candidates: matches.map {
              .init(
                id: $0.worktree.id, name: $0.worktree.name,
                path: ListCommandHost.displayPath($0.worktree.path, host: $0.repository.host))
            }))
      )
    case .protected(let panes):
      let noun = panes.count == 1 ? "pane" : "panes"
      return CommandError(
        code: CLIErrorCode.worktreeProtected,
        message: """
          The archive would close \(panes.count) \(noun) with terminal work that Prowl protects. \
          Nothing changed. Use --force to archive.
          """,
        details: try? RawJSON(encoding: WorktreeProtectedDetails(panes: panes))
      )
    case .archivedButNotSettled(let details, let message):
      return CommandError(
        code: CLIErrorCode.worktreeArchiveFailed, message: message, details: try? RawJSON(encoding: details))
    case .archive(let failure, let target, let outputTail):
      return Self.error(for: failure, target: target, outputTail: outputTail)
    default:
      return CommandError(code: CLIErrorCode.worktreeArchiveFailed, message: "The archive failed.")
    }
  }

  private static func error(
    for failure: WorktreeArchiveFailure, target: ResolvedWorktree, outputTail: [String]
  ) -> CommandError {
    let name = target.worktree.name
    let repository = target.repository.name
    func busy(_ reason: WorktreeBusyDetails.Reason, _ message: String) -> CommandError {
      CommandError(
        code: CLIErrorCode.worktreeBusy, message: message,
        details: try? RawJSON(encoding: WorktreeBusyDetails(reason: reason)))
    }
    switch failure {
    case .worktreeNotFound:
      return CommandError(
        code: CLIErrorCode.targetNotFound, message: "The worktree \(name) is not in Prowl any more.")
    case .notGitRepository:
      return CommandError(
        code: CLIErrorCode.notGitRepository,
        message: "\(repository) is not a Git repository. A plain folder or a workspace has no worktrees to archive.")
    case .mainWorktree:
      return CommandError(
        code: CLIErrorCode.worktreeIsMain,
        message: "\(name) is the main worktree of \(repository). A main worktree cannot be archived.")
    case .missionInUse(let ids):
      return CommandError(
        code: CLIErrorCode.worktreeBusy,
        message: "Open Missions prevent the archive of \(name): \(ids.joined(separator: ", ")). "
          + "The list includes child Missions in other worktrees. With Missions on, each parent can use "
          + "prowl mission close <id> in the order shown, or the person can choose Close Missions… in the worktree "
          + "context menu. Even with Missions off, the person can choose Close Missions when Prowl blocks a request "
          + "to archive or delete the worktree. The worktree stays in place.",
        details: try? RawJSON(encoding: WorktreeBusyDetails(reason: .mission, missionIDs: ids)))
    case .missionCheckFailed(let failure):
      let message: String =
        switch failure {
        case .occupied:
          "Another Prowl instance owns the coordination data. Use that instance to archive this worktree."
        case .openFailed:
          "Could not open coordination data. Prowl cannot check whether a Mission uses this worktree. "
            + "Repair the storage and restart Prowl."
        case .readFailed:
          "Could not check Mission use of this worktree."
        }
      return CommandError(code: CLIErrorCode.worktreeArchiveFailed, message: message)
    case .archiving:
      return busy(.archiving, "An archive of \(name) runs now.")
    case .deleting:
      return busy(.deleting, "\(name) is being deleted.")
    case .creating:
      return busy(.creating, "\(name) is being created: its creation has not ended yet.")
    case .repositoryBeingRemoved:
      return busy(.repositoryRemoving, "The repository \(repository) is being removed.")
    case .interrupted:
      return CommandError(
        code: CLIErrorCode.worktreeArchiveFailed,
        message: "The worktree \(name) was removed while its archive ran. It is not archived.")
    case .scriptFailed(let exitCode):
      let exit = exitCode.map { " with exit code \($0)" } ?? ""
      return CommandError(
        code: CLIErrorCode.archiveScriptFailed,
        message: "The archive script failed\(exit). The worktree is not archived, and its terminals stay.",
        details: outputTail.isEmpty && exitCode == nil
          ? nil : try? RawJSON(encoding: WorktreeOutputTailDetails(outputTail: outputTail, exitCode: exitCode))
      )
    }
  }
}
