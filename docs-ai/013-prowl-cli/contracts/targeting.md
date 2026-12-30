# Prowl CLI Targeting Contract

> Normative target-language contract. Command contracts link here rather than redefining resolution rules.

## References

```text
GenericTarget ::= PaneUUID | TabUUID | PaneHandle | TabHandle | WorktreeRef
PaneHandle    ::= "p" PositiveInteger
TabHandle     ::= "t" PositiveInteger
WorktreeRef   ::= worktree id | name | path
```

- A worktree path matches with or without its trailing slash. `create tab`,
  `worktree create`, `worktree archive` and `worktree list` also resolve `.`, `..`, `./…` and `../…` against
  the current directory.
- UUIDs are the canonical JSON and cross-process automation identity.
- `pN` / `tN` are current-process interaction handles. They are globally monotonic,
  never reused by a running Prowl process, and invalid after restart or target close.
- Bare `N` is only a typed `--pane N` / `--tab N` handle. In generic positions it
  remains a worktree reference.
- Generic `pN` resolves only as a pane and generic `tN` resolves only as a tab. A
  stale prefixed handle fails with `TARGET_NOT_FOUND`; it never falls back to a
  worktree named `pN` or `tN`. Use `--worktree p12` for that worktree.

## Generic resolution

Generic target positions are `--target` and the target-first positional forms of
`focus`, `read`, `send`, `key`, and `handoff`.

1. `pN` resolves as a pane handle.
2. `tN` resolves as a tab handle.
3. A UUID resolves pane first, then tab.
4. Any other spelling resolves as a worktree id, name, or path.

Typed selectors remain mutually exclusive:

```text
--target <GenericTarget>
--worktree <WorktreeRef>
--tab <TabUUID|tN|N>
--pane <PaneUUID|pN|N>
```

A positional target and any selector flag are mutually exclusive and fail with
`INVALID_ARGUMENT`; flags never silently override a positional target.

## No-target behavior

- `focus`, `read`, `send`, `key`, and legacy `tab create` retain current UI-focus
  fallback for interactive use.
- `handoff` defaults to the pane that spawned the CLI process, never UI focus.
- `agents read` always requires a pane argument.
- `create tab` defaults to the worktree of the pane that spawned the CLI process, never UI focus.
- `close` always requires an explicit target.

Automation should use UUIDs or an explicit same-session `pN`/`tN` target; it must
not rely on a focus fallback.

## Typed lifecycle targeting

Lifecycle commands intentionally do not use generic worktree projection:

```text
create tab [<WorktreeRef>] [--profile <name|uuid> [--prompt -] [--background]]
create tab --worktree <WorktreeRef> [--profile <name|uuid> [--prompt -] [--background]]
create pane <PaneUUID|pN> --direction <direction> [--profile <name|uuid> [--prompt -] [--background]]
create pane --pane <PaneUUID|pN> --direction <direction> [--profile <name|uuid> [--prompt -] [--background]]
close <PaneUUID|TabUUID|pN|tN> | --pane <PaneUUID|pN|N> | --tab <TabUUID|tN|N>
```

`create pane` requires `--direction right|left|up|down`; it resolves its anchor
directly and rejects `--target`, `--worktree`, `--tab`, bare-number anchors, and
mixed positional/flag targeting. Profile launch does not change selector resolution:
foreground placement selects only after the explicit target is resolved and creation
succeeds; `--background` preserves current selection. `close` rejects `--target`, `--worktree`,
bare-number positionals, UI-focus fallback, and mixed positional/flag targeting.

## Mission boundaries

When the caller or the target pane is a member of a Mission, the app checks the command before
it has an effect. A refused command returns `MISSION_BOUNDARY` in the common error envelope of
that command. The message names the command to use instead.

| Command | Refused |
| --- | --- |
| `send`, `key`, `agents.input` | From an agent to a member; from a member to any agent, or to a shell pane that it did not make |
| `agents dispatch` | From an agent to a member; from a member to any agent |
| `message`, `message --ask` | Between a member and an agent that is not in the same Mission. A lead and its parent use `mission report` and `mission reply` |
| `create --profile`, `agents resume` | From a member |
| `close`, `tab close`, `pane close` | From an agent, when a pane that closes is a member and the agent did not make that pane |
| `task move` | From a member, when the destination is not in the same Mission; from another agent to a member |
| `mission report` | From each caller but the lead itself |
| `mission reply` | From each agent but the parent of the Mission that asks. With `--from-person`, see [the contract](mission.md) |
| `agents dispatch-abandon` | When a member holds or gave the task: from each agent but the giver |
| `workflow run` | With the pane of a member as the source or as a role, from another agent; from a member, with a source that is not its current pane, or with an open pane as a role that it did not make |
| `workflow deliver --run --step` | For a run of a member, from an agent that is not in the pane of the role |
| `workflow cancel` | For a run of a member, from an agent that did not start it |
| Each command of this table, `task` (all actions but `read`), `mission start`, `assign`, `dismiss` and `report`, and `agents dispatch-complete` | From a pane that a member made. It has the limits of the member and none of its authority |

A pane that a member made is a part of the Mission, also when it holds only a shell. The agent that
started a member did not make its pane in this sense.
The person is never refused here: the connection of Remote Mirror, or the CLI in a Prowl pane
that has no agent and that no agent made. A caller that Prowl cannot identify is not the person
and does not reach a member. If the app cannot read its Mission records, it refuses the commands
of the table for each caller but Remote Mirror. With no member on either side, nothing changes.
See [103.031](../../103-agent-teams/031-mission-boundaries.md).

## Repository targeting

`worktree create <repository>` takes a repository reference, not a `GenericTarget`:

```text
RepositoryRef ::= repository id | path | name | WorktreeRef of one of its worktrees
```

An id or path match wins over a name match, and the matches are merged by repository: none
is `TARGET_NOT_FOUND`, more than one is `TARGET_NOT_UNIQUE` with the candidate ids. A remote
folder is `alias:/path`; a bare path matches local folders only. A name in a local and in a
remote repository is ambiguous here: the local preference of `create tab` does not apply.
The command has no focus fallback and no caller default. See [worktree.md](worktree.md).

`worktree archive <worktree>` takes a `WorktreeRef` with the same rules (an id or path
match before a name, `alias:/path` for a remote folder, no local preference). The matches
are not merged by repository: a name in two worktrees is `TARGET_NOT_UNIQUE` with the
candidate ids. It has no focus fallback and no caller default either, so a caller never
archives the worktree of its own pane without naming it.

`worktree list [<repository>]` takes an optional `RepositoryRef` with the rules of
`worktree create`. Without it, the command lists each loaded Git repository: it has no
focus fallback and no caller default.
