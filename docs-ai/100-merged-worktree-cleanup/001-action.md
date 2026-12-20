# 100 — Merged Worktree Cleanup: Action Log

## Timeline

| Date | Change | Ref |
| --- | --- | --- |
| 2026-12-10 | Cleanup state, reducer, sheet, header entry points, outcome hooks in the lifecycle reducer, tests, and user docs | branch `feat/merged-worktree-cleanup` |
| 2026-12-10 | Threshold 5, tri-state Select All, full-row hit area, delete confirmation (`deleteConfirmed` / `deleteCancelled`, `isConfirmingDelete`) | branch `feat/merged-worktree-cleanup` |

## Outcome & current state (as of 2026-12-10)

- State and reducer:
  `App/Sources/Features/Repositories/Reducer/RepositoriesFeature+MergedWorktreeCleanup.swift`
  (`MergedWorktreeCleanup`, `MergedWorktreeCleanupAction`, `mergedWorktreeCleanupThreshold`,
  `State.offersMergedWorktreeCleanup(for:)`, `State.recordMergedWorktreeCleanupOutcome(_:for:)`).
- Outcome hooks:
  `App/Sources/Features/Repositories/Reducer/RepositoriesFeature+WorktreeLifecycle.swift`
  records results in `archiveWorktreeConfirmed`, `archiveWorktreeApply`, `archiveScriptFailed`,
  `deleteWorktreeConfirmed`, `worktreeDeleted`, and `deleteWorktreeFailed`. A tracked failure
  shows no alert; a tracked kept branch queues no force-delete alert.
- Sheet: `App/Sources/Features/Repositories/Views/MergedWorktreeCleanupView.swift`, presented
  from `App/Sources/App/ContentView.swift`. It reuses `WorktreeRowChangeCountView` (now
  internal in `WorktreeRow.swift`) and `PullRequestBadgeView`.
- Entry points: `App/Sources/Features/Repositories/Views/RepositorySectionView.swift` (hover
  icon right of `…`, and an item in the shared header menu).
- `AppFeature+Support.swift` treats the open sheet as a blocking presentation for the rename
  prompt.
- Tests: `App/Tests/MergedWorktreeCleanupTests.swift` (threshold, preselection, delete
  confirmation and cancel, batch delete with mixed results, batch archive, skipped items,
  fallback to alerts after dismiss).
- Select All uses `Toggle(sources:isOn:)` over one binding per item. A standalone check on
  macOS 27 showed that a click on the mixed state sets every source to true, and a click on
  the checked state sets every source to false; each source gets its own
  `itemSelectionChanged`. A row label with `.frame(maxWidth: .infinity)` and
  `.contentShape(.rect)` takes clicks on its empty space.
- User docs: `docs/components/repositories-and-worktrees.md` → "Cleaning up merged worktrees".

## Deviations from plan

None known.

## Open questions

- The sheet was not checked visually in a running Debug app in this change.
- Concurrent `git worktree remove` calls on one repository follow the existing batch-delete
  behavior; a large batch may show git lock errors as per-row failures. Since
  2026-12-20 at most four local removals run at once ([003](003-bulk-delete-stall.md)).
