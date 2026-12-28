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

## Experiment switch

Only Debug builds accept `PROWL_MISSIONS=1`. Release builds ignore the variable and do not
read a saved preference. The root help does not list `mission`. An open Mission still protects
its worktree even if the switch is off. The setting, root help and user documentation move to
a separate PR for the person to decide on at K4. The guard does not depend on that decision.

## Verification

Run `make acceptance ACCEPTANCE_ARGS="--scenario merged-while-working --all"`. Each run uses a
private copy of the app. Two worktrees receive a merged pull request in one response from a local
`gh` substitute. The control worktree must be archived or deleted. The worktree with the Mission
must keep its files and its status, and its archive script must not run. A missing refresh fails
the test. The substitute needs neither a Git remote nor a GitHub account.

`WorktreeArchiveIntegrationTests` also checks the reverse order, a change during confirmation,
and the mixed cleanup list. `MissionStoreTests` checks a replacement directory at the same path.
