# 100.003 — Bulk Delete Stall

## Context

The check of [002](002-lossless-selection.md) lets the sheet select many more worktrees at once.
The first real use on 2026-12-20 deleted 55 `agent-cluster` worktrees. The rows stayed at
"deleting…" for 4 minutes, and some deletes then reported "Bad file descriptor" for
`git branch -d`.

The log and a process sample showed one cause with several amplifiers:

- `WorktreeInfoWatcherManager.setWorktrees` sent `.filesChanged` for every worktree that it
  already knew, on each change of the worktree list. Each finished delete changes the list, so
  27 deletes caused 1758 reads of line changes in all repositories within 10 seconds.
- Each read starts at least two git processes, and nothing limited the reads. All 16 threads of
  the cooperative pool were in `posix_spawn`, so the other deletes could not continue.
- Each finished delete started a reload of all repositories and cancelled the one before it.
- The relocated worktree folders were deleted on the same thread pool.
- `posix_spawn_file_actions_adddup2` returns `EBADF` for a descriptor of 10240 (`OPEN_MAX`) or
  higher. Ghostty raises the descriptor limit of the process above that value. This is the
  probable source of the error: 81 launches failed in the same second, but the descriptor count
  at that time is not known.

## Change

- **A list update refreshes only what changed.** `setWorktrees` reads line changes for the
  initial load, for new worktrees (deferred, as before), and for a worktree whose value changed.
  The other triggers of [037](../037-line-diff-tracking/000-plan.md) are unchanged: file events,
  HEAD changes, selection, app activation, and the safety refresh.
- **Reads of line changes have four slots.** `GitLineChangesReader` gives all local reads one
  limit. Requests for a worktree whose read waits for a slot share that read.
- **A worktree that is being deleted gets no read.**
- **Local removals have four slots.** The limit covers `removeWorktree` and `deleteLocalBranch`.
  Remote hosts have their own command limit.
- **One reload for a batch.** The reload runs when no delete is in flight. A failed delete can be
  the last result of a batch, so it reloads too. Each finished delete still cancels a load in
  flight, because a load from before the delete would put the row back. An open of repositories is
  not cancelled: it reloads when it ends, as before.
- **Relocated folders are deleted on a serial utility queue**, not on the cooperative pool.

### Alternatives

- **One limit for all git processes.** A long clone or fetch would hold a slot, and removals
  would still wait behind line counts.
- **One bulk action for the batch.** The sheet, the sidebar selection, and the automatic delete
  of archived worktrees share the per-worktree action and its result handling. The limits fix all
  three without a second path.

## Result

A probe with real repositories (55 and 25 linked worktrees, 1500 files each) deleted 50
worktrees with their branches, with the live git client and watcher:

| | Before | After |
| --- | --- | --- |
| Time until no row is deleting | 58.7 s (1 delete failed) | 3.4 s |
| Reads of line changes caused by the batch | 2767 | 0 |
| Repository loads (2 repositories) | 100 | 4 |

## Current state

- `App/Sources/Support/ConcurrencyLimiter.swift`, `App/Sources/Clients/Git/GitLineChangesReader.swift`
- `localRemovalLimiter` in `App/Sources/Clients/Repositories/GitClientDependency.swift`
- `worktreeTrashQueue` in `App/Sources/Clients/Git/GitClient.swift`
- `reloadAfterLastDelete(state:)` in `RepositoriesFeature+WorktreeLifecycle.swift`
- Tests: `WorktreeInfoWatcherManagerTests`, `MergedWorktreeCleanupTests`,
  `RepositoriesFeatureTests`, `GitLineChangesReaderTests`, `ConcurrencyLimiterTests`

## Refs

- PR #1250 (branch `fix/bulk-worktree-delete-stall`)
