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
prowl sync setup git --create <repo-name> [--merge | --replace-local] [--allow-findings] [--dry-run] [--json]
prowl sync status [--json]
prowl sync [--allow-findings] [--dry-run] [--json]       # commit, pull, push
prowl sync pull [--dry-run] [--json]                     # commit, pull; never pushes
prowl sync push [--allow-findings] [--dry-run] [--json]  # commit, push; never merges
prowl sync abort [--dry-run] [--json]                    # undo a pull that stopped with a conflict
prowl sync disconnect [--dry-run] [--json]               # forget the backend; keep the files and .git
```

- The backend is a subcommand of `setup`. Options that belong to one backend are only on its
  subcommand. `prowl sync setup` without a backend lists the backends and fails.
- The other commands do not name a backend. They read the stored choice and call the backend.
- All `sync` commands are local-only, as `prowl skills`: they never open the CLI socket.
- Every command that can change files, refs, `sync.json` or the remote has `--dry-run` (see Dry
  run).

### Data root

The root is `~/.prowl`. In a Debug build of the CLI only (`#if DEBUG`, as
`ProwlPaths.debugDataDirectory`), an absolute `PROWL_DEBUG_DATA_DIRECTORY` wins, so the Debug app
and the Debug CLI that it embeds use the same `config/`, `sync.json` and lock. A release CLI
ignores the variable, as the release app does.

### Execution context

All output that names a folder or a command (text, JSON, Settings, the conflict prompt) comes
from one execution context: the resolved root and the executable that matches it.

- The CLI uses its own executable path (symlinks resolved). The app uses its bundled CLI
  (`ProwlPaths` bundled CLI path), so a Debug app gives the Debug CLI.
- A command in the output is the shell-quoted absolute executable path. When the root is not
  `~/.prowl`, the command also sets `PROWL_DEBUG_DATA_DIRECTORY`. A copied command never runs
  the installed release `prowl` against a Debug root, or the reverse.

### Stored state

`<root>/sync.json` is machine-local (outside `config/`): the way this Mac syncs is not portable.

```json
{
  "version": 1,
  "backend": "git",
  "git": {
    "branch": "main",
    "remote_branch_seen": true,
    "first_merge": { "remote": "<fingerprint>", "remote_tip": "<oid>" }
  },
  "pending_conflict": { "action": "pull", "merge_head": "<oid>", "remote": "<fingerprint>", "paths": ["profiles/index.json"] },
  "last_run": { "action": "sync", "finished_at": "2026-12-13T05:00:00Z", "result": "ok", "error_code": null }
}
```

- `setup` writes the file as its last step, only after it succeeded. A setup that stopped leaves
  no file; the Mac stays "not connected".
- The Git remote URL is not stored. `.git/config` is the record.
- A remote fingerprint is a SHA-256 of the normalized push URL (no credentials) and the branch,
  so `sync.json` has no URL. Stored consent is valid only for the destination it names.
- `remote_branch_seen` becomes true when setup finds the branch, after a first push, and after a
  fetch in `pull` or `push` that finds it (`status` does not write `sync.json`). It tells an
  empty remote (push creates the branch) from a branch that was deleted later (stop). Because the
  first push sets it, a deletion right after the first push is never re-created.
- `first_merge` records the user's choice to merge two independent sets of settings (`--merge`,
  or **Connect and Merge**): the remote fingerprint and the remote tip at that time. It allows one
  merge of unrelated histories only when the current fingerprint is the same and the recorded tip
  is in the current remote branch's history. Else it is removed, and `pull` gives
  `CHOICE_REQUIRED`. It is cleared after the merge.
- `pending_conflict` records the action that stopped in a conflict, `MERGE_HEAD`, the fingerprint
  and the unmerged paths. It is valid only while `MERGE_HEAD` and the fingerprint are the same.
  A record that does not match (for example after an external `git merge --abort` and a different
  manual merge) is removed, and the action is "unknown".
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
| `probe` (`setup --dry-run`) | Nothing outside a scratch workspace | `ls-remote`, `fetch` (into the scratch workspace), `gh repo view` | Discovery, remote inventory, visibility, ancestry; reports the setup row and the choice it needs |
| `status` | The fetch cache (connected only) | `ls-remote`, `fetch` (connected only) | See Status. Never stages, commits or merges, also in a merge |
| `setup` | `config/` (init, commit, clone), `config.sync-*`, `sync.json`, the fetch cache | `ls-remote`, `fetch`, `clone`, `gh` | Plan, then the setup row. Never merges, never pushes |
| `pull` | `config/`, the fetch cache, `sync.json` | `ls-remote`, `fetch` | Plan (with continuation), commit local, merge (branch-pair table). Never pushes |
| `push` | `config/` (commit), the fetch cache, `sync.json`, the push writes below, the remote branch | `ls-remote`, `fetch`, `push` | Plan, commit local, require the remote tip in `HEAD`'s history (else `BEHIND_REMOTE`), scan the outgoing range, conditional push. Never merges |
| `sync` | Union of `pull` and `push` | Both | `pull`, then `push` when the pull ended without a conflict |
| `abort` | `config/` (`merge --abort`), `sync.json` | None | Only when a merge is in progress; never commits |
| `disconnect` | `sync.json` | None | Removes the file |

Each operation is in two phases. The **plan** phase is read-only: discovery, preflight, the
gate decision, the remote check, the fetch (into the cache), and the simulation (below). The
**execute** phase makes only the writes of the row that the plan selected, after all its checks
passed. A dry run is the plan phase alone.

Writes that are not the user's data, and their limits:

- **The fetch cache**: `refs/prowl-sync/*` and the objects that the fetch brings into
  `config/.git/objects`. It is a cache: no operation uses it as the record of the remote, because
  each one checks the remote again first (Remote and destination). This is why `status` has no
  `--dry-run`. The cache fetch writes no other refs, no tags and no `FETCH_HEAD`.
- **Push writes**: a successful push can also update `refs/remotes/origin/<branch>` (Git does
  this through `remote.origin.fetch`), and the first push writes `branch.<branch>.remote` and
  `branch.<branch>.merge` (`--set-upstream`). These are expected and documented.
- **Clone writes**: the clone of Replace is `clone --single-branch --branch <branch> --no-tags`,
  so it has `refs/remotes/origin/<branch>` and no tags. It writes only in the `config.sync-*`
  folder until the rename.

### Scratch workspace

The simulation never writes into the real object store, the index or the working tree. It uses a
temporary folder (in `$TMPDIR`) with its own object directory and index:
`GIT_OBJECT_DIRECTORY=<scratch>/objects`, `GIT_ALTERNATE_OBJECT_DIRECTORIES=<config>/.git/objects`
(read-only use), and `GIT_INDEX_FILE=<scratch>/index`, set by the command (never inherited). In it
the command can stage the working files, write a tree and a commit object, fetch a remote tip for
an ancestry check, and run `git merge-tree --write-tree`. The folder is removed at the end, also on
failure and on cancellation. The commit scan of a real commit also stages into the scratch
workspace first, so a token that the scan blocks never becomes an object in `config/.git`.

### Dry run

`--dry-run` runs the plan phase and reports what the execute phase would do. It writes only the
fetch cache (when connected) and the scratch workspace (removed at the end). It never changes
`config/` files, the index, `HEAD`, branches, the real object store (except the fetch cache),
`sync.json`, Git config or the remote.

| Operation | The dry run reports |
|---|---|
| `setup` | The `probe` result: local and remote state, branch, visibility, the setup row, the choice it needs, scan findings in the local files |
| `pull` | Local changes that it would commit (with commit-scan findings), incoming commits and files, and the predicted conflicts |
| `push` | Local changes that it would commit, the destination, the outgoing range, push-scan findings, and whether `BEHIND_REMOTE` would stop it |
| `sync` | The `pull` report, then the `push` report for the predicted merge result |
| `abort` | The merge that it would end, and the staged and resolved changes that it would discard |
| `disconnect` | That `sync.json` goes away and that `config/` and `.git` stay |

The prediction runs in the scratch workspace: the local changes become a tree and a commit object
there, and `git merge-tree --write-tree` merges it with the fetched remote tip.

### Status

`status` has local states that come before any remote work:

| State | Content | Network |
|---|---|---|
| `not_set_up` | No `config/`, or `config/` with files and no repository: the file count and warnings | None |
| `not_connected` | A dedicated repository and no `sync.json`: branch, origin (redacted), merge state, unmerged paths | None |
| `connected` | Local part first (merge state, `pending_conflict`, changed files, warnings), then the remote part | `ls-remote`, `fetch` |

When the remote part fails (offline, authentication), `status` still succeeds and reports the
local part, with `remote: { state: "unreachable", error_code }`. A conflict stays visible, and
abort stays available, without a network.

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
- Each `pull`, `push`, `sync` and connected `status` first runs `ls-remote --heads origin
  refs/heads/<branch>` and keeps only a line whose ref name is exactly `refs/heads/<branch>` (a
  short pattern also matches `archive/<branch>`). A failure is `REMOTE_UNREACHABLE`, and no older
  ref is used in its place. Success with no exact line is a verified absent branch: the command
  deletes `refs/prowl-sync/remote/<branch>` and does not fetch. The same exact match applies to
  the inventory in `probe` and `setup`.
- When the branch exists, fetch writes only the private ref: `fetch --no-tags
  --no-write-fetch-head --no-auto-maintenance --refmap= origin
  +refs/heads/<branch>:refs/prowl-sync/remote/<branch>`. The empty `--refmap=` stops Git from also
  updating `refs/remotes/origin/*` through `remote.origin.fetch`. `push` fetches too, so a
  push-only run and a run after `set-url` use a current remote tip.
- Push is conditional on the remote tip that the run checked and scanned. The command keeps the
  expected old OID (or "absent") and the scanned local OID from the plan through the scan, the
  approval and the push: `push --force-with-lease=refs/heads/<branch>:<expected old OID>
  origin <scanned OID>:refs/heads/<branch>` (an empty expected value for "absent"), with
  `--set-upstream` the first time. The lease is only a condition: the plan already checked that
  the expected tip is in the scanned commit's history, so the update is a fast-forward. When the
  remote branch moved, was deleted, was rewound or was created after the check, Git rejects the
  push and the remote does not change; that is `PUSH_REJECTED`. The push sends the scanned OID,
  never a later `HEAD`.
- Remote inventory in `probe` and `setup`: `ls-remote --heads <url>` lists the branches, and
  `ls-remote --symref <url> HEAD` gives the default branch. No heads: an empty remote, and the
  branch is `--branch`, else `main`. With heads, the branch is `--branch`, else the default
  branch, else `main` when it is in the list, else `BRANCH_REQUIRED` with the list (a remote with
  branches and a broken `HEAD`). A given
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
| Has commits | No merge base, valid `first_merge` | `merge --no-edit --allow-unrelated-histories`, then clear `first_merge` | `BEHIND_REMOTE` |
| Has commits | No merge base, no valid `first_merge` | `CHOICE_REQUIRED` (run setup again with `--merge` or `--replace-local`) | `BEHIND_REMOTE` |

A merge that stops with conflicts records `pending_conflict` and ends with `MERGE_CONFLICT`.

### Setup

Setup makes the gate decision in its plan phase (see Gate), so it never commits during a merge
or another Git operation. Setup never merges and never pushes. Every row ends in the same state, **connected**: a
dedicated repository on `<branch>`, `origin` set, `.gitignore` present, local files committed,
`sync.json` written. What is still to do (a first push, a first merge) is the work of the next
`prowl sync`, and `status` shows it ("not pushed yet", "first merge pending"). Each step is safe
to repeat, so a setup that stopped and runs again reaches the same state.

| `config/` | Remote | Action |
|---|---|---|
| Missing or empty | Has the branch | Clone (see Replace) |
| Missing or empty | Empty | `init -b <branch>`, set `origin`, `.gitignore` |
| Has files (not a repo, unborn, or with commits) | Empty | Scan, `init -b <branch>` when needed, `.gitignore`, commit, set `origin` |
| Has files (not a repo, unborn, or with commits) | Has the branch | Scan, `init` when needed, `.gitignore`, commit, set `origin` (`ORIGIN_MISMATCH` when it is a different URL), fetch. Then the choice rule below |

**Choice rule.** It uses the pair of histories, not the steps that ran before, so it gives the
same result on each retry. The plan phase decides it, also in `probe`: a `config/` that is not a
repository (or is unborn) has no history, so there is no merge base. For a repository with
commits, the plan fetches the remote tip into the scratch workspace and computes the merge base
with the local `HEAD`. When that fetch fails, the choice is "unknown": `probe` reports it, and
setup stops with `REMOTE_UNREACHABLE` before any write. When local `HEAD` and the remote branch
have a merge base, there is no choice to make. When they have none (two independent sets
of settings, also a repository that the user made by hand):

- without `--merge` or `--replace-local`: `CHOICE_REQUIRED`, and setup does not write `sync.json`;
- `--merge`: `first_merge` is written for this destination and remote tip, and the first `prowl
  sync` merges;
- `--replace-local`: clone (see Replace).

`--merge` and `--replace-local` are legal on each retry and with `--create`; with no remote
branch they have no effect.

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

### Gate

Every operation that can commit (`setup`, `pull`, `push`, `sync`) makes one gate decision in its
plan phase. The gate is a decision only: it reads the Git state and gives **stop**, **continue**
(a merge to finish) or **normal**. It never stages or commits. `status`, `probe`, `abort` and
`disconnect` never stage or commit. A dry run reports the decision.

- Another operation in progress (rebase, cherry-pick, revert, bisect): `GIT_OPERATION_IN_PROGRESS`.
- A merge in progress (`MERGE_HEAD`) or unmerged entries in the index:
  - `setup` and `push`: `MERGE_IN_PROGRESS` (finish it with `pull` or `sync`, or abort it). No
    change, also not to `origin` or `sync.json`.
  - `pull` and `sync`: continuation, below.
- No merge: **normal**. The "commit local" step of the operation's row then stages with `git add
  -A` and commits when the tree changed, in the execute phase, after the row's checks (for
  setup: origin, branch, scan) passed. A setup that stops with `ORIGIN_MISMATCH` or
  `UNEXPECTED_BRANCH` has made no commit.

### Continuation

Only `pull` and `sync`, in a merge:

- Unmerged entries (`git ls-files -u`): `MERGE_CONFLICT`, with the paths and the prompt. No
  staging.
- No unmerged entries, but working files differ from the index: `RESOLUTION_NOT_STAGED` with the
  paths. The command never stages during a merge.
- No unmerged entries and a clean working tree: for each path of a valid `pending_conflict` and
  each staged path that differs from `HEAD`:
  - a stage-0 index entry: read the **staged** blob (`git cat-file blob :<path>`) and look for
    conflict markers (`<<<<<<<`, `=======`, `>>>>>>>` at a line start);
  - no index entry: the path was resolved as deleted, which is a valid resolution;
  - a read that fails for another reason: `GIT_READ_FAILED`.

  A path with markers is `MERGE_CONFLICT` with that path. Else complete the merge with `commit
  --no-edit`, clear `pending_conflict`, and continue the requested action.

Git's index is the list of conflicts. The 101 notice in Settings shows only the settings files
that the store cannot read: workflow files and `.gitignore` can conflict too, and a
modify/delete conflict leaves a readable file.

`abort` runs `git merge --abort` when a merge is in progress, clears `pending_conflict`, and does
nothing otherwise.

### Conflict handoff

`MERGE_CONFLICT` is a failure: the exit code is not zero, and with `--json` the envelope has
`ok: false` and `error.code: "MERGE_CONFLICT"`. `error.details` holds `paths` (each with its
conflict kind from the stages in `git ls-files -u`: both modified (1, 2, 3), both added (2, 3),
deleted by us (1, 3), deleted by them (1, 2), added by us (2), added by them (3), or other),
`continue_command`, `abort_command` and `resolve_prompt`. The first merge of two Macs gives "both
added" for `profiles/index.json`. The text output lists the paths and ends with the prompt.

The continue command is the action of a valid `pending_conflict`: `pull` after a pull, `sync`
after a sync. When there is no valid record, it is `pull`, so a resolution never publishes
without a request. Both commands come from the execution context (see Execution context).

The prompt says:

- the folder (`<root>/config`) and the paths with their conflict kinds;
- what the files are: one Agent Profile per `profiles/<uuid>/profile.json` (JSON),
  `profiles/index.json` with `order` (a hint for the menu order; each ID once) and `did_seed`,
  `commands.json`, `workflow-preferences.json`, and the workflow bundles;
- the rules: keep valid JSON; remove all conflict markers; do not change files outside the
  folder; do not commit; stage each resolved file with `git add <file>`, or `git rm <file>` to
  accept a deletion;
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
2. **Before each push**, it scans the outgoing range: `git log -p --remerge-diff <expected old
   OID>..<scanned OID>` from the plan of the same run, or all of `<scanned OID>` on a first push. `--remerge-diff` shows what a merge commit adds beyond its parents (a conflict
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
- An allowance is for one outgoing range at one destination. The CLI `--allow-findings` applies
  inside the run that scanned. Settings passes the remote fingerprint, the remote tip and `HEAD`
  that its sheet showed; when one of them changed, the push stops and the sheet shows the new
  scan.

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
| Connect needs a choice | `probe` reported that a choice is necessary (no merge base, not file presence): **Connect and Merge** (default; `setup --merge`, then `sync`) and **Replace This Mac's Settings** (lists the profiles that go away). **Cancel** makes no change |
| Connected | Remote (no credentials), branch, visibility, `last_run`, ahead and behind counts, "not pushed yet" or "first merge pending", changed files (folded list), warnings (`LINKED_CONTENT`, home paths). **Sync Now** with a menu for **Pull Only** and **Push Only**; **Disconnect** |
| Syncing | The current step and **Cancel** |
| Conflict | From the index and a valid `pending_conflict`, also after the page or the app opens again and offline: the paths with **Show in Finder**, **Copy Prompt**, **Abort Pull**, and the continue button that matches the action (**Continue Pull** or **Continue Sync**) |
| Findings | A sheet with commit, file, line, kind and masked value, for one outgoing range; **Push Anyway** and **Cancel**. Commit findings have no **Anyway**: the user removes the value |
| Error | The message and the fix for each error code |

Each button has a tooltip. The page runs `status` when it opens ("Checking…", cancelled when the
page closes). One lock (`<root>/sync.lock`) serializes all operations of CLI and app.

## Slices

| Slice | Content |
|---|---|
| S1 | Backend interface, Git backend, all operations of the table, discovery and boundary, no-prompt rules, remote and branch-pair rules, setup (all rows, `--create`, `--merge`, `--replace-local`, `--dry-run`), Replace, gate and continuation, dry run, status states, execution context, conflict handoff, lock, `sync.json`, the root watched by the store, contract (`docs-ai/013-prowl-cli/contracts/sync.md`, `cli-output-schema.json`, version `prowl.cli.sync.v1`), `docs/components/cli.md`, `sync-settings.md`, the `prowl-cli` skill |
| S2 | Findings: commit scan and push scan |
| S3 | Settings › Sync, `ConfigSyncClient`, reducer tests, `docs/components/settings.md`, Debug visual check of each state |

Until S2 ships, the docs say that S1 does not scan. S3 needs S2: the GUI must not push without
the scan.

The `prowl-cli` skill gets `sync` in the command set (local-only) and a recipe: run
`prowl sync status --json` first, and `--dry-run` before a pull, push or sync that the user did not
ask for by name; never pass `--allow-findings`, `--merge` or `--replace-local` without the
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
  `--merge` reach a merge or a conflict; independent roots without it give `CHOICE_REQUIRED`;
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
- gate: setup again with unmerged entries and with a staged resolution (index, refs, `origin`,
  `MERGE_HEAD` and `sync.json` do not change);
- consent: change `origin` to an independent root before the first sync (`CHOICE_REQUIRED`); a
  change of destination with the same tips while the findings sheet is open; an external `git
  merge --abort`, then a different manual conflict (action "unknown", continue is `pull`);
- retry: stop `setup --merge` after the commit with a non-empty remote, setup again, reach the
  first merge; `--create` with an existing private non-empty repository;
- remote absent: an empty setup without `--branch` gives `main`; first sync; delete the remote
  branch; push again (no re-creation); an unreachable remote is not an absent branch;
- fetch isolation: with the normal wildcard `remote.origin.fetch` and a custom one, a cache fetch
  changes only `refs/prowl-sync/*` (no tags, no `FETCH_HEAD`, no `refs/remotes/*`);
- conflict kinds: accept a deletion with `git rm`; an add/add `profiles/index.json` through JSON,
  prompt and continuation;
- execution context: with a release `prowl` first on `PATH`, run the copied continue and abort
  commands of a Debug root; the production folder and remote do not change;
- status: `status --json` and the page with no `sync.json`, with no repository, and offline with
  a conflict (local part and abort are there);
- dry run: each operation with `--dry-run` leaves files, index, branches, `sync.json` and the
  remote unchanged; a predicted conflict matches the conflict of the real pull;
- plan and execute: a fresh setup; a dirty repository with a wrong origin and one on a wrong branch
  (no commit); each dry-run variant leaves the real index, `HEAD`, refs and Git config unchanged;
- scratch workspace: preview and a blocked commit with a unique sentinel token blob; afterwards
  `git cat-file -e` does not find it in `config/.git`; on success, refusal and cancellation;
- setup ancestry: the same local repository against an unseen descendant of its history (no
  choice) and an independent root (choice), with cancellation leaving no local writes;
- exact ref: `archive/main` without `main`, and both present;
- conditional push: delete or rewind the remote branch between the scan and the push, and create
  it after an "absent" check; each push is rejected and the remote does not change;
- clone and push writes: compare refs and config before and after a clone and a first push with
  the documented list;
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
