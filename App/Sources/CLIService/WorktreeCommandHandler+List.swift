import Foundation
import ProwlCLIShared

/// `worktree list` (docs-ai 013.003).
///
/// The command reads the repository list that the app has loaded: it sends no action and
/// changes no state. Prowl loads a change that Git made outside the app when the registry
/// monitor of a local repository, or the poll of a remote one, reports it. The command does
/// not wait for such a load.
extension WorktreeCommandHandler {
  func list(_ input: WorktreeListInput) async throws -> WorktreeListCommandPayload {
    if let reference = input.repository, reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      throw Failure.invalidArgument("The repository must not be empty.")
    }
    try await waitForProjectList()
    let repositories = await MainActor.run { environment.repositories() }
    let listed: [RepositoryReference]
    if let reference = input.repository {
      switch Self.resolveRepository(reference, in: repositories) {
      case .success(let repository):
        guard repository.supportsWorktrees else { throw Failure.notGitRepository(repository) }
        listed = [repository]
      case .failure(.notFound): throw Failure.targetNotFound(reference)
      case .failure(.notUnique(let matches)): throw Failure.targetNotUnique(reference, matches)
      }
    } else {
      // A plain folder or a workspace has no worktrees.
      listed = repositories.filter(\.supportsWorktrees)
    }
    let formatter = ISO8601DateFormatter()
    let items = listed.flatMap { repository in
      repository.worktrees.compactMap { worktree -> WorktreeListItem? in
        if worktree.archivedAt != nil, !input.includeArchived { return nil }
        return WorktreeListItem(
          worktree: ListCommandWorktree(
            id: worktree.id,
            name: worktree.name,
            path: worktree.path,
            rootPath: repository.path,
            kind: .git,
            host: repository.host
          ),
          isMain: worktree.isMain,
          archivedAt: worktree.archivedAt.map { formatter.string(from: $0) }
        )
      }
    }
    return WorktreeListCommandPayload(items: items)
  }
}
