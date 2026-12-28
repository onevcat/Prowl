# 103.030 — B13a: A Mission protects its worktree

## Rule

An archive can run a script before it closes the terminals. A delete can remove files before
it removes the row. Check the Mission **before** either operation starts. Checking the row at
selection time is not enough: a Mission can start while the person reads a confirmation.

- When the pull request merges, skip the automatic action. Do not save a request to run later.
- For a manual operation, show the Missions and their open children. The person can close them
  from the app, children first. This closes their panes, not the worktree. To archive or delete
  the worktree, the person must make a new request. A change to the list of Missions or their pane IDs needs a new confirmation.
- `worktree archive` reports `WORKTREE_BUSY` with `reason: mission` and the Mission IDs, even
  with `--force`. That flag can override a terminal warning, not the worktree guard. There is
  no CLI equivalent of the close action in the dialog.

## Ordering

Registration and the start of cleanup run on the main actor. Neither suspends between its last
check and the change of state. The Mission reservation counts before its lead has a pane. The
archive reservation includes the path without a script and stays until `archiveWorktreeApply`.
An archived worktree cannot start a Mission. A failed script releases the reservation.

The path is a lookup key, not proof of identity. See [029](029-b1a-mission-core.md). A member can
change branches. It cannot resume on a replacement folder at the old path, even on the same
branch. An unknown creation date is not evidence of a match.

B3a owns ordinary close and reopen. B13b makes a new cleanup decision after the last close.
