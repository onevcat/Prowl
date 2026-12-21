# 103.013 — A1c: List the worktrees of a repository

## Context

An orchestrating agent must find each worktree of a repository, also one without a pane.
`prowl list` shows only worktrees with a pane, so a worktree that has no tab, or that
`git worktree add` made outside Prowl, was not visible to the agent.

## Change

The experimental [list contract](../013-prowl-cli/contracts/worktree.md) adds
`prowl worktree list [<repository>] [--include-archived]`. Without a repository, it lists
each loaded Git repository; plain folders and workspaces are left out. A repository
reference has the rules of `worktree create`. The order is that of the sidebar: the main
worktree, the pinned ones, then the others. Archived worktrees are left out, as in the
sidebar; with `--include-archived` they come last in their repository, the oldest archive
first, with `archived_at`. A pending creation is not listed.

The command only reads the loaded state: it sends no action and starts no load. A change
outside Prowl shows after the next load: about 2 seconds after the change for a local
repository, and after the next poll for a remote one. `--refresh` was left out, because a
load that a caller can wait for needs a load generation in the reducer.

`App/Tests/WorktreeListIntegrationTests.swift` runs `git worktree add` outside Prowl,
sends `.repositoryWorktreesChanged` as the registry monitor does, and finds the worktree
in the list. After an archive, the worktree is in the list only with `--include-archived`.

See [013.003](../013-prowl-cli/003-worktree-command.md) for the decisions and the follow-up.
