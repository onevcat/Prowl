import ComposableArchitecture
import Foundation

struct GitClientDependency: Sendable {
  var repoRoot: @Sendable (URL) async throws -> URL
  var worktrees: @Sendable (URL) async throws -> [Worktree]
  var pruneWorktrees: @Sendable (URL) async throws -> Void
  var localBranchNames: @Sendable (URL) async throws -> Set<String>
  var isValidBranchName: @Sendable (String, URL) async -> Bool
  /// The commit that a ref names; nil when it names none.
  var commitID: @Sendable (_ ref: String, _ repoRoot: URL) async throws -> String?
  var branchRefs: @Sendable (URL) async throws -> [String]
  var branchRefOptions: @Sendable (URL) async throws -> [GitBranchRefOption]
  var remoteBranchRefs: @Sendable (String) async throws -> GitRemoteBranchRefs
  var defaultRemoteBranchRef: @Sendable (URL) async throws -> String?
  var automaticWorktreeBaseRef: @Sendable (URL) async -> String?
  var ignoredFileCount: @Sendable (URL) async throws -> Int
  var untrackedFileCount: @Sendable (URL) async throws -> Int
  var createWorktree:
    @Sendable (
      _ name: String,
      _ repoRoot: URL,
      _ baseDirectory: URL,
      _ copyIgnored: Bool,
      _ copyUntracked: Bool,
      _ baseRef: String
    ) async throws
      -> Worktree
  var createWorktreeStream: @Sendable (GitWorktreeCreateRequest) -> AsyncThrowingStream<GitWorktreeCreateEvent, Error>
  var removeWorktree: @Sendable (_ worktree: Worktree, _ deleteBranch: Bool) async throws -> URL
  /// Fails when the branch exists; a success proves that the call made it.
  var createBranch: @Sendable (_ branchName: String, _ repoRoot: URL, _ startPoint: String) async throws -> Void
  var deleteLocalBranch:
    @Sendable (_ branchName: String, _ repoRoot: URL, _ force: Bool) async throws
      -> LocalBranchDeletionOutcome
  /// `main`, `master`, and the default branch, lowercased.
  var protectedBranchNames: @Sendable (_ repoRoot: URL) async -> Set<String>
  /// The full refs (`refs/heads/<name>`) that the worktrees have checked out.
  var checkedOutBranchRefs: @Sendable (_ repoRoot: URL) async throws -> Set<String>
  /// Deletes the branch only while it is at `commit` (`git update-ref -d` with the old value).
  var deleteBranchIfAt: @Sendable (_ branchName: String, _ commit: String, _ repoRoot: URL) async throws -> Void
  /// Removes the `branch.<name>` config section; no section is not an error.
  var removeBranchConfig: @Sendable (_ branchName: String, _ repoRoot: URL) async throws -> Void
  var isBareRepository: @Sendable (_ repoRoot: URL) async throws -> Bool
  var branchName: @Sendable (URL) async -> String?
  var lineChanges: @Sendable (URL) async -> GitLineChanges?
  var renameBranch: @Sendable (_ worktreeURL: URL, _ branchName: String) async throws -> Void
  var repositoryWebURL: @Sendable (_ repositoryRoot: URL) async -> URL?
  var githubRemoteInfos: @Sendable (_ repositoryRoot: URL) async -> [GithubRemoteInfo]
  var remoteInfo: @Sendable (_ repositoryRoot: URL) async -> GithubRemoteInfo?
  var remoteNames: @Sendable (_ repoRoot: URL) async throws -> [String]
  var fetchRemote: @Sendable (_ remote: String, _ repoRoot: URL) async throws -> Void
  var fetchAllRemotes: @Sendable (_ repoRoot: URL) async throws -> Void
  var archiveRevision: @Sendable (Worktree) async -> GitClient.ArchiveRevision?
  var removalRisks: @Sendable (_ worktreeURL: URL, _ mergedPullRequestHead: String?) async -> [GitRemovalRisk]
}

/// A batch delete starts one removal for each worktree at once, and each removal runs several git
/// commands (docs-ai 100.003).
private nonisolated let localRemovalLimiter = ConcurrencyLimiter(limit: 4)

extension GitClientDependency: DependencyKey {
  static let liveValue = GitClientDependency(
    repoRoot: { try await GitClient.local.repoRoot(for: $0) },
    worktrees: { try await GitClient.local.worktrees(for: $0) },
    pruneWorktrees: { try await GitClient.local.pruneWorktrees(for: $0) },
    localBranchNames: { try await GitClient.local.localBranchNames(for: $0) },
    isValidBranchName: { branchName, repoRoot in
      await GitClient.local.isValidBranchName(branchName, for: repoRoot)
    },
    commitID: { ref, repoRoot in try await GitClient.local.commitID(of: ref, for: repoRoot) },
    branchRefs: { try await GitClient.local.branchRefs(for: $0) },
    branchRefOptions: { try await GitClient.local.branchRefOptions(for: $0) },
    remoteBranchRefs: { try await GitClient.local.remoteBranchRefs(for: $0) },
    defaultRemoteBranchRef: { try await GitClient.local.defaultRemoteBranchRef(for: $0) },
    automaticWorktreeBaseRef: { await GitClient.local.automaticWorktreeBaseRef(for: $0) },
    ignoredFileCount: { try await GitClient.local.ignoredFileCount(for: $0) },
    untrackedFileCount: { try await GitClient.local.untrackedFileCount(for: $0) },
    createWorktree: { name, repoRoot, baseDirectory, copyIgnored, copyUntracked, baseRef in
      try await GitClient.local.createWorktree(
        named: name,
        in: repoRoot,
        baseDirectory: baseDirectory,
        copyFiles: (ignored: copyIgnored, untracked: copyUntracked),
        baseRef: baseRef
      )
    },
    createWorktreeStream: { request in
      GitClient.local.createWorktreeStream(request)
    },
    removeWorktree: { worktree, deleteBranch in
      try await localRemovalLimiter.run {
        try await GitClient.local.removeWorktree(worktree, deleteBranch: deleteBranch)
      }
    },
    createBranch: { branchName, repoRoot, startPoint in
      try await GitClient.local.createBranch(named: branchName, for: repoRoot, startPoint: startPoint)
    },
    deleteLocalBranch: { branchName, repoRoot, force in
      try await localRemovalLimiter.run {
        try await GitClient.local.deleteLocalBranch(named: branchName, for: repoRoot, force: force)
      }
    },
    protectedBranchNames: { repoRoot in
      await GitClient.local.protectedLocalBranchNames(for: repoRoot)
    },
    checkedOutBranchRefs: { repoRoot in
      try await GitClient.local.checkedOutBranchRefs(for: repoRoot)
    },
    deleteBranchIfAt: { branchName, commit, repoRoot in
      try await GitClient.local.deleteBranch(named: branchName, ifAt: commit, for: repoRoot)
    },
    removeBranchConfig: { branchName, repoRoot in
      try await GitClient.local.removeBranchConfig(named: branchName, for: repoRoot)
    },
    isBareRepository: { repoRoot in
      try await GitClient.local.isBareRepository(for: repoRoot)
    },
    branchName: { await GitClient.local.branchName(for: $0) },
    lineChanges: { await GitLineChangesReader.local.lineChanges(at: $0) },
    renameBranch: { worktreeURL, branchName in
      try await GitClient.local.renameBranch(in: worktreeURL, to: branchName)
    },
    repositoryWebURL: { repositoryRoot in
      await GitClient.local.repositoryWebURL(for: repositoryRoot)
    },
    githubRemoteInfos: { repositoryRoot in
      await GitClient.local.githubRemoteInfos(for: repositoryRoot)
    },
    remoteInfo: { repositoryRoot in
      await GitClient.local.remoteInfo(for: repositoryRoot)
    },
    remoteNames: { repoRoot in
      try await GitClient.local.remoteNames(for: repoRoot)
    },
    fetchRemote: { remote, repoRoot in
      try await GitClient.local.fetchRemote(remote, for: repoRoot)
    },
    fetchAllRemotes: { repoRoot in
      try await GitClient.local.fetchAllRemotes(for: repoRoot)
    },
    archiveRevision: { await GitClient.local.archiveRevision($0) },
    removalRisks: { worktreeURL, mergedPullRequestHead in
      await GitClient.local.removalRisks(at: worktreeURL, mergedPullRequestHead: mergedPullRequestHead)
    }
  )
  static let testValue = liveValue
}

extension DependencyValues {
  var gitClient: GitClientDependency {
    get { self[GitClientDependency.self] }
    set { self[GitClientDependency.self] = newValue }
  }
}
