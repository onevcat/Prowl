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
- Automatic or scheduled sync from the CLI. The app syncs automatically while it is open (S5,
  amendment 006); the CLI syncs only when it runs.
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
- Every command that can change data has `--dry-run` (see Dry run).

### Data root

The root is `~/.prowl`. In a Debug build of the CLI only (`#if DEBUG`, as
`ProwlPaths.debugDataDirectory`), an absolute `PROWL_DEBUG_DATA_DIRECTORY` wins, so the Debug app
and the Debug CLI that it embeds use the same folder. Output that names a folder uses the
resolved root, and a command in the output adds the variable when the root is not `~/.prowl`.

### Stored state

`<root>/sync.json` is machine-local (outside `config/`): the way this Mac syncs is not portable.

```json
{
  "version": 1,
  "backend": "git",
  "git": { "branch": "main", "remote_branch_seen": true, "first_merge": true },
  "pending_conflict": { "action": "pull", "paths": ["profiles/index.json"] },
  "last_run": { "action": "sync", "finished_at": "2026-12-13T05:00:00Z", "result": "ok", "error_code": null }
}
```

- `setup` writes the file as its last step, only after it succeeded. A setup that stopped leaves
  no file; the Mac stays "not connected".
- The Git remote URL is not stored. `.git/config` is the record.
- `remote_branch_seen` becomes true when setup finds the branch, after a first push, and after a
  fetch that finds it. It tells an empty remote (push creates the branch) from a branch that
  was deleted later (stop).
- `first_merge` records the user's choice to merge two independent sets of settings (`--merge`,
  or **Connect and Merge**). It allows one merge of unrelated histories and is cleared after it.
- `pending_conflict` records the action that stopped in a conflict and the unmerged paths. A
  record without a merge in progress is removed.
- A setup that changes `origin` removes `first_merge` and `pending_conflict`: they were for the
  old remote.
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

| Operation | Writes | Steps |
|---|---|---|
| `probe` (`setup --dry-run`) | The fetch cache | Discovery, remote inventory, visibility, ancestry; reports the setup row and the choice it needs |
| `status` | The fetch cache (connected only) | See Status. Never stages, commits or merges |
| `setup` | `config/` (init, commit, clone), `config.sync-*`, `sync.json`, the fetch cache | See Setup. Never merges, never pushes |
| `pull` | `config/`, the fetch cache, `sync.json` | Gate (with continuation), commit local, fetch, merge (branch-pair table). Never pushes |
| `push` | `config/` (commit), the fetch cache, `sync.json`, the remote branch | Gate, commit local, fetch, require the remote tip in `HEAD`'s history (else `BEHIND_REMOTE`), scan the outgoing range, push. Never merges |
| `sync` | Union of `pull` and `push` | `pull`, then `push` when the pull ended without a conflict |
| `abort` | `config/` (`merge --abort`), `sync.json` | Only when a merge is in progress; never commits |
| `disconnect` | `sync.json` | Removes the file |

**Checks first, writes after.** Each operation does all its checks (discovery, preflight, the
gate decision, the remote check, the scan) before its first write. An operation that stops on a
check has changed nothing except the fetch cache.

**The fetch cache** is `refs/prowl-sync/*` and the objects that a fetch brings in. No operation
uses it as the record of the remote: each one checks the remote again first. So `status` needs
no `--dry-run`.

### Dry run

`--dry-run` runs the checks and reports what the operation would do. It never changes `config/`
files, the index, `HEAD`, branches, `sync.json`, Git config or the remote.

| Operation | The dry run reports |
|---|---|
| `setup` | The `probe` result: local and remote state, branch, visibility, the setup row, the choice it needs, scan findings |
| `pull` | Local changes that it would commit (with scan findings), incoming commits and files, and the predicted conflicts |
| `push` | Local changes that it would commit, the destination, the outgoing range, scan findings, and whether `BEHIND_REMOTE` would stop it |
| `sync` | The `pull` report, then the `push` report |
| `abort` | The merge that it would end, and the staged changes that it would discard |
| `disconnect` | That `sync.json` goes away and that `config/` and `.git` stay |

The prediction stages the local changes into a temporary index (`GIT_INDEX_FILE`, set by the
command), writes a tree and a commit object with no ref, and runs `git merge-tree --write-tree`
against the fetched remote tip. This can leave unreferenced objects in `config/.git`. They are
never pushed (a push sends only reachable objects), and `git gc` removes them.

### Status

| State | Content | Network |
|---|---|---|
| `not_set_up` | No `config/`, or `config/` with files and no repository: the file count and warnings | None |
| `not_connected` | A dedicated repository and no `sync.json`: branch, origin (redacted), merge state | None |
| `connected` | Local part first (merge state, `pending_conflict`, changed files, warnings), then the remote part | `ls-remote`, `fetch` |

When the remote part fails (offline, authentication), `status` still succeeds and reports the
local part, with `remote: { state: "unreachable", error_code }`. A conflict stays visible, and
abort stays available, without a network.

### Discovery and Git boundary

Discovery runs first, without Git ceilings, and makes no change:

1. `lstat(config/)`: a link is `CONFIG_NOT_DEDICATED`. Missing is a valid state for setup.
2. Enclosing repository: `git rev-parse --show-toplevel`, run in `config/` or, when it is
   missing, in its nearest folder that exists. A result that is not `config/` itself is
   `CONFIG_IN_OTHER_REPOSITORY`: the dotfiles setup of the guide stays manual.
3. A repository in `config/` must have a real `config/.git` folder (not a `gitdir:` file).
4. Every link in the `config/` tree (for example the `config/workflows` link that 101 makes for
   a linked install) is a `LINKED_CONTENT` warning: Git stores the link, not the content, so the
   backup is incomplete. `probe`, `setup`, `status` and Settings show it.

After discovery, each Git call has an environment with the inherited `GIT_*` variables removed,
`GIT_CEILING_DIRECTORIES` set to the parent of `config/` (or of the clone folder), and explicit
`--git-dir=<repo>/.git --work-tree=<repo>`.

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
  give the same single URL, else `PUSH_URL_UNSUPPORTED`. So the fetch, the scan base, the
  visibility check and the push use the same repository.
- Each `pull`, `push`, `sync` and connected `status` first runs `ls-remote --heads origin
  refs/heads/<branch>` and keeps only the line whose name is exactly `refs/heads/<branch>`.
  A failure is `REMOTE_UNREACHABLE`. No exact line is a verified absent branch: no fetch.
- Fetch writes only the cache: `fetch --no-tags --no-write-fetch-head --refmap= origin
  +refs/heads/<branch>:refs/prowl-sync/remote/<branch>`. The empty `--refmap=` stops Git from also
  updating `refs/remotes/origin/*`. `push` fetches too, so a push-only run uses a current tip.
- Push: `push --force-with-lease=refs/heads/<branch>:<fetched tip, or empty when absent> origin
  HEAD:refs/heads/<branch>`, with `--set-upstream` the first time. The lease is a condition, not
  a force: the check before it requires the fetched tip in `HEAD`'s history. A remote that
  changed after the fetch rejects the push: `PUSH_REJECTED`.
- Remote inventory in `probe` and `setup`: `ls-remote --heads <url>` lists the branches and
  `ls-remote --symref <url> HEAD` gives the default branch. An empty remote uses `--branch`, else
  `main`. A non-empty remote uses `--branch`, else the default branch, else `main` when it
  exists, else `BRANCH_REQUIRED` with the list. A `--branch` that a non-empty remote does not
  have is `BRANCH_NOT_FOUND`.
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
| Has commits | Absent, `remote_branch_seen` false | Nothing | First push |
| Any | Absent, `remote_branch_seen` true | `REMOTE_BRANCH_MISSING` | `REMOTE_BRANCH_MISSING` (no push re-creates a deleted branch) |
| Unborn | Present | Check out `R` | Nothing to push |
| Has commits | `R` in `L`'s history | Nothing | Push `R..L` |
| Has commits | `L` in `R`'s history | Fast-forward | `BEHIND_REMOTE` |
| Has commits | Both moved, with a merge base | `merge --no-edit` | `BEHIND_REMOTE` |
| Has commits | No merge base, `first_merge` | `merge --no-edit --allow-unrelated-histories`, then clear `first_merge` | `BEHIND_REMOTE` |
| Has commits | No merge base, no `first_merge` | `CHOICE_REQUIRED` (run setup again with `--merge` or `--replace-local`) | `BEHIND_REMOTE` |

A merge that stops with conflicts records `pending_conflict` and ends with `MERGE_CONFLICT`.

### Setup

Setup never merges and never pushes. Every row ends in the same state, **connected**: a
dedicated repository on `<branch>`, `origin` set, `.DS_Store` in `.git/info/exclude`, local
files committed, `sync.json` written. A first push or a first merge is the work of the next
`prowl sync`, and `status` shows it ("not pushed yet", "first merge pending"). Each step is safe
to repeat, so a setup that stopped and runs again reaches the same state.

| `config/` | Remote | Action |
|---|---|---|
| Missing or empty | Has the branch | Clone (see Replace) |
| Missing or empty | Empty | `init -b <branch>`, set `origin` |
| Has files | Empty | Scan, `init -b <branch>` when needed, commit, set `origin` |
| Has files | Has the branch | Scan, `init` when needed, commit, set `origin` (`ORIGIN_MISMATCH` when it is a different URL), fetch, then the choice rule |

**Choice rule.** It uses the pair of histories, so it gives the same result on each retry. A
`config/` with no commits has no merge base with the remote. For a repository with commits,
setup (and `probe`) fetches the remote tip into the cache and computes the merge base. With a
merge base, there is no choice. Without one (two independent sets of settings, also a
repository that the user made by hand):

- without `--merge` or `--replace-local`: `CHOICE_REQUIRED`; setup does not write `sync.json`;
- `--merge`: `first_merge` is written, and the first `prowl sync` merges;
- `--replace-local`: clone (see Replace).

`--merge` and `--replace-local` are legal on each retry and with `--create`.

`--create <name>`: setup first runs `gh repo view <name>`. An existing private repository is
used as `setup git <its URL>` would; a public one is `REMOTE_PUBLIC`. Else `gh repo create <name>
--private`. A repeated setup never makes a second repository. Without `gh`: `GH_NOT_FOUND`.

Scan findings stop setup before any change (also before `--create`), unless `--allow-findings`.

### Replace

A clone never makes `config/` missing or partial while it runs:

1. Clone into `<root>/config.sync-<uuid>/` (same volume): `clone --single-branch --branch
   <branch> --no-tags`, with the boundary rules.
2. Check the clone: the branch is checked out, and the clone is not empty.
3. When `config/` exists, rename it to `<root>/config.sync-old-<uuid>/`. Rename the clone to
   `config/`.
4. Move the old folder (when there is one) to the Trash. Write `sync.json`.

A failure in step 1 or 2 removes the temporary folder and leaves `config/` and `sync.json` as
they were. A failure between the renames moves the old folder back.

The app must follow the replaced folder. Today `UserGlobalSettingsStore.watchedPaths()` does not
include the root (`UserGlobalSettingsKey.swift:124` re-arms with those paths only), so a
`config/` that comes into place by a rename is not seen until a restart. S1 adds the root to the
watched paths and tests a replace while the store watches.

### Gate and continuation

Before any write, `setup`, `pull`, `push` and `sync` read the Git state. The gate only decides;
it never stages or commits:

- Another operation in progress (rebase, cherry-pick, revert, bisect): `GIT_OPERATION_IN_PROGRESS`.
- A merge in progress (`MERGE_HEAD`) or unmerged entries:
  - `setup` and `push`: `MERGE_IN_PROGRESS` (finish it with `pull` or `sync`, or abort it). No
    change.
  - `pull` and `sync`: continuation, below.
- No merge: the "commit local" step stages with `git add -A` and commits when the tree changed,
  after all checks of the operation passed.

Continuation, for `pull` and `sync` in a merge (the command never stages during a merge):

- Unmerged entries (`git ls-files -u`): `MERGE_CONFLICT`, with the paths and the prompt.
- Working files differ from the index: `RESOLUTION_NOT_STAGED` with the paths.
- Else, check the **staged** content of the `pending_conflict` paths and of each staged path
  that differs from `HEAD` for conflict markers (`<<<<<<<`, `=======`, `>>>>>>>` at a line
  start). A path with no index entry was resolved as deleted, which is valid. A path with
  markers is `MERGE_CONFLICT`. Else complete the merge with `commit --no-edit`, clear
  `pending_conflict`, and continue the requested action.

Git's index is the list of conflicts. The 101 notice in Settings shows only the settings files
that the store cannot read: workflow files can conflict too, and a
modify/delete conflict leaves a readable file.

`abort` runs `git merge --abort` when a merge is in progress, clears `pending_conflict`, and does
nothing otherwise.

### Conflict handoff

`MERGE_CONFLICT` is a failure: the exit code is not zero, and with `--json` the envelope has
`ok: false` and `error.code: "MERGE_CONFLICT"`. `error.details` holds `paths` (each with its
kind from the stages in `git ls-files -u`: both modified, both added, deleted by us, deleted by
them, or other), `continue_command`, `abort_command` and `resolve_prompt`. The first merge of two
Macs gives "both added" for `profiles/index.json`. The text output lists the paths and ends with
the prompt.

The continue command is the action in `pending_conflict`: `prowl sync pull` after a pull, `prowl
sync` after a sync, and `prowl sync pull` when there is no record, so a resolution never
publishes without a request.

The prompt says:

- the folder (`<root>/config`) and the paths with their kinds;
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

1. **Before each commit that the command makes** (not a merge commit), it scans the added lines
   of the staged diff. A finding stops the commit, so nothing goes into history. The user removes
   the value and runs the command again.
2. **Before each push**, it scans the outgoing range: `git log -p --remerge-diff <fetched
   tip>..HEAD`, or all of `HEAD` on a first push. `--remerge-diff` shows what a merge commit adds
   beyond its parents (a conflict resolution). This also finds tokens in commits made by hand.

A push finding is `FINDINGS_BLOCK_PUSH` with commit, file, line and kind (value masked). The
advice: `git reset --soft <fetched tip>`, remove the value, run the command again. This is safe
because the push already checked that the fetched tip is in `HEAD`'s history, so the working
tree keeps the remote's changes. On a first push there is no remote tip; the advice is a prompt
for an agent to rewrite the local commits that hold the value. The command does not rewrite
history itself.

Rules:

- Token patterns block. Each needs a token boundary before it (start, or a character that is not
  a letter, digit, `_` or `-`) and a minimum length after the prefix: `ghp_`, `gho_`, `ghu_`,
  `ghs_`, `github_pat_`, `sk-ant-`, `sk-`, `xox[abprs]-` (20 characters from `[A-Za-z0-9_-]`);
  `AKIA` (16 upper-case letters and digits).
- A private key header is a whole-line rule: `-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY-----`.
- Home paths (`/Users/<name>/`) are warnings, not blocks: a workflow can need a path.
- `--allow-findings` applies to the run that scanned. Settings passes the `HEAD` and the remote
  tip that its sheet showed; when one changed, the push stops and the sheet shows a new scan.

### Settings › Sync

A new section `SettingsSection.sync`, label **Sync**, `arrow.triangle.2.circlepath`, in the top
group after **Remote Mirror**. `SyncSettingsFeature` owns the page. It calls the shared backend
through a `ConfigSyncClient` dependency (the client runs Git and file work off the main actor;
it does not wrap `@Shared`). The app does not start the `prowl` CLI: it links `ProwlCLIShared`,
so both use the same operations, `sync.json` and `<root>/sync.lock`. A CLI run while the page
syncs gives `SYNC_BUSY`, and the reverse.

| State | Content |
|---|---|
| Not connected | One paragraph about what syncs and what stays on this Mac (link to the guide). Backend picker (only **Git**). **Remote URL** and **Branch** fields, or **Create a private GitHub repository** with a name field (on when `gh` is signed in). **Connect** runs `probe` first |
| Connect needs a choice | `probe` found no merge base: **Connect and Merge** (default; `setup --merge`, then `sync`) and **Replace This Mac's Settings** (lists the profiles that go away). **Cancel** makes no change |
| Connected | Remote (no credentials), branch, visibility, `last_run`, ahead and behind counts, "not pushed yet" or "first merge pending", changed files (folded list), warnings. **Sync Now** with a menu for **Pull Only** and **Push Only**; **Disconnect** |
| Syncing | The current step and **Cancel** |
| Conflict | From the index and `pending_conflict`, also after a reopen and offline: the paths with **Show in Finder**, **Copy Prompt**, **Abort Pull**, and **Continue Pull** or **Continue Sync** to match the action |
| Findings | A sheet with commit, file, line, kind and masked value; **Push Anyway** and **Cancel**. Commit findings have no **Anyway**: the user removes the value |
| Error | The message and the fix for each error code |

Each button has a tooltip. The page runs `status` when it opens ("Checking…", cancelled when the
page closes).

## Slices

| Slice | Content |
|---|---|
| S1 | Connect: backend interface, Git backend, discovery and boundary, no-prompt rules, setup (all rows, `--create`, `--merge`, `--replace-local`, `--dry-run`), Replace, `status`, `disconnect`, lock, `sync.json`, the root watched by the store, contract (`docs-ai/013-prowl-cli/contracts/sync.md`, `cli-output-schema.json`, `prowl.cli.sync.v1`), `docs/components/cli.md` |
| S2 | Sync: `pull`, `push`, `sync`, `abort` with `--dry-run`, branch pairs, gate and continuation, conflict handoff, conditional push, `sync-settings.md`, the `prowl-cli` skill |
| S3 | Findings: commit scan and push scan |
| S4 | Settings › Sync, `ConfigSyncClient`, reducer tests, `docs/components/settings.md`, Debug visual check of each state |
| S5 | Automatic sync while the app is open: triggers, loop avoidance, pause, one notification, sidebar badge ([006-s5-auto-sync-plan.md](006-s5-auto-sync-plan.md)) |

S1 to S3 ship as one release: until S3, a push has no scan. S4 needs S3: the GUI must not push
without the scan.

The `prowl-cli` skill gets `sync` in the command set (local-only) and a recipe: run
`prowl sync status --json` first, and `--dry-run` before a pull, push or sync that the user did not
ask for by name; never pass `--allow-findings`, `--merge` or `--replace-local` without the
user's consent; on `MERGE_CONFLICT`, read `error.details`, show the paths and `resolve_prompt` to the user,
or resolve the files when the user asks for it, and then run `continue_command` (never a
command that pushes when the stopped action was a pull).

### Tests

CLI unit tests with real `git` in temporary folders and local bare repositories as remotes (no
network). Each test checks the files, refs and remote tree, not only the exit code:

- setup: each row; a fresh root with no `config/`; a repeated setup after a stop after `init` and
  after the commit (same end state); `CHOICE_REQUIRED`, then a retry with `--merge`; `--create`
  with a fake `gh` (exists, does not exist, public) and exactly one creation;
- first sync: empty and empty, then a first edit is pushed; independent roots with `--merge`
  reach a merge or an add/add conflict on `profiles/index.json`;
- discovery: `config/` as a link; `config/` (with and without a repository) under a dotfiles
  repository is refused and the parent repository does not change; a `config/workflows` link
  gives `LINKED_CONTENT`;
- remote: a remote with `trunk`; an empty remote without `--branch` gives `main`; detached
  `HEAD`; a deleted remote branch is not re-created; an unreachable remote is not an absent
  branch; `archive/main` without `main`; a URL with credentials is redacted;
- gate and continuation: a conflict; `status` and `abort` in a merge (no commit); a retry with the
  conflict untouched; staged markers; a resolution not staged; accept a deletion with `git rm`;
  a workflow-only conflict; `push` and `setup` in a merge make no change;
- conflict handoff: a conflict from pull only gives `prowl sync pull` as the continue command;
  JSON `ok: false` with `error.details` that validates against the schema;
- replace: a failure in the clone with the store watching (old files and `sync.json` stay), and a
  success (the store reloads);
- no prompts: divergent histories with a sentinel `GIT_EDITOR` and a prompting askpass helper;
- dry run: each operation leaves files, index, branches, `sync.json` and the remote unchanged;
  a predicted conflict matches the conflict of the real pull;
- fetch: the cache fetch changes only `refs/prowl-sync/*`;
- findings (S3): a token added, then removed and retried; a PEM key; a token in a hand-made commit;
  a blocked push, then the advice keeps a remote-only file; normal workflow text with `-` words;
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
| Dry-run objects | Accept unreferenced objects in `config/.git` | A scratch object store: much more machinery for objects that are never pushed and that `git gc` removes |
| Stored consent | Removed when setup changes `origin` | Bind it to a fingerprint of the remote and commit IDs: guards cases (a changed remote between setup and the first sync) that a normal user does not reach |
| GUI calls the backend | Link `ProwlCLIShared` | Start the bundled CLI with `--json`: a second process and a parse step for no gain |
| Page place | Top group, after Remote Mirror | Under **Agents**: the folder also holds Global custom commands |

## Open questions

- **Resolve with Agent** in the Conflict state: choose an Agent Profile and send the conflict
  prompt to a new agent in `<root>/config`. An agent tab opens in a repository or plain
  folder of the sidebar (not checked in code), so this probably adds the folder to the
  sidebar. Decide in S4 whether that
  is acceptable, or whether a launch in a folder that is not in the sidebar is necessary.
- Edits in Prowl during a pull (101 known limit). A sync from Settings runs in the app, so the
  app knows when the merge writes files and can turn off the editors for that time. A CLI run
  cannot do this without a socket call. Decide in S4.
- Whether `--create` should also support hosts other than GitHub (for example `glab`).

## Amendments
- Updated 2026-12-13: four slices instead of three, and `.DS_Store` goes in `.git/info/exclude` instead of a committed `.gitignore` — see [002-s1-connect.md](002-s1-connect.md)
- Updated 2026-12-13: S2 ships `pull`, `push`, `sync` and `abort` — see [003-s2-sync.md](003-s2-sync.md)
- Updated 2026-12-13: S3 ships the findings scan — see [004-s3-findings.md](004-s3-findings.md)
- Updated 2026-12-13: S4 ships Settings › Sync — see [005-s4-settings.md](005-s4-settings.md)
- Updated 2026-12-13: S5 plan, automatic sync while the app is open (replaces the non-goal for the
  app) — see [006-s5-auto-sync-plan.md](006-s5-auto-sync-plan.md)
- Updated 2026-12-17: opt-in instructions and skills for Dedicated Homes — see [007-dedicated-home-files.md](007-dedicated-home-files.md)
