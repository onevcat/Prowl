# 103.030 — B13a: A Mission protects its worktree

## Rule

An archive can run a script before it closes the terminals. A delete can remove files before
it removes the row. Check the Mission **before** either operation starts. Checking the row at
selection time is not enough: a Mission can start while the person reads a confirmation.

- When the pull request merges, skip the automatic action. Do not save a request to run later.
- For a manual operation, show the Missions and their open children. The person can close them
  from the app, children first. This closes their panes, not the worktree. To archive or delete
  the worktree, the person must make a new request. Only when no work is open except finished results does the
  same button continue ([050](050-old-results.md)). The dialog and its close are in [035](035-close-and-reopen.md).
- `worktree archive` reports `WORKTREE_BUSY` with `reason: mission` and the Mission IDs, even
  with `--force`. That flag can override a terminal warning, not the worktree guard. No command
  closes a Mission that has open work.

## When Prowl cannot check the store

An instance with the store always checks it, even with Missions off. If a query fails, no
cleanup proceeds. At launch, `AgentDispatchStore` distinguishes two ways to lose the store:

- **Another instance owns the data.** Only that instance can check and close its Missions.
  Regardless of the switch, skip automatic cleanup and refuse the app and CLI requests.
  Tell the person to use the other instance. Debug and Release can share a data directory.
- **Prowl could not open the store and Missions are on.** Refuse cleanup. Ask the person to
  repair the storage and restart Prowl.
- **Prowl could not open the store and Missions are off.** Keep the normal manual archive and
  delete paths in the app, including their existing confirmations. A person can still clean
  up a worktree even if unrelated storage is broken. The app cannot identify a Mission left
  by an earlier launch in this case. Do not extend that exception to unattended requests.

With no store, the CLI always returns `WORKTREE_ARCHIVE_FAILED`, even with `--force`.
Automatic cleanup always skips the worktree, including archive and delete on merge and both
the initial and later passes over expired archives. A change to the retention period is not
confirmation to remove an individual worktree.

## Ordering

Registration and the start of cleanup run on the main actor. Neither suspends between its last
check and the change of state. The Mission reservation counts before its lead has a pane. The
archive reservation includes the path without a script and stays until `archiveWorktreeApply`.
An archived worktree cannot start a Mission. A failed script releases the reservation.

The path is a lookup key, not proof of identity. See [029](029-b1a-mission-core.md). A member can
change branches. It cannot resume on a replacement folder at the old path, even on the same
branch. An unknown creation date is not evidence of a match.

B3a owns ordinary close and reopen. [B13b](049-automatic-worktree-cleanup.md) checks a blocked merge after the last close.

## Experiment switch

The K4 setting ships separately from the guard in #1340.
In **Settings > Advanced > Experiments**, **Enable Missions** is off by default. The text
says: “Open Missions keep their worktrees even if you turn this off.” and “Requires app
restart.” The preference is local to this app, not a repository or a synced setting. The app
reads it once at launch. In Debug builds only, `PROWL_MISSIONS=1` overrides it for the
acceptance runner. If set to another value, the variable turns the experiment off in Debug.
The disabled error then tells the caller to unset the variable before restarting Prowl.
Release builds ignore the variable. The store rules above still apply.

## Verification

Run `make acceptance ACCEPTANCE_ARGS="--scenario merged-while-working --all"`. Each run uses a
private copy of the app. Two worktrees receive a merged pull request in one response from a local
`gh` substitute. The control worktree must be archived or deleted. The worktree with the Mission
must keep its files and its status, and its archive script must not run. A missing refresh fails
the test. The substitute needs neither a Git remote nor a GitHub account.

`WorktreeArchiveIntegrationTests` also checks the reverse order, a change during confirmation,
and the mixed cleanup list. `MissionStoreTests` checks a replacement directory at the same path.
