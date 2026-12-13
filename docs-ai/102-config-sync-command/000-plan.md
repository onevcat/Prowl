# 102 — Config Sync (`prowl sync` and Settings › Sync): Plan

| | |
| --- | --- |
| **Status** | Planned |
| **Anchor date** | 2026-12-13 |
| **Primary PRs** | #1226 (this plan) |
| **Related** | [101-portable-config-directory](../101-portable-config-directory/000-plan.md), [013-prowl-cli](../013-prowl-cli/000-plan.md), `docs/components/sync-settings.md`, `skills/prowl-cli/SKILL.md` |

## Background

Since 101, all portable user data is in `~/.prowl/config/`. `docs/components/sync-settings.md`
tells the user how to put that folder in Git by hand: `init`, commit, add a remote, and for a
second Mac a merge of unrelated histories with a conflict in `profiles/index.json`. The steps
are long, easy to do wrong, and the guide asks the user to look for tokens by hand before a
push. A coding agent that runs in Prowl cannot do the steps safely without these rules.

## Goals

- One local command, `prowl sync`, that connects `~/.prowl/config/` to a backend, shows the
  state, and moves changes in both directions.
- The backend is explicit and stored. Git is the first backend. The interface can hold a
  second backend without a change to the other commands.
- The command never resolves a conflict. It stops, lists the files, and gives a prompt that
  the user can give to a coding agent to resolve them.
- A token never goes into a commit that the command makes, and a push that would publish a
  token stops.
- It works with Prowl open or closed. It never waits for input, so an agent can run it.
- A Settings page, **Sync**, gives the same functions to a user who does not use the CLI.

### Non-goals

- Automatic conflict resolution, also for `profiles/index.json` (decision of onevcat,
  2026-12-13).
- Automatic or scheduled sync (for example, sync at launch).
- Backends other than Git. iCloud Drive and Syncthing sync a folder without a command; the
  guide covers them.
- Sync of anything outside `~/.prowl/config/`, and a `config/` that is a link or that is
  inside a different repository (the dotfiles setup of the guide stays manual).
- A fix for an edit in Prowl at the moment of a pull (101 known limit; see Open questions).

## Design / Approach

### Command surface

```bash
prowl sync setup git <remote-url> [--branch <name>] [--replace-local] [--allow-findings] [--dry-run] [--json]
prowl sync setup git --create <repo-name> [--allow-findings] [--dry-run] [--json]   # private GitHub repo, through gh
prowl sync status [--json]
prowl sync [--allow-findings] [--json]       # commit, pull, push
prowl sync pull [--json]                     # commit, pull
prowl sync push [--allow-findings] [--json]  # commit, push
prowl sync abort [--json]                    # undo a pull that stopped with a conflict (git merge --abort)
prowl sync disconnect [--json]               # forget the backend; keep the files and .git
```

- The backend is a subcommand of `setup`. Options that belong to one backend are only on its
  subcommand. `prowl sync setup` without a backend lists the backends and fails.
- `status`, bare `sync`, `pull`, `push`, `abort` and `disconnect` do not name a backend. They
  read the stored choice and call the backend.
- All `sync` commands are local-only, as `prowl skills`: they never open the CLI socket.
- `--dry-run` on setup makes no change. It reports what setup would do: the local state, the
  remote state (empty, has the branch, unreachable), the default branch, the visibility, and
  the action from the table below. Settings uses it before **Connect** (see Settings › Sync).

### Stored state

`~/.prowl/sync.json` is machine-local (outside `config/`): the way this Mac syncs is not
portable.

```json
{
  "version": 1,
  "backend": "git",
  "git": { "branch": "main" },
  "last_run": { "action": "sync", "finished_at": "2026-12-13T05:00:00Z", "result": "ok", "error_code": null }
}
```

- Setup writes the file as its last step, only after it succeeded. A setup that stopped
  leaves no file, so the Mac stays "not connected" and the next setup starts again. Each setup
  step is safe to repeat (see the table below).
- The Git remote URL is not stored here. `.git/config` is the record, so a remote that the user
  changes with `git remote set-url` shows in `status`, and the push checks apply to it.
- CLI and Settings both write `last_run` at the end of each `sync`, `pull`, `push` and
  `abort`, so each one shows the result of the other.
- When `config/` is a Git repository and `sync.json` does not exist, `status` reports "Git
  repository, not connected". The command never adopts a repository silently.
- Data directory: `~/.prowl`. In a Debug build of the CLI only (`#if DEBUG`, as
  `ProwlPaths.debugDataDirectory`), an absolute `PROWL_DEBUG_DATA_DIRECTORY` wins, so the Debug
  app and the Debug CLI that it embeds use the same folder, `sync.json` and lock. A release CLI
  ignores the variable, as the release app does.

### Backend interface

`Shared/Sources/ProwlCLIShared/ConfigSync/` holds a `ConfigSyncBackend` protocol (`probe`,
`status`, `setup`, `pull`, `push`, `abort`) and `GitConfigSyncBackend`. It is in the shared
module so that Settings uses the same code. `GitConfigSyncBackend` runs `git` through a
`GitRunner` seam (replaceable in tests). The `gh` executable path is a parameter: the CLI
finds it on `PATH`; the app passes the path that `GithubCLIClient` resolves with the login-shell
rules (#951). The same module holds the conflict prompt text (below), so that CLI and Settings
give the same prompt.

### Git boundary

Each run checks the boundary before any Git operation, and stops with `CONFIG_NOT_DEDICATED`
when one check fails:

- `config/` is a real folder, not a link (`lstat`).
- When `config/` is a repository, `config/.git` is a real folder (not a `gitdir:` file), and
  `git rev-parse --show-toplevel` is `config/` itself.

Then each Git call:

- has an environment with all inherited `GIT_*` variables removed (`GIT_DIR`, `GIT_WORK_TREE`,
  `GIT_INDEX_FILE`, `GIT_OBJECT_DIRECTORY`, and the others), and with
  `GIT_CEILING_DIRECTORIES` set to the parent of `config/`, so that Git never finds an
  enclosing repository;
- gets `--git-dir=<config>/.git --work-tree=<config>` explicitly, after the checks.

`--replace-local` refuses a `config/` that is a link, so it never moves a link target.

### No prompts, ever

The command never waits for input, in a terminal, with `--json`, or in the app:

- stdin of each `git` and `gh` process is `/dev/null`;
- `GIT_TERMINAL_PROMPT=0`, `GIT_MERGE_AUTOEDIT=no`, `GH_PROMPT_DISABLED=1`,
  `SSH_ASKPASS_REQUIRE=never`, and `GIT_ASKPASS` / `SSH_ASKPASS` removed;
- `GIT_SSH_COMMAND="ssh -o BatchMode=yes"` unless the user set `GIT_SSH_COMMAND`;
- merges use `--no-edit`, and the merge commit of a resumed merge uses `commit --no-edit`;
- each network step (`ls-remote`, `fetch`, `push`, `gh`) has a time limit (120 s) and can be
  cancelled (Settings cancels when the page closes).

The Keychain credential helper and a loaded `ssh-agent` work without a prompt. An
authentication failure is `AUTH_FAILED`, with the Git message, never a wait. Git output goes
to the error detail; with `--json`, stdout holds only the JSON envelope.

### Branch and remote

- Setup finds the branch: `--branch` when given, else the default branch of the remote
  (`git ls-remote --symref <url> HEAD`), else `main` for an empty remote.
- `ls-remote` fails: `REMOTE_UNREACHABLE`. It succeeds with no refs: an empty remote. A given
  `--branch` that a non-empty remote does not have: `BRANCH_NOT_FOUND` with the remote branches.
- Each later run uses explicit refs only: `fetch origin <branch>`, `merge --no-edit
  refs/remotes/origin/<branch>`, `push origin HEAD:refs/heads/<branch>`. The first push adds
  `--set-upstream`. Upstream, `pushRemote`, `remote.pushDefault` and `push.default` do not
  change where data goes.
- Preflight on each run: `HEAD` is `refs/heads/<branch>` (else `UNEXPECTED_BRANCH`), and
  `git remote get-url --push --all origin` gives exactly one URL (else `PUSH_URL_UNSUPPORTED`).
- Visibility of the push URL: for a GitHub URL with `gh` available, `gh repo view --json
  visibility` before each push; public is `REMOTE_PUBLIC`. With no way to check (other hosts, no
  `gh`), the visibility is "unknown": `status` and the setup report say so, and the push
  continues.
- URLs in all output (text, JSON, Settings, errors) have credentials removed
  (`https://user:token@host` becomes `https://host`).

### Setup by the state of this Mac

Setup never merges and never pushes, except the first push to an empty remote. A merge is
always the work of a later `prowl sync` or `pull`, with its own conflict rules.

| `config/` | Remote | Action |
|---|---|---|
| Missing or empty | Has the branch | Clone into a temporary folder, then move it into place (see Replace) |
| Missing or empty | Empty | `init -b <branch>`, set `origin`, write `.gitignore`, connected (nothing to push) |
| Has files, not a repo | Empty | Scan, `init -b <branch>`, `.gitignore`, commit, set `origin`, first push |
| Has files, not a repo | Has the branch | Scan, `init -b <branch>`, `.gitignore`, commit, set `origin`, `fetch`. Connected; the report says that `prowl sync` merges the two sets of settings |
| Has files, not a repo | Has the branch, with `--replace-local` | Clone, then replace (see Replace) |
| Is a dedicated repo | Any | Check `origin` (set it when absent; `ORIGIN_MISMATCH` when it is a different URL), check the branch, write `.gitignore` when absent |

- Each step is safe to repeat. A setup that stopped after `init` finds a dedicated repo the
  next time; one that stopped after the commit finds nothing to commit.
- `--create <name>`: setup first runs `gh repo view <name>`. When the repository exists, setup
  uses it as `setup git <its URL>` would (only when it is private; else `REMOTE_PUBLIC`).
  When it does not exist, setup runs `gh repo create <name> --private`. So a repeated setup
  never makes a second repository. Without `gh`: `GH_NOT_FOUND`.
- Scan findings stop setup before any change (also before `--create`), unless
  `--allow-findings`.
- `.gitignore` gets `.DS_Store` when the file is absent.

### Replace

A clone (for an empty `config/` or with `--replace-local`) never makes `config/` missing or
partial while it runs:

1. Clone into `~/.prowl/config.sync-<uuid>/` (same volume), at the branch.
2. Check the clone: the branch is checked out, and the clone is not empty.
3. Rename `config/` to `~/.prowl/config.sync-old-<uuid>/`, rename the clone to `config/`. The two
   renames are the only time when `config/` is absent.
4. Move the old folder to the Trash. Write `sync.json`.

A failure in step 1 or 2 removes the temporary folder and leaves `config/` and `sync.json` as
they were. A failure between the renames moves the old folder back. The command can write only
in `config/`, the `config.sync-*` folders, `sync.json`, and `sync.lock`.

The app must follow the replaced folder. Today `UserGlobalSettingsStore.watchedPaths()` does not
include `~/.prowl/`, so a `config/` that comes into place by a rename is not seen until a restart.
S1 adds `~/.prowl/` to the watched paths and tests a replace while the store watches.

### Merge state

Before any staging, each run checks the Git state:

- Another operation in progress (rebase, cherry-pick, revert, bisect): `GIT_OPERATION_IN_PROGRESS`.
- A merge in progress (`MERGE_HEAD`):
  - with unmerged paths (`git diff --name-only --diff-filter=U`): `MERGE_CONFLICT` with the
    files and the prompt. The command does not stage, commit or push.
  - with no unmerged paths: the command does not stage. It checks that the files that had a
    conflict have no conflict markers (`<<<<<<<`, `=======`, `>>>>>>>` at a line start), then
    completes the merge with `commit --no-edit` and continues with the requested action. A file
    with markers is `MERGE_CONFLICT` again.
- No merge: the command stages with `git add -A` and commits when the tree changed.

Git's unmerged paths are the list of conflicts. The 101 notice in Settings shows only the
settings files that the store cannot read, so it is not the list (workflow files and
`.gitignore` can conflict too, and a modify/delete conflict leaves a readable file).

`prowl sync abort` runs `git merge --abort` when a merge is in progress, and does nothing
otherwise.

### Conflict prompt

On `MERGE_CONFLICT`, the text output ends with a prompt, and `--json` has it in
`data.resolve_prompt`. The prompt says:

- the folder (`~/.prowl/config`) and the conflicted files, with the conflict kind of each
  (both changed, deleted on one side);
- what the files are: one Agent Profile per `profiles/<uuid>/profile.json` (JSON),
  `profiles/index.json` with `order` (a hint for the menu order; each ID once) and `did_seed`,
  `commands.json`, `workflow-preferences.json`, and the workflow bundles;
- the rules: keep valid JSON; do not change files outside the folder; do not commit with a
  new identity; stage each resolved file with `git add <file>`; then run `prowl sync`;
- `prowl sync abort` to undo the pull.

### Commit

- The commit message is `Sync from <computer name>`. The commit uses the user's Git identity.
  When `user.name` or `user.email` is not set, the command fails with `GIT_IDENTITY_MISSING` and
  the commands to set it. It does not invent an identity.

### Findings

The scan has two parts.

1. **Before each commit that the command makes**, it scans the added lines of the staged diff.
   A finding stops the commit, so nothing goes into history. The user removes the value and runs
   the command again. This is the usual case, and it needs no history rewrite.
2. **Before each push**, it scans the added lines of each outgoing commit:
   `git log -p --remerge-diff <remote-ref>..HEAD`, or all commits that the remote does not have
   on a first push. This finds tokens in commits that the user made by hand. A finding stops the
   push with `FINDINGS_BLOCK_PUSH`, lists the commit, file, line and kind (value masked), and
   tells the user how to remove the commit before a push (`git reset --soft <remote-ref>` and a
   new commit). The command does not rewrite history itself.

Rules:

- Tokens block: `ghp_`, `gho_`, `ghu_`, `ghs_`, `github_pat_`, `sk-ant-`, `sk-` (OpenAI form),
  `xox[abprs]-`, `AKIA`, `-----BEGIN … PRIVATE KEY-----`. Each pattern needs a token boundary
  before it (start or a character that is not a letter, digit, `_` or `-`) and a minimum length
  after the prefix (20 characters from `[A-Za-z0-9_-]`; 16 upper-case letters and digits for
  `AKIA`). So `task-runner` and `risk-free` do not match.
- Home paths (`/Users/<name>/`) are warnings, not blocks: a workflow can need a path.
- `--allow-findings` applies to one run, for the findings of that run only. A later run scans
  only what is new since the remote ref, so a pushed and allowed line does not block again; a
  line that is still unpushed blocks again.

### Settings › Sync

A new section `SettingsSection.sync`, label **Sync**, `arrow.triangle.2.circlepath`, in the top
group after **Remote Mirror**. `SyncSettingsFeature` owns the page. It calls the shared backend
through a `ConfigSyncClient` dependency (the client runs Git and file work off the main actor;
it does not wrap `@Shared`). The app does not start the `prowl` CLI: it links `ProwlCLIShared`,
so both use the same code, `sync.json` and `sync.lock`. A CLI run while the page syncs gives
`SYNC_BUSY`, and the reverse.

| State | Content |
|---|---|
| Not connected | One paragraph about what syncs and what stays on this Mac (link to the guide). Backend picker (only **Git**). **Remote URL** and **Branch** fields, or **Create a private GitHub repository** with a name field (on when `gh` is signed in). **Connect** runs the setup dry run first |
| Connect needs a choice | The dry run found data on both sides: **Connect and Merge** (default; setup, then the first sync) and **Replace This Mac's Settings** (lists the profiles that go away). **Cancel** makes no change |
| Connected | Remote (no credentials), branch, visibility, `last_run`, ahead and behind counts, changed files (folded list), warnings. **Sync Now** with a menu for **Pull Only** and **Push Only**; **Disconnect** |
| Syncing | The current step (commit, fetch, merge, push) and **Cancel** |
| Conflict | Git's conflicted files with **Show in Finder**, **Copy Prompt**, and **Abort Pull**. Text tells the user to resolve, stage, and sync again |
| Findings | A sheet with commit, file, line, kind and masked value; **Push Anyway** and **Cancel**. Commit findings have no **Anyway**: the user removes the value |
| Error | The message and the fix for each error code |

Each button has a tooltip. The page reads the status when it opens and refreshes the remote
state with a `fetch` (shown as "Checking…", cancelled when the page closes).

## Slices

| Slice | Content |
|---|---|
| S1 | Backend interface, Git backend, boundary and no-prompt rules, branch and remote rules, setup (all rows, `--create`, `--replace-local`, `--dry-run`), Replace, merge state, `status`, `sync`, `pull`, `push`, `abort`, `disconnect`, conflict prompt, lock, `last_run`, `~/.prowl/` watched by the store, contract (`docs-ai/013-prowl-cli/contracts/sync.md`, `cli-output-schema.json`, version `prowl.cli.sync.v1`), `docs/components/cli.md`, `sync-settings.md`, the `prowl-cli` skill |
| S2 | Findings: commit scan and push scan |
| S3 | Settings › Sync, `ConfigSyncClient`, reducer tests, `docs/components/settings.md`, Debug visual check of each state |

Until S2 ships, the docs say that S1 does not scan. S3 needs S2: the GUI must not push without
the scan.

The `prowl-cli` skill gets `sync` in the command set (local-only) and a recipe: run
`prowl sync status --json` first; never pass `--allow-findings` or `--replace-local` without the
user's consent; on `MERGE_CONFLICT`, show the files and `resolve_prompt` to the user, or resolve
the files when the user asks for it.

### Tests

CLI unit tests with real `git` in temporary folders and local bare repositories as remotes (no
network):

- each setup row; repeated setup after a stop at each step; `--create` with a fake `gh` (exists,
  does not exist, public) and exactly one creation;
- boundary: `config/` as a link; `config/` in an enclosing repository with staged and unstaged
  changes (the parent index, refs, remotes and files do not change); inherited `GIT_DIR` and
  `GIT_WORK_TREE`;
- branch: empty remote, a remote with `trunk`, a missing `--branch`, detached `HEAD`, a separate
  push URL, a URL with credentials (redacted);
- merge state: a conflict; a retry with the conflict untouched; partly resolved; resolved but
  with markers; resolved and staged; a workflow-only conflict; `abort`; no accidental commit or
  push in each case;
- replace: failure in the clone with the store watching (old files and `sync.json` stay), success
  (the store reloads);
- no prompts: divergent histories with a sentinel `GIT_EDITOR`, a prompting askpass helper, under
  a TTY with `--json` and without a TTY;
- findings (S2): a token added, then removed and retried; a token in a hand-made commit; an
  allowed and pushed line, then an unrelated edit; normal workflow text with `-` words;
- `last_run` after success and failure; the lock.

## Alternatives & decisions

| Decision | Chosen | Rejected and why |
|---|---|---|
| Name | `sync` | `backup`: the command goes in both directions |
| Backend selection | Subcommand of `setup` | `--backend git --remote …`: options of all backends on one command, checked only at run time. A guess from the URL: still implicit, and a local path can be a bare repository or a folder target |
| Conflicts | Stop, list, give a prompt | Resolve `profiles/index.json` automatically: onevcat chose to leave all resolution to the user (and an agent) |
| Setup and merge | Setup never merges | Merge in setup: a setup that stops in a conflict has no clear state to resume |
| Remote URL storage | `.git/config` only | A copy in `sync.json`: two records that can disagree |
| Bare `prowl sync` | Commit, pull, push | Show the status: `status` already does that |
| Merge strategy | `merge` | `rebase`: rewrites local commits of each Mac; a conflict mid-rebase is harder to report |
| Findings | Scan before the commit and before the push | Scan the files before the push: a blocked push has already committed the token |
| Missing Git identity | Fail with a hint | A made-up identity: commits that the user did not expect in their own repository |
| Linked or nested `config/` | Refuse | Operate on the enclosing repository: `add -A` and a push can publish unrelated files |
| GUI calls the backend | Link `ProwlCLIShared` | Start the bundled CLI with `--json`: a second process and a parse step for no gain |
| Page place | Top group, after Remote Mirror | Under **Agents**: the folder also holds Global custom commands |

## Open questions

- **Resolve with Agent** in the Conflict state: choose an Agent Profile and send the conflict
  prompt to a new agent in `~/.prowl/config`. An agent tab opens in a repository or plain
  folder of the sidebar (not checked in code), so this probably adds `~/.prowl/config` to the sidebar. Decide in S3 whether that
  is acceptable, or whether a launch in a folder that is not in the sidebar is necessary.
- Edits in Prowl during a pull (101 known limit). A sync from Settings runs in the app, so the
  app knows when the merge writes files and can turn off the editors for that time. A CLI run
  cannot do this without a socket call. Decide in S3.
- Whether `--create` should also support hosts other than GitHub (for example `glab`).

## Amendments
