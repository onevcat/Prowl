import Foundation
import IdentifiedCollections
import Sharing

struct FailedWorktreeCleanup {
  let didRemoveWorktree: Bool
  let didUpdatePinned: Bool
  let didUpdateOrder: Bool
  let worktree: Worktree?
}

func removePendingWorktree(_ id: String, state: inout RepositoriesFeature.State) {
  state.pendingWorktrees.removeAll { $0.id == id }
}

func requestCanvasFocus(
  _ target: CanvasFocusRequest.Target,
  viewport: CanvasFocusRequest.Viewport = .center,
  openedWorktreeID: Worktree.ID,
  state: inout RepositoriesFeature.State
) {
  state.nextCanvasFocusRequestID += 1
  state.pendingCanvasFocusRequest = CanvasFocusRequest(
    id: state.nextCanvasFocusRequestID,
    target: target,
    viewport: viewport
  )
  state.addOpenedWorktreeID(openedWorktreeID)
}

extension RepositoriesFeature.State {
  /// Writes only when the set changes. `@ObservableState` notifies observers of every
  /// write to a `Set`, even one that leaves it equal, and the sidebar rows read this set.
  mutating func addOpenedWorktreeID(_ worktreeID: Worktree.ID) {
    guard !openedWorktreeIDs.contains(worktreeID) else { return }
    openedWorktreeIDs.insert(worktreeID)
  }

  /// Writes only when the set changes; see `addOpenedWorktreeID(_:)`.
  mutating func removeOpenedWorktreeID(_ worktreeID: Worktree.ID) {
    guard openedWorktreeIDs.contains(worktreeID) else { return }
    openedWorktreeIDs.remove(worktreeID)
  }
}

/// Drops show-all IDs of repositories that are no longer configured, so storage does
/// not grow with removed repositories. A repository whose load failed is absent from
/// `state.repositories` but still has a root, so its saved state survives the failure.
func pruneShowAllWorktreesRepositoryIDs(state: inout RepositoriesFeature.State) {
  var knownIDs = Set(state.repositories.map(\.id))
  knownIDs.formUnion(state.repositoryRoots.map(\.standardized.id))
  let kept = state.showAllWorktreesRepositoryIDs.filter { knownIDs.contains($0) }
  guard kept != state.showAllWorktreesRepositoryIDs else { return }
  state.$showAllWorktreesRepositoryIDs.withLock { $0 = kept }
}

func updatePendingWorktreeProgress(
  _ id: String,
  progress: WorktreeCreationProgress,
  state: inout RepositoriesFeature.State
) {
  guard let index = state.pendingWorktrees.firstIndex(where: { $0.id == id }) else {
    return
  }
  state.pendingWorktrees[index].progress = progress
}

func insertWorktree(
  _ worktree: Worktree,
  repositoryID: Repository.ID,
  state: inout RepositoriesFeature.State
) {
  guard let index = state.repositories.index(id: repositoryID) else { return }
  let repository = state.repositories[index]
  if repository.worktrees[id: worktree.id] != nil {
    return
  }
  var worktrees = repository.worktrees
  worktrees.insert(worktree, at: 0)
  state.repositories[index] = Repository(
    id: repository.id,
    location: repository.location,
    name: repository.name,
    worktrees: worktrees
  )
}

@discardableResult
func removeWorktree(
  _ worktreeID: Worktree.ID,
  repositoryID: Repository.ID,
  state: inout RepositoriesFeature.State
) -> Bool {
  guard let index = state.repositories.index(id: repositoryID) else { return false }
  let repository = state.repositories[index]
  guard repository.worktrees[id: worktreeID] != nil else { return false }
  var worktrees = repository.worktrees
  worktrees.remove(id: worktreeID)
  state.repositories[index] = Repository(
    id: repository.id,
    location: repository.location,
    name: repository.name,
    worktrees: worktrees
  )
  return true
}

/// The path Git and Prowl use for the same worktree folder, without a trailing slash.
func comparableWorktreePath(_ url: URL) -> String {
  let path = GitClient.canonicalWorktreePath(url.path(percentEncoded: false))
  return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
}

func cleanupFailedWorktree(
  repositoryID: Repository.ID,
  repositoryLocation: RepositoryLocation,
  name: String?,
  worktreeLocation: RepositoryLocation?,
  state: inout RepositoriesFeature.State
) -> FailedWorktreeCleanup {
  guard let name, !name.isEmpty, let worktreeLocation else {
    return FailedWorktreeCleanup(
      didRemoveWorktree: false,
      didUpdatePinned: false,
      didUpdateOrder: false,
      worktree: nil
    )
  }
  let location = worktreeLocation.standardized
  let worktreeID = location.id
  let knownWorktree = state.repositories[id: repositoryID]?.worktrees[id: worktreeID]
  // A known worktree on another branch belongs to another creation.
  if let knownWorktree, knownWorktree.name != name {
    return FailedWorktreeCleanup(
      didRemoveWorktree: false,
      didUpdatePinned: false,
      didUpdateOrder: false,
      worktree: nil
    )
  }
  let worktree =
    knownWorktree
    ?? Worktree(
      id: worktreeID,
      name: name,
      detail: "",
      location: location,
      repositoryLocation: repositoryLocation.standardized
    )
  let cleanup = cleanupWorktreeState(
    worktreeID,
    repositoryID: repositoryID,
    state: &state
  )
  return FailedWorktreeCleanup(
    didRemoveWorktree: cleanup.didRemoveWorktree,
    didUpdatePinned: cleanup.didUpdatePinned,
    didUpdateOrder: cleanup.didUpdateOrder,
    worktree: worktree
  )
}

struct WorktreeCleanupStateResult {
  let didRemoveWorktree: Bool
  let didUpdatePinned: Bool
  let didUpdateOrder: Bool
}

func cleanupWorktreeState(
  _ worktreeID: Worktree.ID,
  repositoryID: Repository.ID,
  state: inout RepositoriesFeature.State
) -> WorktreeCleanupStateResult {
  let didRemoveWorktree = removeWorktree(worktreeID, repositoryID: repositoryID, state: &state)
  state.pendingWorktrees.removeAll { $0.id == worktreeID }
  state.pendingSetupScriptWorktreeIDs.remove(worktreeID)
  state.pendingTerminalFocusWorktreeIDs.remove(worktreeID)
  state.archivingWorktreeIDs.remove(worktreeID)
  state.clearArchiveInspection(worktreeID)
  state.endBackgroundArchive(of: worktreeID, with: .failed(.interrupted, outputTail: []))
  state.archiveScriptProgressByWorktreeID.removeValue(forKey: worktreeID)
  state.deletingWorktreeIDs.remove(worktreeID)
  state.worktreeInfoByID.removeValue(forKey: worktreeID)
  state.forgetPullRequestRefreshHistory(of: worktreeID)
  let didUpdatePinned = state.pinnedWorktreeIDs.contains(worktreeID)
  if didUpdatePinned {
    state.pinnedWorktreeIDs.removeAll { $0 == worktreeID }
  }
  var didUpdateOrder = false
  if var order = state.worktreeOrderByRepository[repositoryID] {
    let countBefore = order.count
    order.removeAll { $0 == worktreeID }
    if order.count != countBefore {
      didUpdateOrder = true
      if order.isEmpty {
        state.worktreeOrderByRepository.removeValue(forKey: repositoryID)
      } else {
        state.worktreeOrderByRepository[repositoryID] = order
      }
    }
  }
  return WorktreeCleanupStateResult(
    didRemoveWorktree: didRemoveWorktree,
    didUpdatePinned: didUpdatePinned,
    didUpdateOrder: didUpdateOrder
  )
}

nonisolated func archiveScriptCommand(_ script: String) -> String {
  let normalized = script.replacing("\n", with: "\\n")
  return "bash -lc \(shellQuote(normalized))"
}

nonisolated func worktreeCreateCommand(
  baseDirectoryURL: URL,
  name: String,
  copyIgnored: Bool,
  copyUntracked: Bool,
  baseRef: String,
  directoryOverride: URL? = nil
) -> String {
  let baseDir = baseDirectoryURL.path(percentEncoded: false)
  var parts = ["wt", "--base-dir", baseDir, "sw"]
  if copyIgnored {
    parts.append("--copy-ignored")
  }
  if copyUntracked {
    parts.append("--copy-untracked")
  }
  if !baseRef.isEmpty {
    parts.append("--from")
    parts.append(baseRef)
  }
  if let directoryOverride {
    parts.append("--path")
    parts.append(directoryOverride.path(percentEncoded: false))
  }
  if copyIgnored || copyUntracked {
    parts.append("--verbose")
  }
  parts.append(name)
  return parts.map(shellQuote).joined(separator: " ")
}

nonisolated func shellQuote(_ value: String) -> String {
  "'\(value.replacing("'", with: "'\"'\"'"))'"
}

func updateWorktreeName(
  _ worktreeID: Worktree.ID,
  name: String,
  state: inout RepositoriesFeature.State
) {
  for index in state.repositories.indices {
    var repository = state.repositories[index]
    guard let worktreeIndex = repository.worktrees.index(id: worktreeID) else {
      continue
    }
    let worktree = repository.worktrees[worktreeIndex]
    guard worktree.name != name else {
      return
    }
    var worktrees = repository.worktrees
    worktrees[id: worktreeID] = Worktree(
      id: worktree.id,
      name: name,
      detail: worktree.detail,
      location: worktree.location,
      repositoryLocation: worktree.repositoryLocation,
      createdAt: worktree.createdAt,
      isGitCheckout: worktree.isGitCheckout
    )
    repository = Repository(
      id: repository.id,
      location: repository.location,
      name: repository.name,
      worktrees: worktrees
    )
    state.repositories[index] = repository
    return
  }
}

@discardableResult
func updateWorktreeLineChanges(
  worktreeID: Worktree.ID,
  changes: GitLineChanges,
  state: inout RepositoriesFeature.State
) -> Bool {
  var entry = state.worktreeInfoByID[worktreeID] ?? WorktreeInfoEntry()
  if changes.isEmpty {
    entry.addedLines = nil
    entry.removedLines = nil
  } else {
    entry.addedLines = changes.added
    entry.removedLines = changes.removed
  }
  entry.skippedUntrackedFileCount = changes.skippedUntrackedFileCount
  let previousEntry = state.worktreeInfoByID[worktreeID]
  if entry.isEmpty {
    guard previousEntry != nil else {
      return false
    }
    state.worktreeInfoByID.removeValue(forKey: worktreeID)
    return true
  }
  guard previousEntry != entry else {
    return false
  }
  state.worktreeInfoByID[worktreeID] = entry
  return true
}

func updateWorktreePullRequest(
  worktreeID: Worktree.ID,
  pullRequest: GithubPullRequest?,
  state: inout RepositoriesFeature.State
) {
  var entry = state.worktreeInfoByID[worktreeID] ?? WorktreeInfoEntry()
  entry.pullRequest = pullRequest
  if entry.isEmpty {
    state.worktreeInfoByID.removeValue(forKey: worktreeID)
  } else {
    state.worktreeInfoByID[worktreeID] = entry
  }
}

nonisolated func normalizedLineChanges(_ entry: WorktreeInfoEntry?) -> GitLineChanges? {
  guard let added = entry?.addedLines, let removed = entry?.removedLines else {
    return nil
  }
  return normalizedLineChanges(
    GitLineChanges(
      added: added,
      removed: removed,
      skippedUntrackedFileCount: entry?.skippedUntrackedFileCount ?? 0
    ))
}

nonisolated func normalizedLineChanges(_ changes: GitLineChanges) -> GitLineChanges? {
  changes.isEmpty ? nil : changes
}

extension RepositoriesFeature.State {
  // A worktree ID is its path, so a worktree created again at a removed one's path must start
  // without the removed worktree's refresh history.
  mutating func forgetPullRequestRefreshHistory(of worktreeID: Worktree.ID) {
    pullRequestRefreshCheckpointByWorktreeID.removeValue(forKey: worktreeID)
    pullRequestRefreshForcedWorktreeIDs.remove(worktreeID)
    for repositoryID in Array(sentPullRequestRefreshMarks.keys) {
      sentPullRequestRefreshMarks[repositoryID]?.remove(worktreeID)
    }
  }

  /// Marks the refresh in flight for `repositoryID`, or for every repository, still carries go
  /// back on the next refresh: GitHub did not answer for those branches.
  mutating func restoreUnansweredPullRequestRefreshMarks(of repositoryID: Repository.ID? = nil) {
    if let repositoryID {
      if let unanswered = sentPullRequestRefreshMarks.removeValue(forKey: repositoryID) {
        pullRequestRefreshForcedWorktreeIDs.formUnion(unanswered)
      }
      return
    }
    for unanswered in sentPullRequestRefreshMarks.values {
      pullRequestRefreshForcedWorktreeIDs.formUnion(unanswered)
    }
    sentPullRequestRefreshMarks.removeAll()
  }

  mutating func forgetPullRequestRefreshHistory(keeping worktreeIDs: Set<Worktree.ID>) {
    pullRequestRefreshCheckpointByWorktreeID = pullRequestRefreshCheckpointByWorktreeID.filter {
      worktreeIDs.contains($0.key)
    }
    pullRequestRefreshForcedWorktreeIDs.formIntersection(worktreeIDs)
    sentPullRequestRefreshMarks = sentPullRequestRefreshMarks.mapValues {
      $0.intersection(worktreeIDs)
    }
  }
}
