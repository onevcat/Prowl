# 103.004 — A1a: Create a worktree

## Context

The [protocol spike](002-protocol-spike.md) split worktree control into two changes.
A caller needs a stable target for a new tab without a change to the selection on the Mac.

## Change

The experimental [create contract](../013-prowl-cli/contracts/worktree.md) uses the creation
path of the app. Success requires a loaded worktree and its first tab. This keeps the setup
script on that tab. A failed fetch gives a warning. A failure after Git made the worktree
reports its path so the caller can avoid a second creation. A failure answers after its
cleanup. The attempt makes its branch first with `git branch`, which refuses a name that
exists, so the cleanup deletes only a branch that the attempt proved it made; a branch that
it cannot delete safely stays, and the error names it (`details.kept_branch`). A load or a remote poll that
read the worktrees before the creation ended is not applied. A caller that can stop early
passes `--branch` and looks for that branch in `prowl list` before it tries again.

The `worktree-create` scenario in `App/Tests/WorktreeCreateIntegrationTests.swift` uses Git
and the repositories reducer. It resolves the returned ID for tab creation through a
symbolic link and after a reload. The suite also checks errors and the end of the Git output.
The handler tests control when the first tab opens.

See [013.003](../013-prowl-cli/003-worktree-command.md) for the decisions and limits,
including the effect of a concurrent refresh of a remote repository.
