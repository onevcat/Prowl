# `prowl sync` Contract

## Status

Current version: `prowl.cli.sync.v1`. Design: [102-config-sync-command](../../102-config-sync-command/000-plan.md).

`sync` connects `~/.prowl/config/` to a backend and moves changes between Macs. The whole
command group is **local-only**: it never opens the CLI socket and works with Prowl closed.
Every response uses `command: "sync"` and one closed `data` object discriminated by `action`.

## Input

```bash
prowl sync setup git <remote-url> [--branch <name>] [--merge | --replace-local] [--dry-run] [--json]
prowl sync setup git --create <repo-name> [--merge | --replace-local] [--dry-run] [--json]
prowl sync status [--json]
prowl sync [--dry-run] [--json]          # action "sync": commit, pull, push
prowl sync pull [--dry-run] [--json]
prowl sync push [--dry-run] [--json]
prowl sync abort [--dry-run] [--json]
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

### `pull`, `push` and `sync`

`data`: `action` (`pull` | `push` | `sync`), `dry_run`, `config_path`, `committed_paths[]`, `warnings[]`,
and the parts that ran:

- `pull`: `result` (`remote_empty` | `up_to_date` | `fast_forward` | `merged` | `merge_completed`),
  `incoming_commits`, `incoming_paths[]`, `predicted_conflicts[]` (only a dry run fills it).
- `push`: `result` (`pushed` | `up_to_date` | `nothing_to_push`), `destination` (credentials
  removed), `branch`, `outgoing_commits`, `first_push`.

Rules:

- Each run commits the local changes first (not during a merge), then checks the remote branch
  again with `ls-remote` and fetches it into `refs/prowl-sync/remote/<branch>`.
- `pull` never pushes. `push` never merges, and pushes with `--force-with-lease` set to the tip
  that the run checked: a remote that changed in between rejects it (`PUSH_REJECTED`).
- A merge in progress: `push` stops with `MERGE_IN_PROGRESS`. `pull` and `sync` continue it
  only when the user staged every resolution and no staged file has conflict markers; they never
  stage.
- `pending_conflict` in `sync.json` and in `status` has `head` and `merge_head`; it counts only
  while that same merge (both parents) is in progress. Otherwise the continue command is the pull.
- A dry run writes no files, no index, no branch, no `sync.json` and nothing on the remote.
  It can add the fetch cache and unreferenced objects. A dry run during a merge reports only
  whether the merge can be completed.

### Findings

`setup`, `pull`, `push` and `sync` take `--allow-findings`. Before each commit that the command
makes, it scans the added lines of the changes (through a temporary index, so a stop leaves
nothing staged). Before each push, it scans each outgoing commit (`git log -p --remerge-diff
<remote tip>..<commit>`, or all commits on a first push).

- `data.findings[]` of `setup` and of `pull`/`push`/`sync`: `stage` (`commit` | `push`), `commit`
  (push only), `path`, `line`, `kind` (`github_token` | `openai_key` | `anthropic_key` |
  `slack_token` | `aws_key` | `google_key` | `xai_key` | `gitlab_token` | `hugging_face_token` |
  `groq_key` | `npm_token` | `stripe_key` | `jwt` | `url_credentials` | `private_key` | `home_path`), `preview` (the start of the value and its
  length, never the value).
- A blocking finding without `--allow-findings` is `FINDINGS_BLOCK_COMMIT` or `FINDINGS_BLOCK_PUSH`.
  `error.details` holds `findings[]` (the blocking ones) and `advice`. A dry run lists the findings
  and does not stop.
- `home_path` never blocks.
- An allowance is for one run. A pushed value is not in later ranges, so it does not block again.

### `abort`

`data`: `action: "abort"`, `dry_run`, `config_path`, `aborted` (a merge was in progress),
`discarded_paths[]`.

### `MERGE_CONFLICT`

A failure envelope (`ok: false`, exit status 1). `error.details`:

- `paths[]`: `path` and `kind` (`both_modified` | `both_added` | `deleted_by_us` |
  `deleted_by_them` | `added_by_us` | `added_by_them` | `markers_staged` | `other`);
- `continue_command`: the action that stopped (`prowl sync pull` after a pull, `prowl sync`
  after a sync; `prowl sync pull` when it is not known), with `PROWL_DEBUG_DATA_DIRECTORY` when
  the root is not `~/.prowl`;
- `abort_command`;
- `resolve_prompt`: text for a coding agent that names the folder, the files, their format and
  the rules.

### `disconnect`

`data`: `action: "disconnect"`, `dry_run`, `config_path`, `removed` (`sync.json` existed).

### Warnings

`warnings[]` items have `code`, `message` and optional `path`: `LINKED_CONTENT` (a link inside
`config/`), `EMBEDDED_REPOSITORY` (a folder with its own repository, or a gitlink: Git stores only its
commit), `PROFILE_FILE_CONFLICT` (a Dedicated Home item cannot use its portable copy on this Mac),
`UNEXPECTED_BRANCH`, `PUSH_URL_UNSUPPORTED`, `VISIBILITY_UNKNOWN`.

## Errors

`SYNC_FAILED` (a file operation failed), `SYNC_BUSY`, `SETTINGS_NOT_MIGRATED` (`setup`, `pull`, `push`, `sync`: open the app once first), `SYNC_STATE_UNREADABLE`, `GIT_NOT_FOUND`, `GIT_FAILED`, `GH_NOT_FOUND`, `GH_FAILED`,
`SYNC_TIMED_OUT`, `CONFIG_NOT_DEDICATED`, `CONFIG_IN_OTHER_REPOSITORY`,
`GIT_OPERATION_IN_PROGRESS`, `MERGE_IN_PROGRESS`, `REMOTE_UNREACHABLE`, `REMOTE_PUBLIC`,
`BRANCH_REQUIRED`, `BRANCH_NOT_FOUND`, `UNEXPECTED_BRANCH`, `ORIGIN_MISMATCH`,
`PUSH_URL_UNSUPPORTED`, `CHOICE_REQUIRED`, `GIT_IDENTITY_MISSING`, `REPLACE_FAILED`,
`SYNC_NOT_CONNECTED`, `MERGE_CONFLICT`, `RESOLUTION_NOT_STAGED`, `BEHIND_REMOTE`, `PUSH_REJECTED`,
`REMOTE_BRANCH_MISSING`, `FINDINGS_BLOCK_COMMIT`, `FINDINGS_BLOCK_PUSH`, `CONFIG_CHANGED_DURING_RUN` (a file changed between the scan and
the commit; nothing is committed), `IGNORED_FILE_IN_THE_WAY` (the remote tracks a path that Git ignores on this
Mac; the pull stops before any checkout), `SKILL_LINK_NOT_IGNORED` (a bundled skill link of
`prowl skills install` has its exclude line, but Git would store it, for example because of a `!`
rule in a `.gitignore` or because it is tracked; nothing is committed or pushed), `INVALID_ARGUMENT`.

A real `pull`, `push`, `sync` or `abort` records `last_run` in `sync.json`, also when it fails.

A failure in the checks changes nothing, except the fetch cache. A failure during the writes (for
example a commit that a signing helper refuses) can leave part of the setup: a repository without
a commit, or without `origin`, and no `sync.json`. Run setup again: each step is safe to repeat,
and setup continues from the state that it finds. A repository that `--create` made stays, and a
repeated setup uses it.
