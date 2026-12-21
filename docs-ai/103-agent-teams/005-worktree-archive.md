# 103.005 — A1b: Archive a worktree

## Context

After [creation](004-worktree-create.md), a caller needs to close the terminals and hide
the worktree. The files and the Git branch must stay.

## Change

The experimental [archive contract](../013-prowl-cli/contracts/worktree.md) uses the same
archive script and state transitions as the app. The caller gets an error if the script
fails. Each success waits for the saved archive list and the close of all terminals.
A repeated archive gives an `already_archived` warning and skips the script.

The `worktree-archive` scenario in `App/Tests/WorktreeArchiveIntegrationTests.swift` checks
the tab target before and after the archive. A new store loads the saved archive list.
The worktree must still exist in the repository, and its ID must still fail as a tab target.
The suite also checks a script failure, a retry during a save and removal of a repository.

The protection rule is the one for `prowl close`, with one difference: an agent result
that nobody viewed in Prowl does not stop the archive. The success has an `unseen_result`
warning for it, because `prowl read` and `prowl agents wait` do not mark a result as seen.
A plain command that sends no progress can still lose its terminal. See
[013.003](../013-prowl-cli/003-worktree-command.md) for this limit and the decisions for a
repository that leaves during an archive.

A worktree that a `worktree create` still sets up is refused with `WORKTREE_BUSY`
(`creating`).
