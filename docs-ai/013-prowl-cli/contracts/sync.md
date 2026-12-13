# `prowl sync` Contract

## Status

Current version: `prowl.cli.sync.v1`. Design: [102-config-sync-command](../../102-config-sync-command/000-plan.md).

`sync` connects `~/.prowl/config/` to a backend and moves changes between Macs. The whole
command group is **local-only**: it never opens the CLI socket and works with Prowl closed.
Every response uses `command: "sync"` and one closed `data` object discriminated by `action`.
This version has `setup`, `status` and `disconnect`; `pull`, `push`, `sync` and `abort` come
in a later slice of 102.

## Input

```bash
prowl sync setup git <remote-url> [--branch <name>] [--merge | --replace-local] [--dry-run] [--json]
prowl sync setup git --create <repo-name> [--merge | --replace-local] [--dry-run] [--json]
prowl sync status [--json]
prowl sync disconnect [--dry-run] [--json]
```

- A remote URL and `--create` cannot be used together; `--merge` and `--replace-local` cannot
  be used together (`INVALID_ARGUMENT`).
- The data root is `$HOME/.prowl`. A Debug build of the CLI reads an absolute
  `PROWL_DEBUG_DATA_DIRECTORY` first, as the Debug app does; a release build ignores it.

## Output

### `status`

`data`: `action: "status"`, `state` (`not_set_up` | `not_connected` | `connected`),
`config_path`, `unmerged_paths[]`, `changed_paths[]`, `file_count`, `warnings[]`, and when they
apply: `backend` (`git`), `branch`, `origin` (credentials removed), `git_operation` (`merge` |
`rebase` | `cherry_pick` | `revert` | `bisect`), `pending` (`first_push` | `first_merge`),
`remote`, `pending_conflict`, `last_run`.

- `not_set_up` and `not_connected` use no network.
- `remote`: `state` (`reachable` | `unreachable` | `no_origin`), `error_code`, `branch_exists`,
  `ahead`, `behind`, `visibility` (`private` | `internal` | `public` | `unknown`). A remote that
  cannot be reached is a successful `status` with `remote.state: "unreachable"`.
- A connected `status` fetches the remote branch into `refs/prowl-sync/remote/<branch>` only
  (no tags, no `FETCH_HEAD`, no `refs/remotes/*`).

### `setup`

`data`: `action: "setup"`, `dry_run`, `config_path`, `remote` (credentials removed), `branch`,
`remote_empty`, `visibility`, `row` (`clone` | `initialize` | `commit`), `choice` (`none` |
`merge` | `replace`), `creates_repository`, `steps[]` (text), `warnings[]`.

### `disconnect`

`data`: `action: "disconnect"`, `dry_run`, `config_path`, `removed` (`sync.json` existed).

### Warnings

`warnings[]` items have `code`, `message` and optional `path`: `LINKED_CONTENT` (a link inside
`config/`), `EMBEDDED_REPOSITORY` (a folder with its own repository, or a gitlink: Git stores only its
commit), `UNEXPECTED_BRANCH`, `PUSH_URL_UNSUPPORTED`, `VISIBILITY_UNKNOWN`.

## Errors

`SYNC_FAILED` (a file operation failed), `SYNC_BUSY`, `SYNC_STATE_UNREADABLE`, `GIT_NOT_FOUND`, `GIT_FAILED`, `GH_NOT_FOUND`, `GH_FAILED`,
`SYNC_TIMED_OUT`, `CONFIG_NOT_DEDICATED`, `CONFIG_IN_OTHER_REPOSITORY`,
`GIT_OPERATION_IN_PROGRESS`, `MERGE_IN_PROGRESS`, `REMOTE_UNREACHABLE`, `REMOTE_PUBLIC`,
`BRANCH_REQUIRED`, `BRANCH_NOT_FOUND`, `UNEXPECTED_BRANCH`, `ORIGIN_MISMATCH`,
`PUSH_URL_UNSUPPORTED`, `CHOICE_REQUIRED`, `GIT_IDENTITY_MISSING`, `REPLACE_FAILED`,
`INVALID_ARGUMENT`.

A failure in the checks changes nothing, except the fetch cache. A failure during the writes (for
example a commit that a signing helper refuses) can leave part of the setup: a repository without
a commit, or without `origin`, and no `sync.json`. Run setup again: each step is safe to repeat,
and setup continues from the state that it finds. A repository that `--create` made stays, and a
repeated setup uses it.
