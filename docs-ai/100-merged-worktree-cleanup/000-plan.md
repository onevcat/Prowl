# 100 — Merged Worktree Cleanup: Plan

| | |
| --- | --- |
| **Status** | Implemented |
| **Anchor date** | 2026-12-10 |
| **Primary PRs** | (fill in) |
| **Related** | `docs/components/repositories-and-worktrees.md` |

## Background

A repository that runs many agents in parallel collects worktrees fast. Most of them belong
to pull requests that are already merged, but the sidebar offers archive and delete only per
row (or for a multi-selection that the user builds by hand). Cleaning up twenty merged
worktrees means finding each merged row, checking that it has no local changes, and removing
it one by one.

## Goals

- A **Clean Up Merged Worktrees…** entry on the repository header when the repository shows
  more than 5 worktrees (`mergedWorktreeCleanupThreshold`; the count includes the main
  worktree, as the sidebar shows it): an icon button right of the
  hover `…` menu, and an item in the shared header menu (hover `…` and right-click).
- One sheet that lists every worktree of the repository that the sidebar shows, except the
  main worktree, in sidebar order. Each row shows the branch name, PR number and merged
  state, uncommitted line counts, and the worktree path.
- The sheet selects the worktrees that are safe to remove. The user can add or remove any
  row, then **Archive N** or **Delete N** the selection, or cancel.
- After the batch, the same sheet reports the result of each selected worktree (done, branch
  kept, failed with the git error, skipped) and a summary line. The sidebar updates through
  the existing reducer flows.

### Non-goals

- No new git operation: archive and delete keep their current behavior.
- No force deletion of branches from the sheet.
- No cleanup across repositories.

## Design / Approach

- `MergedWorktreeCleanup` (state) in
  `App/Sources/Features/Repositories/Reducer/RepositoriesFeature+MergedWorktreeCleanup.swift`:
  a snapshot of `Item`s (name, path, PR number/state, merged flag, pin flag,
  `LineChangeBadgePresentation?`, `isSelected`, `outcome`), the delete-branch choice, and a
  `Phase` (`selecting` → `running(op)` → `finished(op)`). `RepositoriesFeature.State` holds it
  as `mergedWorktreeCleanup`; `MergedWorktreeCleanupAction` drives it.
- **Safe to remove** (replaced on 2026-12-17 by the removal-risk check of
  [002](002-lossless-selection.md)) = merged (`isWorktreeMerged`) **and** no uncommitted
  changes **and** not pinned. `removeWorktree` runs `git worktree remove --force`, so a dirty worktree loses its
  changes; a pin is an explicit "keep". Those rows are listed but not preselected.
- **Execution reuses the lifecycle actions.** Archive sends `archiveWorktreeConfirmed` (which
  runs the archive script and shows its row progress); delete sends `deleteWorktreeConfirmed`
  with the sheet's branch choice. Selection hand-off, persistence, and reload stay in one place.
- **Result tracking:** `State.recordMergedWorktreeCleanupOutcome(_:for:)` is called where the
  lifecycle reducer settles a worktree (`archiveWorktreeApply`, `archiveScriptFailed`,
  `worktreeDeleted`, `deleteWorktreeFailed`, and the early-return guards). It returns true
  when the running cleanup tracks the worktree; the caller then skips its alert. A branch
  that `git branch -d` refuses becomes `deletedKeepingBranch` instead of a queued
  force-delete alert. The phase becomes `finished` when every selected item has an outcome.
- View: `App/Sources/Features/Repositories/Views/MergedWorktreeCleanupView.swift`, presented
  as a sheet from `ContentView`. Entry points in `RepositorySectionView`.

## Alternatives & decisions

- **Own effects that call `RepositoryHost` directly** — gives a clean per-batch result, but
  copies the archive-script runner and the delete/branch logic. Rejected: hooks at the
  settle points are a few lines and keep one implementation of each operation.
- **Preselect every merged worktree** — matches the sidebar label, but would discard
  uncommitted changes on delete. Rejected for the dirty/pinned exclusion above; the counts
  stay visible so the user can opt in.
- **Ask to force delete kept branches** — the single-delete flow does, but a batch of
  squash-merged PRs would queue one alert per branch. The report lists kept branches instead.
- **Closing the sheet mid-run** is allowed; untracked results then fall back to the usual
  alerts.

## Amendments

- 2026-12-10: The threshold is 5 instead of 10. The sheet adds a tri-state **Select All**
  (mixed → all, all → none) and a full-width hit area for each row. **Delete N…** now opens a
  last confirmation in the style of the single delete dialog, and the delete-branch toggle
  moved from the sheet into that confirmation, because only delete uses it.
- Updated 2026-12-17: The sheet selects worktrees by a git check for removal risks (unpushed
  commits, uncommitted files, submodule state) instead of the merged PR state, and lists the
  risks of each worktree that it does not select. This replaces the "Safe to remove" rule in
  Design / Approach — see [002-lossless-selection.md](002-lossless-selection.md)
- Updated 2026-12-20: A large batch delete stalled the app. Line-change reads and local removals
  now have a limit, a list update refreshes only the worktrees that changed, and a batch reloads
  once — see [003-bulk-delete-stall.md](003-bulk-delete-stall.md)
