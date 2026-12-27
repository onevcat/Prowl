# Prowl CLI Input Contract

This document owns argv/stdin grammar. Shared target semantics live in
[targeting.md](targeting.md); JSON response contracts live in the command documents
and the executable [schema bundle](schema.md).

## Root grammar

```text
prowl [path]
prowl open [path]
prowl list | agents [read|signal|dispatch|dispatch-complete|dispatch-abandon|wait|resume] | task read|done|fail | message | profiles | projects | folders | worktree | skills | focus | canvas | read | send | key | handoff | create | close
```

Bare path forms (`/`, `./`, `../`, `~/`, `file://`, `.`, `..`) enter `open`.
`--` stops option parsing. `--json` and `--no-color` are leaf-command output
options; JSON stdout always contains exactly one response envelope when parsing
succeeds.

## Shared target rules

- Generic target positions use `GenericTarget` from [targeting.md](targeting.md).
  Prefixed `pN`/`tN` handles work in `--target` and positional auto-targets.
- Typed selectors are mutually exclusive. A positional target plus selector flag is
  `INVALID_ARGUMENT`; no selector silently overrides another.
- `send` and `key` retain count-sensitive positional grammar:

| Command | 0 args | 1 arg | 2 args |
| --- | --- | --- | --- |
| `send` | stdin → focused pane | text → focused pane | target + text |
| `key` | invalid | token → focused pane | target + token |

`send p12` remains text to the focused pane. Use `send p12 'text'`, or stdin with
`--target p12`, for a target-first send.

## Lifecycle grammar

```bash
prowl create tab [<worktree>] [--path <directory>] [--profile <name|uuid> [--prompt -] [--background]]
prowl create tab --worktree <worktree> [--path <directory>] [--profile <name|uuid> [--prompt -] [--background]]
prowl create pane <pN|pane-uuid> --direction <right|left|up|down> [--profile <name|uuid> [--prompt -] [--background]]
prowl create pane --pane <pN|pane-uuid> --direction <right|left|up|down> [--profile <name|uuid> [--prompt -] [--background]]
prowl profiles list
prowl profiles runtimes
prowl profiles add (--runtime <runtime> --name <name> | --duplicate-of <profile-uuid> --source-revision <revision>) [fields]
prowl profiles update <profile-uuid> --base-revision <revision> [fields]
prowl projects suggest
prowl projects resolve <path>
prowl projects add <path> [--expected-root <root>]
prowl folders list [path]
prowl worktree create <repository> [--branch <name>] [--base <ref>] [--fetch]
prowl worktree archive <worktree> [--force]
prowl worktree list [<repository>] [--include-archived]
prowl close <pN|tN|uuid> [--force]
prowl close --pane <uuid|pN|N> [--force]
prowl close --tab <uuid|tN|N> [--force]
```

`create tab` accepts a worktree-only target and defaults to the worktree of the caller's
pane. `create pane` requires a pane-only
anchor and explicit direction; it rejects `--target`, `--worktree`, `--tab`, bare
numbers, and focus fallback. `--prompt` accepts only `-`, reads non-empty UTF-8 piped
stdin up to 256 KiB, rejects an interactive terminal and NUL bytes, and requires `--profile`;
`--background` also requires `--profile`. `profiles list` and `profiles runtimes`
are read-only global snapshots and accept no target. `profiles add` and `profiles update`
take a Profile by UUID only, never by name, and the fields `--name`, `--model`,
`--reasoning-effort`, `--execution-mode` and `--confirm-unrestricted`; see
[profiles.md](profiles.md). `projects` and `folders` accept no target. Their path is a
folder on the Mac: the CLI sends an absolute path as typed and resolves a relative path
against the current directory; see [projects.md](projects.md). `worktree create` requires
one repository reference (a repository or one of its worktrees, by id, path or name) and
never falls back to focus or to the caller's pane. The CLI resolves only `.`, `..`, `./…`
and `../…` against the current directory, and sends any other spelling as typed. `--base`
takes one value; a value that starts with `-` needs the `--base=<ref>` form, and the app
refuses such a ref with `BASE_REF_NOT_FOUND` before git gets it. Empty values are `INVALID_ARGUMENT`.
`worktree archive` requires one worktree reference (id, path or name) with the same rule for
`.` and `..`, and never falls back to focus or to the caller's pane. `--force` lets the
archive close terminal work that Prowl protects, as for `close`; without it such a worktree
is refused. `worktree list` takes an optional repository reference with the rules of
`worktree create`; without it, the command lists each loaded Git repository. A blank
reference is `INVALID_ARGUMENT`. See [worktree.md](worktree.md). `close` requires a
pane-or-tab-only target and rejects `--target`, `--worktree`, bare-number positions, and
focus fallback. See
[create.md](create.md) and [close.md](close.md).

`tab create`, `tab close`, and `pane close` remain deprecated aliases for one
shipped release. They keep their legacy parser/transport behavior while emitting a
stderr warning; new automation must use the lifecycle grammar above.

## Local skills grammar

```bash
prowl skills list
prowl skills install [<skill>...] [--target <id>]... [--scope user|project] [--path <dir>] [--profile <id|name>]...
prowl skills uninstall [<skill>...] [--target <id>]... [--scope user|project] [--path <dir>] [--profile <id|name>]...
prowl skills path <skill>
```

`skills` is local-only: it resolves the bundle beside the executable (or `PROWL_SKILLS_DIR`)
and never opens the socket. `--target` and `--profile` are repeatable; `--path` requires `--scope project`
(`INVALID_ARGUMENT`); `--profile` requires user scope (`INVALID_ARGUMENT`); `path` requires
exactly one skill id. See [skills.md](skills.md).

## Agent signal grammar

```bash
prowl agents signal <turn-ended|needs-input|session-start|session-end|progress>
                    [--progress <0...100>] [--session <id>]
                    [--origin <claimed-origin>] [--detail <text>]
```

`--progress` is valid only with `progress`; omitting it means indeterminate progress.
Session/origin are at most 256 UTF-8 bytes and detail is at most 32768. All are non-empty
and control-free when present. Parser and handler enforce the same shared validation.
See [agents-signal.md](agents-signal.md).

## Agent dispatch grammar

```bash
prowl agents dispatch <pN|pane-uuid> --prompt - [--on-draft <refuse|replace|discard>]
prowl task read <id>
prowl task done|fail <id> --assignment <n> --summary <text>
prowl agents dispatch-complete --outcome <succeeded|failed> --summary <text>
prowl agents dispatch-abandon --dispatch <id> --reason <text>
prowl agents wait --dispatch <id> [--timeout <1...600>] [--include-screen <1...200>]
prowl agents wait <pN|pane-uuid> --until <idle|blocked|changed|exit> [--timeout <1...600>]
                  [--min-confidence <auto|exact|high|heuristic>] [--include-screen <1...200>]
prowl agents resume <agent-id> [--timeout <1...300>]
```

`agents dispatch` requires a pane-only target and `--prompt -`: the prompt is piped UTF-8
stdin up to 256 KiB, CRLF-normalized, trailing newlines dropped, non-empty, and free of
control characters other than newline and tab. `--on-draft` defaults to `refuse`; only
`replace` or `discard` is sent on the wire (`on_draft`). `dispatch-complete` takes no id; it forwards
a launch-scoped `PROWL_DISPATCH_ID` only when present. See [agents-wait.md](agents-wait.md).
`agents resume` takes the `agent_id` of a record or a unique prefix of it (`agent_id`, `timeout_seconds` on the wire;
the timeout defaults to 30). See [agents.md](agents.md#resume).

## Message grammar (experimental)

```bash
prowl message <pN|pane-uuid> --text -
```

`message` requires a pane-only target and `--text -`: the body is piped UTF-8 stdin, trailing
line breaks dropped, non-empty, at most 4,000 characters, and free of control characters other
than line breaks and tab. See [message.md](message.md).

## Canvas grammar

```text
prowl canvas show | hide | status
prowl canvas layout <arrange|organize|tile> [--show]
prowl canvas fit [--show]
```

`layout` takes exactly one positional layout name. `--show` is accepted only by `layout` and
`fit`. See [canvas.md](canvas.md).

## Command-specific exceptions

- `agents read <pN|pane-uuid>` is a pane-only semantic snapshot, no selectors or
  focus fallback.
- `agents dispatch <pN|pane-uuid>` is pane-only as well; it never falls back to focus.
- `message <pN|pane-uuid>` is pane-only as well; it never falls back to focus.
- `agents signal` accepts no selector. Its source is the caller pane resolved from the
  socket peer process ancestry, never UI focus or `PROWL_PANE_ID`.
- `handoff` defaults to the calling pane, not UI focus.
- `list`, `agents`, and `profiles list` are global discovery commands with no target selector.
- `worktree create` takes a repository reference in place of a target selector, and
  `worktree archive` takes a worktree reference. Neither has a focus fallback.
  `worktree list` takes an optional repository reference; without it, it lists each
  loaded Git repository, not the repository of the caller's pane.
- `canvas` accepts no target selector: Canvas shows every open tab.
- `skills` accepts no target selector and never contacts the app; it acts on the local
  filesystem only.
- `open` consumes a path rather than a target.

## Transport request model

The CLI sends one typed `CommandEnvelope` over the local socket. Command spelling is
owned by `ProwlCLI` ArgumentParser declarations; target state resolution remains
app-side. Parser and handler both enforce destructive lifecycle constraints so a
malformed direct socket request cannot gain a focus fallback.
