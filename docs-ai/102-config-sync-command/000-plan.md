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
prowl sync setup git <remote-url> [--branch <name>] [--merge | --replace-local] [--allow-findings] [--dry-run] [--json]
prowl sync setup git --create <repo-name> [--allow-findings] [--dry-run] [--json]   # private GitHub repo, through gh
prowl sync status [--json]
prowl sync [--allow-findings] [--json]       # commit, pull, push
prowl sync pull [--json]                     # commit, pull; never pushes
prowl sync push [--allow-findings] [--json]  # commit, push; never merges
prowl sync abort [--json]                    # undo a pull that stopped with a conflict
prowl sync disconnect [--json]               # forget the backend; keep the files and .git
```

- The backend is a subcommand of `setup`. Options that belong to one backend are only on its
  subcommand. `prowl sync setup` without a backend lists the backends and fails.
- The other commands do not name a backend. They read the stored choice and call the backend.
- All `sync` commands are local-only, as `prowl skills`: they never open the CLI socket.

### Data root

The root is `~/.prowl`. In a Debug build of the CLI only (`#if DEBUG`, as
`ProwlPaths.debugDataDirectory`), an absolute `PROWL_DEBUG_DATA_DIRECTORY` wins, so the Debug app
and the Debug CLI that it embeds use the same `config/`, `sync.json` and lock. A release CLI
ignores the variable, as the release app does. All output that names a folder or a command
(text, JSON, Settings, the conflict prompt) uses the resolved root, and adds the variable to a
command when the root is not `~/.prowl`.

### Stored state

`<root>/sync.json` is machine-local (outside `config/`): the way this Mac syncs is not portable.

```json
{
  "version": 1,
  "backend": "git",
  "git": { "branch": "main", "remote_branch_seen": true, "first_merge": "allowed" },
  "pending_conflict": { "action": "pull", "paths": ["profiles/index.json"] },
  "last_run": { "action": "sync", "finished_at": "2026-12-13T05:00:00Z", "result": "ok", "error_code": null }
}
```

- `setup` writes the file as its last step, only after it succeeded. A setup that stopped leaves
  no file; the Mac stays "not connected".
- The Git remote URL is not stored. `.git/config` is the record.
- `remote_branch_seen` becomes true after the first fetch that finds the branch. It tells an
  empty remote (push creates the branch) from a branch that was deleted later (stop).
- `first_merge` is `allowed` when the user chose to merge two independent sets of settings in
  setup (`--merge`, or **Connect and Merge**). It allows one merge of unrelated histories and is
  cleared after it.
- `pending_conflict` records the action that stopped in a conflict and Git's unmerged paths at
  that time. It is cleared when the merge completes or is aborted.
- CLI and Settings both write `last_run`, so each one shows the result of the other.
- When `config/` is a Git repository and `sync.json` does not exist, `status` reports "Git
  repository, not connected". The command never adopts a repository silently.

### Backend interface

`Shared/Sources/ProwlCLIShared/ConfigSync/` holds a `ConfigSyncBackend` protocol (`probe`,
`status`, `setup`, `pull`, `push`, `abort`) and `GitConfigSyncBackend`. It is in the shared
module so that Settings uses the same code. `GitConfigSyncBackend` runs `git` through a
`GitRunner` seam (replaceable in tests). The `gh` executable path is a parameter: the CLI finds
it on `PATH`; the app passes the path that `GithubCLIClient` resolves with the login-shell rules
(#951). The same module makes the conflict prompt, so CLI and Settings give the same text.

### Operations

One table for all operations. "Writes" is the complete list of what an operation can change.

| Operation | Writes | Network | Steps |
|---|---|---|---|
| `probe` (`setup --dry-run`) | Nothing | `ls-remote`, `gh repo view` | Discovery, remote inventory, visibility; reports the setup row and the choice it needs |
| `status` | `refs/prowl-sync/*` only | `fetch` | Discovery, preflight, fetch, report. Never stages, commits or merges, also in a merge |
| `setup` | `config/` (init, commit, clone), `config.sync-*`, `sync.json` | `ls-remote`, `fetch`, `clone`, `gh` | See Setup. Never merges, never pushes |
| `pull` | `config/`, `refs/prowl-sync/*`, `sync.json` | `fetch` | Preflight, merge state, commit local, fetch, merge (branch-pair table). Never pushes |
| `push` | `config/` (commit), `refs/prowl-sync/*`, `sync.json`, remote branch | `fetch`, `push` | Preflight, merge state, commit local, fetch, require the remote tip in `HEAD`'s history (else `BEHIND_REMOTE`), scan the outgoing range, push. Never merges |
| `sync` | Union of `pull` and `push` | Both | `pull`, then `push` when the pull ended without a conflict |
| `abort` | `config/` (`merge --abort`), `sync.json` | None | Only when a merge is in progress; never commits |
| `disconnect` | `sync.json` | None | Removes the file |

### Discovery and Git boundary

Discovery runs first, without Git ceilings, and makes no change:

1. `lstat(config/)`: a link is `CONFIG_NOT_DEDICATED`. Missing is a valid state for setup.
2. Enclosing repository: `git rev-parse --show-toplevel`, run in `config/` or, when it is
   missing, in its nearest folder that exists. A result that is not `config/` itself is
   `CONFIG_IN_OTHER_REPOSITORY`: the dotfiles setup of the guide stays manual. This check is
   also for a `config/` that is not a repository yet.
3. A repository in `config/` must have a real `config/.git` folder (not a `gitdir:` file).
4. Every link in the `config/` tree (for example the `config/workflows` link that 101 makes for
   a linked install, also a relative one) is a `LINKED_CONTENT` warning. Git stores the link,
   not the content, so the backup is incomplete. `probe`, `setup` and `status` report it, and
   Settings shows it.

After discovery, each Git call has an environment with all inherited `GIT_*` variables
removed, `GIT_CEILING_DIRECTORIES` set to the parent of `config/` (or of the clone folder), and
explicit `--git-dir=<repo>/.git --work-tree=<repo>`.

### No prompts, ever

The command never waits for input, in a terminal, with `--json`, or in the app:

- stdin of each `git` and `gh` process is `/dev/null`;
- `GIT_TERMINAL_PROMPT=0`, `GIT_MERGE_AUTOEDIT=no`, `GH_PROMPT_DISABLED=1`,
  `SSH_ASKPASS_REQUIRE=never`, and `GIT_ASKPASS` / `SSH_ASKPASS` removed;
- `GIT_SSH_COMMAND="ssh -o BatchMode=yes"` unless the user set `GIT_SSH_COMMAND`;
- merges and merge commits use `--no-edit`;
- each network step has a time limit (120 s) and can be cancelled (Settings cancels when the
  page closes).

The Keychain credential helper and a loaded `ssh-agent` work without a prompt. An
authentication failure is `AUTH_FAILED` with the Git message. With `--json`, stdout holds only
the JSON envelope; Git output goes to the error details.

### Remote and destination

- One endpoint: `git remote get-url origin` and `git remote get-url --push --all origin` must
  give the same single URL. Otherwise `PUSH_URL_UNSUPPORTED`. So the fetched ref, the scan base,
  the visibility check and the push destination are the same repository.
- Fetch uses an explicit refspec into a private ref, independent of `remote.origin.fetch`:
  `fetch origin +refs/heads/<branch>:refs/prowl-sync/remote/<branch>`. `push` fetches too, so a
  push-only run and a run after `set-url` use a current remote tip.
- Push: `push origin HEAD:refs/heads/<branch>`, with `--set-upstream` the first time. No force.
  A remote that moved after the fetch rejects the push; that is `PUSH_REJECTED`.
- Remote inventory in `probe` and `setup`: `ls-remote --heads <url>` lists the branches, and
  `ls-remote --symref <url> HEAD` gives the default branch. No heads: an empty remote. The
  branch is `--branch`, else the default branch, else `main` when it is in the list, else
  `BRANCH_REQUIRED` with the list (a remote with branches and a broken `HEAD`). A given
  `--branch` that a non-empty remote does not have is `BRANCH_NOT_FOUND`. `ls-remote` that
  fails is `REMOTE_UNREACHABLE`.
- Preflight in each operation after setup: `HEAD` is `refs/heads/<branch>` (unborn is allowed),
  else `UNEXPECTED_BRANCH`.
- Visibility: for a GitHub URL with `gh` available, `gh repo view --json visibility` before each
  push; public is `REMOTE_PUBLIC`. Without a way to check, visibility is "unknown" (reported,
  not a block).
- Credentials are removed from URLs in all output.

### Branch pairs in pull and push

`L` is the local branch, `R` is the fetched remote branch.

| `L` | `R` | `pull` | `push` |
|---|---|---|---|
| Unborn (no commit) | Absent | Nothing | Nothing (commit first when there are files) |
| Has commits | Absent, `remote_branch_seen` false | Nothing | First push; the outgoing range is all of `L` |
| Any | Absent, `remote_branch_seen` true | `REMOTE_BRANCH_MISSING` | `REMOTE_BRANCH_MISSING` (no push re-creates a deleted branch) |
| Unborn | Present | Check out `R` (fast-forward of an unborn branch) | Nothing to push |
| Has commits | `R` in `L`'s history | Nothing | Push `R..L` |
| Has commits | `L` in `R`'s history | Fast-forward | `BEHIND_REMOTE` |
| Has commits | Both moved, with a merge base | `merge --no-edit` | `BEHIND_REMOTE` |
| Has commits | No merge base, `first_merge` allowed | `merge --no-edit --allow-unrelated-histories`, then clear `first_merge` | `BEHIND_REMOTE` |
| Has commits | No merge base, `first_merge` not allowed | `UNRELATED_HISTORIES` | `BEHIND_REMOTE` |

A merge that stops with conflicts records `pending_conflict` and ends with `MERGE_CONFLICT`.

### Setup

Setup never merges and never pushes. Every row ends in the same state, **connected**: a
dedicated repository on `<branch>`, `origin` set, `.gitignore` present, local files committed,
`sync.json` written. What is still to do (a first push, a first merge) is the work of the next
`prowl sync`, and `status` shows it ("not pushed yet", "first merge pending"). Each step is safe
to repeat, so a setup that stopped and runs again reaches the same state.

| `config/` | Remote | Action |
|---|---|---|
| Missing or empty | Has the branch | Clone (see Replace) |
| Missing or empty | Empty | `init -b <branch>`, set `origin`, `.gitignore` |
| Has files, not a repo or unborn | Empty | Scan, `init -b <branch>` when needed, `.gitignore`, commit, set `origin` |
| Has files, not a repo or unborn | Has the branch | Needs a choice: `CHOICE_REQUIRED` without `--merge` or `--replace-local` |
| ″ with `--merge` | Has the branch | As the row with an empty remote, then `first_merge: allowed` |
| ″ with `--replace-local` | Has the branch | Clone (see Replace) |
| Dedicated repo with commits | Any | Set `origin` when absent (`ORIGIN_MISMATCH` when it is a different URL), check the branch, `.gitignore` when absent, commit local changes |

- The `.gitignore` has `.DS_Store`.
- `--create <name>`: setup first runs `gh repo view <name>`. An existing private repository is
  used as `setup git <its URL>` would; a public one is `REMOTE_PUBLIC`. Else `gh repo create
  <name> --private`. A repeated setup never makes a second repository. Without `gh`:
  `GH_NOT_FOUND`.
- Scan findings stop setup before any change (also before `--create`), unless `--allow-findings`.

### Replace

A clone never makes `config/` missing or partial while it runs:

1. Clone into `<root>/config.sync-<uuid>/` (same volume) at the branch, with the boundary rules.
2. Check the clone: the branch is checked out, and the clone is not empty.
3. When `config/` exists, rename it to `<root>/config.sync-old-<uuid>/`. Rename the clone to
   `config/`. The renames are the only time when `config/` is absent.
4. Move the old folder (when there is one) to the Trash. Write `sync.json`.

A failure in step 1 or 2 removes the temporary folder and leaves `config/` and `sync.json` as
they were. A failure between the renames moves the old folder back.

The app must follow the replaced folder. Today `UserGlobalSettingsStore.watchedPaths()` does not
include the root (`UserGlobalSettingsKey.swift:124` re-arms with those paths only), so a
`config/` that comes into place by a rename is not seen until a restart. S1 adds the root to the
watched paths and tests a replace while the store watches.

### Merge state and continuation

Only `pull`, `push` and `sync` check this, before any staging. `status`, `probe`, `abort` and
`disconnect` never stage or commit.

- Another operation in progress (rebase, cherry-pick, revert, bisect): `GIT_OPERATION_IN_PROGRESS`.
- A merge in progress (`MERGE_HEAD`):
  - Unmerged entries in the index: `MERGE_CONFLICT`, with the paths and the prompt. No staging.
  - No unmerged entries, but working files differ from the index: `RESOLUTION_NOT_STAGED` with
    the paths. No staging: the command never stages during a merge.
  - No unmerged entries and a clean working tree: check the **staged** blobs (`git show :<path>`)
    of the `pending_conflict` paths and of every staged path that differs from `HEAD` for
    conflict markers (`<<<<<<<`, `=======`, `>>>>>>>` at a line start). A path with markers is
    `MERGE_CONFLICT` with that path. Else complete the merge with `commit --no-edit`, clear
    `pending_conflict`, and continue the requested action.
  - `push` in a merge does not complete it: `MERGE_IN_PROGRESS` (finish with `pull` or `sync`).
- No merge: stage with `git add -A` and commit when the tree changed.

Git's index is the list of conflicts. The 101 notice in Settings shows only the settings files
that the store cannot read: workflow files and `.gitignore` can conflict too, and a
modify/delete conflict leaves a readable file.

`abort` runs `git merge --abort` when a merge is in progress, clears `pending_conflict`, and does
nothing otherwise.

### Conflict handoff

`MERGE_CONFLICT` is a failure: the exit code is not zero, and with `--json` the envelope has
`ok: false` and `error.code: "MERGE_CONFLICT"`. `error.details` holds `paths` (each with its
conflict kind: both changed, deleted by us, deleted by them), `continue_command`,
`abort_command` and `resolve_prompt`. The text output lists the paths and ends with the prompt.

The continue command is the action in `pending_conflict`: `prowl sync pull` after a pull, `prowl
sync` after a sync. When the action is unknown, it is `prowl sync pull`, so a resolution never
publishes without a request. Both commands use the resolved root (see Data root).

The prompt says:

- the folder (`<root>/config`) and the paths with their conflict kinds;
- what the files are: one Agent Profile per `profiles/<uuid>/profile.json` (JSON),
  `profiles/index.json` with `order` (a hint for the menu order; each ID once) and `did_seed`,
  `commands.json`, `workflow-preferences.json`, and the workflow bundles;
- the rules: keep valid JSON; remove all conflict markers; do not change files outside the
  folder; do not commit; stage each resolved file with `git add <file>`;
- the continue command, and the abort command to undo the pull.

### Commit

The message is `Sync from <computer name>`. The commit uses the user's Git identity. When
`user.name` or `user.email` is not set, the command fails with `GIT_IDENTITY_MISSING` and the
commands to set it. It does not invent an identity.

### Findings

**Guarantee.** No content that comes from this Mac goes to the remote with a token, unless the
user allows it for that push. Content that came from the remote is already on the remote.

1. **Before each non-merge commit that the command makes**, it scans the added lines of the
   staged diff. A finding stops the commit, so nothing goes into history. The user removes the
   value and runs the command again.
2. **Before each push**, it scans the outgoing range: `git log -p --remerge-diff
   refs/prowl-sync/remote/<branch>..HEAD` from the fetch of the same run, or all of `HEAD` on a
   first push. `--remerge-diff` shows what a merge commit adds beyond its parents (a conflict
   resolution). This also finds tokens in commits made by hand.

A push finding is `FINDINGS_BLOCK_PUSH` with commit, file, line and kind (value masked), and the
outgoing range (`<remote tip>..<HEAD>`). Recovery advice:

- When the remote tip is in `HEAD`'s history (always true at this point, else the push stopped
  with `BEHIND_REMOTE`): `git reset --soft <remote tip>`, remove the value, run the command
  again. The working tree keeps the remote's changes, because `HEAD` already contains them.
- On a first push: there is no remote tip. The advice is a prompt for an agent (or the user)
  to rewrite the local commits that hold the value without other changes. The command does not
  rewrite history itself.

Rules:

- Token patterns block. Each one needs a token boundary before it (start, or a character that
  is not a letter, digit, `_` or `-`) and a minimum length after the prefix: `ghp_`, `gho_`,
  `ghu_`, `ghs_`, `github_pat_`, `sk-ant-`, `sk-`, `xox[abprs]-` (20 characters from
  `[A-Za-z0-9_-]`); `AKIA` (16 upper-case letters and digits).
- A private key header is a separate whole-line rule: `-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY-----`.
- Home paths (`/Users/<name>/`) are warnings, not blocks: a workflow can need a path.
- An allowance is for one outgoing range. The CLI `--allow-findings` applies inside the run that
  scanned. Settings passes the range that its sheet showed; when `HEAD` or the remote tip changed
  since then, the push stops and the sheet shows the new scan.

### Settings › Sync

A new section `SettingsSection.sync`, label **Sync**, `arrow.triangle.2.circlepath`, in the top
group after **Remote Mirror**. `SyncSettingsFeature` owns the page. It calls the shared backend
through a `ConfigSyncClient` dependency (the client runs Git and file work off the main actor;
it does not wrap `@Shared`). The app does not start the `prowl` CLI: it links `ProwlCLIShared`,
so both use the same operations, `sync.json` and `sync.lock`. A CLI run while the page syncs
gives `SYNC_BUSY`, and the reverse.

| State | Content |
|---|---|
| Not connected | One paragraph about what syncs and what stays on this Mac (link to the guide). Backend picker (only **Git**). **Remote URL** and **Branch** fields, or **Create a private GitHub repository** with a name field (on when `gh` is signed in). **Connect** runs `probe` first |
| Connect needs a choice | `probe` found data on both sides: **Connect and Merge** (default; `setup --merge`, then `sync`) and **Replace This Mac's Settings** (lists the profiles that go away). **Cancel** makes no change |
| Connected | Remote (no credentials), branch, visibility, `last_run`, ahead and behind counts, "not pushed yet" or "first merge pending", changed files (folded list), warnings (`LINKED_CONTENT`, home paths). **Sync Now** with a menu for **Pull Only** and **Push Only**; **Disconnect** |
| Syncing | The current step and **Cancel** |
| Conflict | From `pending_conflict` and the index, also after the page or the app opens again: the paths with **Show in Finder**, **Copy Prompt**, **Abort Pull**, and the continue button that matches the action (**Continue Pull** or **Continue Sync**) |
| Findings | A sheet with commit, file, line, kind and masked value, for one outgoing range; **Push Anyway** and **Cancel**. Commit findings have no **Anyway**: the user removes the value |
| Error | The message and the fix for each error code |

Each button has a tooltip. The page runs `status` when it opens ("Checking…", cancelled when the
page closes). One lock (`<root>/sync.lock`) serializes all operations of CLI and app.

## Slices

| Slice | Content |
|---|---|
| S1 | Backend interface, Git backend, all operations of the table, discovery and boundary, no-prompt rules, remote and branch-pair rules, setup (all rows, `--create`, `--merge`, `--replace-local`, `--dry-run`), Replace, merge state and continuation, conflict handoff, lock, `sync.json`, the root watched by the store, contract (`docs-ai/013-prowl-cli/contracts/sync.md`, `cli-output-schema.json`, version `prowl.cli.sync.v1`), `docs/components/cli.md`, `sync-settings.md`, the `prowl-cli` skill |
| S2 | Findings: commit scan and push scan |
| S3 | Settings › Sync, `ConfigSyncClient`, reducer tests, `docs/components/settings.md`, Debug visual check of each state |

Until S2 ships, the docs say that S1 does not scan. S3 needs S2: the GUI must not push without
the scan.

The `prowl-cli` skill gets `sync` in the command set (local-only) and a recipe: run
`prowl sync status --json` first; never pass `--allow-findings` or `--replace-local` without the
user's consent; on `MERGE_CONFLICT`, read `error.details`, show the paths and `resolve_prompt` to the user,
or resolve the files when the user asks for it, and then run `continue_command` (never a
command that pushes when the stopped action was a pull).

### Tests

CLI unit tests with real `git` in temporary folders and local bare repositories as remotes (no
network). Each test checks the files, refs and remote tree, not only the exit code:

- setup: each row; a fresh root with no `config/`; a repeated setup after a stop after `init`,
  after the commit, and after a missing identity (same end state); `CHOICE_REQUIRED`; `--create`
  with a fake `gh` (exists, does not exist, public) and exactly one creation;
- first sync after setup: empty and empty, then a first edit is pushed; independent roots with
  `--merge` reach a merge or a conflict; independent roots without it give `UNRELATED_HISTORIES`;
- discovery: `config/` as a link; a non-repo `config/` and a missing `config/` under a dotfiles
  repository (refused, and the parent index, refs, remotes and files do not change); inherited
  `GIT_DIR` and `GIT_WORK_TREE`; a relative `config/workflows` link (`LINKED_CONTENT`);
- remote: a remote with `trunk`; a bare remote whose `HEAD` points to a missing branch; a missing
  `--branch`; detached `HEAD`; a different push URL; a narrow `remote.origin.fetch`; `set-url`
  then push only; a deleted remote branch; a URL with credentials (redacted);
- merge state: a conflict; `status` and `abort` before and after staging (no commit); a retry
  with the conflict untouched; partly resolved; staged markers with a clean working copy; a
  staged resolution edited again; a workflow-only conflict; push in a merge;
- conflict handoff: a conflict from pull only gives `continue_command` `prowl sync pull`; following
  it leaves the remote refs unchanged; JSON `ok: false` with `error.details` that validates
  against the schema; a Debug root shows in the prompt and the commands;
- replace: a failure in the clone with the store watching (old files and `sync.json` stay), and a
  success (the store reloads);
- no prompts: divergent histories with a sentinel `GIT_EDITOR` and a prompting askpass helper,
  under a TTY with `--json` and without a TTY;
- findings (S2): a token added, then removed and retried; a PEM key at setup, in a later commit,
  and in a hand-made commit; a clean divergent merge (no false block); a resolution that adds a
  token; an allowed and pushed line, then an unrelated edit; a blocked push with a remote-only
  file, then the recovery advice keeps that file; normal workflow text with `-` words;
- `last_run` after success and failure; the lock.

## Alternatives & decisions

| Decision | Chosen | Rejected and why |
|---|---|---|
| Name | `sync` | `backup`: the command goes in both directions |
| Backend selection | Subcommand of `setup` | `--backend git --remote …`: options of all backends on one command, checked only at run time. A guess from the URL: still implicit, and a local path can be a bare repository or a folder target |
| Conflicts | Stop, list, give a prompt | Resolve `profiles/index.json` automatically: onevcat chose to leave all resolution to the user (and an agent) |
| Setup and merge | Setup never merges or pushes; one end state | Merge or push in setup: a setup that stops has no clear state to resume |
| Unrelated histories | One merge, only after the user chose it in setup | Always allow: a remote that was replaced with a new root would merge without a question |
| Remote URL storage | `.git/config` only | A copy in `sync.json`: two records that can disagree |
| Bare `prowl sync` | Commit, pull, push | Show the status: `status` already does that |
| Merge strategy | `merge` | `rebase`: rewrites local commits of each Mac; a conflict mid-rebase is harder to report |
| Findings | Scan before the commit and the outgoing range before the push | Scan the files before the push: a blocked push has already committed the token |
| Conflict output | `error.details` in a failure envelope | `data` in a success envelope: `MERGE_CONFLICT` is a failure, and the envelope has `data` only when `ok` is true |
| Missing Git identity | Fail with a hint | A made-up identity: commits that the user did not expect in their own repository |
| Linked or nested `config/` | Refuse | Operate on the enclosing repository: `add -A` and a push can publish unrelated files |
| GUI calls the backend | Link `ProwlCLIShared` | Start the bundled CLI with `--json`: a second process and a parse step for no gain |
| Page place | Top group, after Remote Mirror | Under **Agents**: the folder also holds Global custom commands |

## Open questions

- **Resolve with Agent** in the Conflict state: choose an Agent Profile and send the conflict
  prompt to a new agent in `<root>/config`. An agent tab opens in a repository or plain
  folder of the sidebar (not checked in code), so this probably adds the folder to the
  sidebar. Decide in S3 whether that
  is acceptable, or whether a launch in a folder that is not in the sidebar is necessary.
- Edits in Prowl during a pull (101 known limit). A sync from Settings runs in the app, so the
  app knows when the merge writes files and can turn off the editors for that time. A CLI run
  cannot do this without a socket call. Decide in S3.
- Whether `--create` should also support hosts other than GitHub (for example `glab`).

## Amendments
