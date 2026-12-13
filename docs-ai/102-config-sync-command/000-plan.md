# 102 — Config Sync (`prowl sync` and Settings › Sync): Plan

| | |
| --- | --- |
| **Status** | Planned |
| **Anchor date** | 2026-12-13 |
| **Primary PRs** | (fill in as they merge) |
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
- The command does the second-Mac merge, resolves the usual `profiles/index.json` conflict,
  and stops a push that contains a token.
- It works with Prowl open or closed, and it is safe for an agent to run (no prompts that
  wait for input when there is no terminal).
- A Settings page, **Sync**, gives the same functions to a user who does not use the CLI:
  connect, see the state, sync now, resolve the usual problems.

### Non-goals

- Automatic or scheduled sync (for example, sync at launch). The Settings page makes it
  possible later; it is not in this plan.
- Backends other than Git. iCloud Drive and Syncthing sync a folder without a command; the
  guide covers them.
- Sync of anything outside `~/.prowl/config/`.
- A fix for an edit in Prowl at the moment of a pull (101 known limit; see Open questions).

## Design / Approach

### Command surface

```bash
prowl sync setup git <remote-url> [--branch <name>] [--replace-local] [--json]
prowl sync setup git --create <repo-name> [--replace-local] [--json]   # private GitHub repo, through gh
prowl sync status [--json]
prowl sync [--allow-findings] [--json]           # commit, pull, push
prowl sync pull [--json]                         # commit, pull
prowl sync push [--allow-findings] [--json]      # commit, push
prowl sync disconnect [--json]                   # forget the backend; keep files and .git
```

- The backend is a subcommand of `setup`. Options that belong to one backend are only on its
  subcommand. `prowl sync setup` without a backend lists the backends and fails.
- `status`, bare `sync`, `pull`, `push` and `disconnect` do not name a backend. They read the
  stored choice and call the backend.
- All `sync` commands are local-only, as `prowl skills`: they never open the CLI socket.
- `pull` and `push` commit local changes first: Git refuses a merge over changed tracked
  files, and a push without the commit sends old data.

### Stored choice

`~/.prowl/sync.json` is machine-local (outside `config/`): the way this Mac syncs is not
portable.

```json
{ "version": 1, "backend": "git", "git": { "branch": "main" } }
```

The Git remote URL is not stored here. `.git/config` is the record, so a remote that the user
changes with `git remote set-url` shows in `status`. When `config/` is a Git repository and
`sync.json` does not exist, `status` reports "Git repository, not connected" and the other
commands fail until the user runs `setup git`. The command never adopts a repository silently.

### Backend interface

`Shared/Sources/ProwlCLIShared/ConfigSync/` holds a `ConfigSyncBackend` protocol (`status`,
`setup`, `commit`, `pull`, `push`) and `GitConfigSyncBackend`. It is in the shared module so a
later Settings UI uses the same code. `GitConfigSyncBackend` runs `/usr/bin/git` (or `git` on
`PATH`) through `Process`, with `-C <config>` on each call. A `GitRunner` seam makes the
process call replaceable in tests.

### `setup git` by the state of this Mac

| `config/` | Remote | Action |
|---|---|---|
| Missing or empty | Any | Clone into `config/` |
| Has files, not a repo | Empty | `init -b <branch>`, commit, push |
| Has files, not a repo | Has commits | Commit local, fetch, merge with `--allow-unrelated-histories`, resolve the index (below), push |
| Is a repo | Any | Check the remote and the branch; set `origin` if absent; fail if `origin` is a different URL |

`--replace-local` moves the current `config/` to the Trash and clones. It is for a second Mac
where Prowl made only the default profiles, which a merge would add to the shared data.

`--create <name>` runs `gh repo create <name> --private` and then continues as `setup git
<url>`. Without `gh` it fails with `GH_NOT_FOUND`. For a GitHub remote (given or created),
setup checks the visibility with `gh repo view --json visibility` when `gh` exists, and refuses
a public repository (`REMOTE_PUBLIC`). For other hosts it cannot check, and it says so.

Setup writes `.gitignore` with `.DS_Store` when the file is absent.

### Commit, pull, push

- **Commit**: `git add -A` in `config/` and a commit with the message
  `Sync from <computer name>` when something changed. The commit uses the user's Git
  identity. When `user.name` or `user.email` is not set, the command fails with
  `GIT_IDENTITY_MISSING` and tells the user how to set it. It does not invent an identity.
- **Pull**: `fetch`, then `merge` (no rebase: history in the shared repository stays as each
  Mac wrote it). Prowl follows the changed files without a restart (101 reload).
- **Push**: plain push. A rejected push (the remote moved) fails with `PUSH_REJECTED` and tells
  the user to run `prowl sync`.
- **Conflicts**: when the only conflicted file is `profiles/index.json`, the command resolves it:
  `order` is the local order, then the remote IDs that are not in it; `did_seed` is true when
  either side is true. It then completes the merge. A conflict in any other file stops the
  command with `MERGE_CONFLICT` and the list of files. The markers stay: Prowl shows the file as
  not readable in Settings (101), and the user resolves it and runs `prowl sync` again.

### Findings before a push

Before each push, the command scans the files that the push adds or changes (the diff from the
remote branch to `HEAD`, or all files on a first push):

- token patterns: `ghp_`, `github_pat_`, `gho_`, `sk-`, `sk-ant-`, `xox[abp]-`, `AKIA`, and
  `-----BEGIN … PRIVATE KEY-----`;
- absolute home paths: `/Users/<name>/`.

A finding stops the push with `FINDINGS_BLOCK_PUSH` and lists file, line and kind (the value is
masked). `--allow-findings` pushes after the user checked them. A finding that was pushed is not
in later diffs, so it does not block again.

### Safety rails

- No prompts without a terminal: when stdin is not a TTY or `--json` is set, Git runs with
  `GIT_TERMINAL_PROMPT=0` and, if the user did not set `GIT_SSH_COMMAND`, with
  `ssh -o BatchMode=yes`. An authentication failure is an error, not a wait.
- One run at a time: an exclusive lock on `~/.prowl/sync.lock` (`SYNC_BUSY` when held).
- `status` and setup warn when `config/workflows` is a link: Git stores the link, not the
  workflows (as the guide says).
- Missing Git fails with `GIT_NOT_FOUND` and the Xcode Command Line Tools hint.
- The command changes files only in `config/`, in `sync.json`, and in `sync.lock`.
- Data directory: `~/.prowl`, or `PROWL_DEBUG_DATA_DIRECTORY` when set, as the Debug app, so
  that an isolated Debug check uses the same folder as the app it runs with.

### Output and contract

Text by default; `--json` uses the CLI envelope with `command: "sync"` and a closed `data` object
discriminated by `action` (`status`, `setup`, `sync`, `pull`, `push`, `disconnect`). Version
`prowl.cli.sync.v1`, documented in `docs-ai/013-prowl-cli/contracts/sync.md` and in
`CLI/Sources/ProwlCLIContracts/Resources/cli-output-schema.json`. `status` data: backend, remote,
branch, ahead and behind counts, changed files, conflicted files, warnings.

### Docs and skill

- `docs/components/sync-settings.md`: `prowl sync` becomes the first way; the manual Git steps
  stay as the fallback.
- `docs/components/cli.md`: the `sync` section.
- `skills/prowl-cli/SKILL.md`: `sync` in the command set (local-only) and a short recipe: use
  `prowl sync status --json` first, never pass `--allow-findings` or `--replace-local` without
  the user's consent, and report `MERGE_CONFLICT` files to the user.

### Settings › Sync

A new section `SettingsSection.sync`, label **Sync**, `arrow.triangle.2.circlepath`, in the top
group after **Remote Mirror**. `SyncSettingsFeature` owns the page. It calls the shared backend
through a `ConfigSyncClient` dependency, which runs Git off the main actor. The app does not
start the `prowl` CLI: it links `ProwlCLIShared`, so both use the same code, the same
`sync.json`, and the same `sync.lock` (a CLI run while the page syncs gives `SYNC_BUSY`, and
the reverse).

The page has one state at a time:

| State | Content |
|---|---|
| Not connected | One paragraph about what syncs and what stays on this Mac (link to the guide). Backend picker (only **Git** now). **Remote URL** field and **Branch** field, or **Create a private GitHub repository** with a name field (enabled when `gh` is signed in, through `GithubCLIClient`). **Connect** button |
| Connect needs a choice | Both sides have data: a confirmation with **Merge with the Remote** (default) and **Replace This Mac's Settings** (moves `config/` to the Trash, then clones; it lists the profiles that go away) |
| Connected | Remote, branch, last sync time and result, ahead and behind counts, changed files (folded list), warnings (for example a linked `workflows`). **Sync Now** and **Disconnect** buttons |
| Syncing | Progress with the step (commit, fetch, merge, push); the buttons are off |
| Conflict | The conflicted files with **Show in Finder**; text that tells the user to resolve and sync again. The 101 notice at the top of the Agent Profiles, Global custom commands and Workflows pages shows the same files |
| Findings | A sheet with file, line, kind and masked value; **Push Anyway** and **Cancel** |
| Error | The message and the fix for each error code (identity, Git missing, authentication, public remote, rejected push) |

Rules: each button has a tooltip; the page refreshes the status when it opens (a `fetch` in
no-prompt mode, shown as "Checking…"); the app process has no terminal, so it always uses
no-prompt mode. `gh` is resolved with the login-shell `PATH` rules that `GithubCLIClient`
uses (#951), passed to the backend as the executable path.

## Slices

| Slice | Content |
|---|---|
| S1 | Backend interface, Git backend, `setup git` (all four states, `--create`, `--replace-local`), `status`, `sync`, `pull`, `push`, `disconnect`, lock, no-prompt mode, contract, docs, skill |
| S2 | Findings before a push; `profiles/index.json` conflict resolution |
| S3 | Settings › Sync: all states above, `ConfigSyncClient`, reducer tests, `docs/components/settings.md` and `sync-settings.md`, Debug visual check of each state |

Until S2 ships, S1 stops on every conflict and does not scan, and the docs say so. S3 needs
S2: the GUI must not push without the scan.

Tests: CLI unit tests with real `git` in temporary folders and a local bare repository as the
remote (no network) for each setup state, a conflict in `index.json`, a conflict in a profile,
a rejected push, a missing identity, and the lock. A fake `gh` on `PATH` tests `--create` and the
visibility check.

## Alternatives & decisions

| Decision | Chosen | Rejected and why |
|---|---|---|
| Name | `sync` | `backup`: the command goes in both directions |
| Backend selection | Subcommand of `setup` | `--backend git --remote …`: options of all backends on one command, checked only at run time. A guess from the URL: still implicit, and a local path can be a bare repository or a folder target |
| Remote URL storage | `.git/config` only | A copy in `sync.json`: two records that can disagree |
| Bare `prowl sync` | Commit, pull, push | Show the status: `status` already does that, and the common need is one command |
| Merge strategy | `merge` | `rebase`: rewrites local commits of each Mac; a conflict mid-rebase is harder to report |
| Findings | Block, with an explicit override | Warn only: a pushed token is in the history for good |
| Missing Git identity | Fail with a hint | A made-up identity: commits that the user did not expect in their own repository |
| GUI calls the backend | Link `ProwlCLIShared` | Start the bundled CLI with `--json`: a second process and a parse step for no gain; the app links the module already |
| Page place | Top group, after Remote Mirror | Under **Agents**: the folder also holds Global custom commands, which are not agent settings |

## Open questions

- Edits in Prowl during a pull (101 known limit). A sync from the Settings page runs in the
  app, so the app knows when the merge writes files; it can turn off the editors for that
  time. A CLI run cannot do this without a socket call. Decide in S3.
- Whether `--create` should also support hosts other than GitHub (for example `glab`).

## Amendments
