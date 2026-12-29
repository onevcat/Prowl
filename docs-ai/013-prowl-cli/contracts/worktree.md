# `prowl worktree` Contract

## Status

**Experimental.** This contract can change until acceptance of release 1 of
[Agent Teams](../../103-agent-teams/slices.md).

Current versions: `prowl.cli.worktree.create.v1`, `prowl.cli.worktree.archive.v1`,
`prowl.cli.worktree.list.v1`.

Added 2026-12-20 ([013.003](../003-worktree-command.md)). `worktree` is the command group for
the worktrees of a repository. An orchestrating agent uses it when nobody is at the Mac:
`create` makes a worktree, in which `create tab` then opens tabs, and `archive` archives a
worktree that the agent has finished with. Both run in the background. `list` (added
2026-12-22) shows the worktrees of a repository, also those without a pane. `unarchive`,
`remove` and `delete` are not in the CLI.

```bash
prowl worktree create <repository> [--branch <name>] [--base <ref>] [--fetch] [--json]
prowl worktree archive <worktree> [--force] [--json]
prowl worktree list [<repository>] [--include-archived] [--json]
```

# `worktree create`

## Input

Wire input: `worktreeCreate` with `repository`, optional `branch`, optional `base`, and
`fetch` (sent only when `true`). An empty or blank `repository`, `branch` or `base` fails
with `INVALID_ARGUMENT`, in the CLI before transport and in the app.

### `<repository>`

A reference to one loaded repository:

- its id, its path, or its name (the folder name);
- or the id, the path, or the name (the branch) of one of its worktrees.

Rules:

1. An id or a path names one folder, so an id or path match wins over a name match. Names
   are tried only when no id and no path matches.
2. The matches are merged by repository. Two worktrees of one repository are one match.
3. One repository: the target. None: `TARGET_NOT_FOUND`. More than one:
   `TARGET_NOT_UNIQUE` (for example `main`, the branch of the main worktree in most
   repositories). The message lists an id for each repository, and `error.details.candidates`
   has `id`, `name` and `path` for each, so the caller can try again with an id.
4. A path matches with or without its trailing slash, as text. The CLI resolves `.`, `..`,
   `./…` and `../…` against the current directory, as `create tab` does. Any other spelling
   goes to the app as typed.
5. A remote folder is `alias:/path`, or its id. A bare path matches local folders only.
6. **No local preference.** `create tab` lets a local worktree win over a remote one with
   the same name. `worktree create` does not: a name in a local and in a remote repository
   is `TARGET_NOT_UNIQUE`.
7. A plain folder or a workspace resolves, and then fails with `NOT_GIT_REPOSITORY`.

The command waits until the saved project list has loaded after launch (at most 30
seconds), so a repository of the Mac does not count as unknown during the launch.

### `--branch`

The branch of the new worktree. The worktree `name` is the branch. Without it, Prowl makes a
name, as the app does for a new worktree without a name. With it, the validation of the app
applies: no spaces, a valid Git branch name (`BRANCH_NAME_INVALID`), and no branch or
worktree with the name, case ignored (`BRANCH_ALREADY_EXISTS`).

A creation holds its branch name in its repository from its start until it ends; a failed
creation holds it until its cleanup ends. A second creation of a held name fails with
`BRANCH_ALREADY_EXISTS` before it runs git, also when the first caller disconnected. So two
requests for one branch give one worktree and one refusal, and no cleanup removes the
worktree of another request. A name that Prowl made is held in the same way.

A caller that can stop before the answer (for example at the time limit of an agent tool)
passes `--branch`. The branch is then the key of the request: see **Disconnect** below.

### `--base`

The ref that the branch starts at. Without it, the base ref of the repository settings
applies; when that is not set, the automatic base ref (the default branch of `origin`, else
the local `HEAD` branch).

After the fetch and before the creation, Prowl asks git for the commit of the final base
ref (`git rev-parse --verify --quiet <ref>^{commit}`). A ref without a commit fails with
`BASE_REF_NOT_FOUND`. At that time git has made no folder and no branch. When no base ref
applies, the branch starts at `HEAD`, and the check is for `HEAD`: a repository without a
commit fails with `BASE_REF_NOT_FOUND` for `HEAD`. The cleanup compares the branch with this
commit (see **Errors**).
No branch or tag name starts with `-`, and git reads such a value as an option. So a base
ref that starts with `-` fails with `BASE_REF_NOT_FOUND` before the fetch, and no git command
gets it. The check does not use `--end-of-options`, which `rev-parse` knows only from Git 2.30:
a remote host can have an older Git. A creation in the app makes the same checks; there the
failure is an alert.

### `--fetch`

Fetches before the creation. Without it, the global setting **Fetch origin before worktree
creation** decides, as in the app. The fetch is of the remote that the base ref names
(`origin` for `origin/main`). The spellings `remotes/origin/main` and
`refs/remotes/origin/main` name the same branch and fetch the same remote. A local base ref
(`main`, `refs/heads/main`) names no remote, and nothing is fetched.

A fetch that fails does not stop the creation. The worktree then starts at the base ref as
it was, and the success payload has a `fetch_failed` warning.

## Behavior

- **Background.** No alert, no creation panel, and no change of the selection, the focus or
  the front window, for a success and for a failure. The sidebar shows the pending row and
  its progress, as for a creation in the app. When the person selects the pending row, the
  selection follows it to the new worktree. A reload keeps that row until the attempt
  ends, even when Git already lists the checkout. During the copy, `create tab` cannot
  target the new worktree. A load of the project list (for a reload, a project add or a
  project removal) or a poll of a remote host that read the worktrees of the repository
  before the creation ended is not applied: the app reads them again. So no list from
  before the creation closes the first tab.
- **One creation path.** The copy rules (ignored and untracked files), the location of the
  folder, and the setup script are those of a creation in the app: the command starts the
  same reducer action with a background origin.
- **Branch first.** After the checks, Prowl makes the branch as its own step:
  `git branch <name> <base ref>`, or `git branch <name> <commit of HEAD>` without a base
  ref. So a remote-tracking base ref becomes the upstream of the branch, as with
  `git worktree add -b`. Git refuses a name that exists, and the ref update is atomic: only
  a success proves that this request made the branch. A branch that another tool makes
  after the checks of Prowl and before this step fails the request with
  `BRANCH_ALREADY_EXISTS`, and stays. Git can also fail after it wrote the ref (for example
  when it cannot write the upstream config). When `git branch` fails and a branch with the
  name exists after it, the error is `BRANCH_ALREADY_EXISTS` with `details` (see **Errors**).
  Then `wt` checks out the branch at the destination
  (`wt sw --path <destination>`, also for the default placement `<base>/<branch>`). For a
  remote folder, the branch step is one more command on the host.
- **First tab.** The first tab of a new worktree runs the setup script; `create tab` does
  not. A success says that the first tab exists, so a `create tab` that follows cannot take
  its place. The wait is at most 10 seconds; after that the command fails with
  `WORKTREE_CREATE_FAILED` and `details.created`.
- **Stable id.** The id of a new local worktree is its physical folder, as git lists it,
  also when the folder for worktrees is behind a link. The command answers after a load of
  the repository lists the new worktree, and `data.worktree.id` is the id of the worktree in
  the app at that time. So it stays valid for `create tab` and for each later command. The
  wait is at most 30 seconds after git made the worktree; see `WORKTREE_CREATE_FAILED` below.
- **Remote folders.** A reload does not read a remote folder again; a poll of its host
  does. So for a remote folder the command answers when the app has the worktree from the
  creation itself. A poll that started before the creation and ends after it is not
  applied, and a new poll starts at once (see **Background**). A creation in the app has
  the same rule.
- **No time limit for the creation.** A copy of many files can take minutes. The client has
  no transport timeout either.
- **Disconnect.** When the client disconnects, the command stops and the creation continues
  in the app. `prowl list` does not show a worktree without a tab; `worktree list` and the
  sidebar show the result. A worktree with the branch as its `name` is no proof that the
  stopped run made it: it can be older, archived (an archived worktree keeps its branch, and
  the default list leaves it out), or from another tool. To try again safely, the caller
  saves the ids of `prowl worktree list <repository> --include-archived --json` before the
  creation and passes the same `--branch` again. After a stop it lists each worktree with
  the branch:
  - None: a new `worktree create` either makes it, or fails with `BRANCH_ALREADY_EXISTS`
    while the first run still holds the name or when the branch exists without a worktree;
    then the caller waits and lists again, and checks the branch when there is still none.
  - One that is new and not archived: a candidate, not a proof. The first list can miss a
    worktree that the app did not load yet (a remote poll). The caller confirms it (its
    `HEAD` is the base commit, and nothing else uses it) before it uses the `id`.
  - Any other result: the caller stops and checks by hand.

  A request does not join a creation that runs: each request is one attempt.

## Success

```json
{
  "ok": true,
  "command": "worktree.create",
  "schema_version": "prowl.cli.worktree.create.v1",
  "data": {
    "worktree": {
      "id": "/Users/me/.prowl/repos/app/swift-otter/",
      "name": "swift-otter",
      "path": "/Users/me/.prowl/repos/app/swift-otter/",
      "root_path": "/Users/me/Projects/app/",
      "kind": "git"
    },
    "base_ref": "origin/main",
    "warnings": [
      { "code": "fetch_failed", "message": "git fetch failed: …" }
    ]
  }
}
```

- `worktree` is the worktree object of `list` (`#/$defs/worktree`), with `host` for a remote
  folder. Give `worktree.id` to `create tab`.
- `base_ref` is the ref that the branch started at, as the request or the settings named
  it. It is absent when the branch started at `HEAD`.
- `warnings` is absent when there is none. Each warning has `code` and `message`. The one
  code is `fetch_failed`: the fetch failed, and the base ref can be out of date.

JSON mode keeps `warnings` in stdout. Text mode prints the worktree, its id and its base ref
on stdout, and each warning once on stderr.

## Errors

The command uses the common error envelope in
[`cli-output-schema.json`](../../../CLI/Sources/ProwlCLIContracts/Resources/cli-output-schema.json).
The app takes each code from the case of a structured failure, never from localized text.

| Code | Meaning |
| --- | --- |
| `INVALID_ARGUMENT` | `repository`, `branch` or `base` is empty |
| `TARGET_NOT_FOUND` | No loaded repository or worktree matches the reference; or the repository left Prowl before the creation started |
| `TARGET_NOT_UNIQUE` | The reference matches more than one repository. `details.candidates[]` has `id`, `name` and `path` |
| `NOT_GIT_REPOSITORY` | The target is a plain folder or a workspace |
| `BRANCH_NAME_INVALID` | The branch name has a space or is not a valid Git branch name |
| `BRANCH_ALREADY_EXISTS` | The repository has a branch or a worktree with the name, or another creation in Prowl holds the name. With `details`, `git branch` failed and the branch exists after it (see below) |
| `BASE_REF_NOT_FOUND` | The base ref names no commit or starts with `-`; without a base ref, `HEAD` names none. Nothing was created |
| `WORKTREE_CREATE_FAILED` | The creation failed for another reason; see the details below |

`BRANCH_ALREADY_EXISTS` has `details` only when `git branch` of this request failed and then
a branch with the name existed. The checks of Prowl found no such branch, so git wrote it
before it failed, or another tool made it: Prowl cannot tell, does not claim it, and deletes
nothing. `details.output_tail` has the lines of the git error, and `details.kept_branch`
names the branch that can remain. Check the branch before you use or delete it. When Prowl
cannot read the branches after the failed `git branch`, the error is `WORKTREE_CREATE_FAILED`
with the git error in the message and the same `details.kept_branch`.

`WORKTREE_CREATE_FAILED` has four forms:

- **Git, the placement, or the copy of files failed.** `details.output_tail` is an array
  with the last lines that the creation printed (at most 20, oldest first; empty when
  nothing was printed). `details` is absent when nothing was printed and no branch remains.
  The cleanup is that of the app: it removes the worktree and the folder that this attempt
  made. It deletes the branch only when this request made it (its `git branch` succeeded),
  in these steps (on the host for a remote folder):

  1. A protected name (`main`, `master`, the default branch) stays.
  2. `git worktree list --porcelain`: a branch that a worktree has checked out
     (`branch refs/heads/<name>`) stays. A failed read keeps the branch.
  3. `git update-ref --no-deref -d refs/heads/<name> <start commit>`: git deletes the
     branch only while it is at the commit that it started at, in one locked update. A
     branch that got a commit stays, also when the commit comes during the cleanup. A
     failure keeps the branch.
  4. When the branch is gone and no branch with the name exists again,
     `git config --remove-section branch.<name>` removes the upstream that `git branch` set
     (`update-ref` leaves it). A failure here does not keep the branch: it is gone.

  The command answers after the cleanup ends. A destination
  of a local worktree that is a file or a folder that is not empty fails before git runs,
  so the request makes no branch for it.

  `details.kept_branch` names the branch of the request when the cleanup did not delete it:
  the branch got a commit after Prowl made it, a worktree still has it checked out, its name
  is protected (`main`, `master`, the default branch), a step of the cleanup failed, or the
  connection to a remote host dropped while `git branch` ran, so Prowl does not know whether
  git made it. Prowl never
  deletes a branch that it cannot prove that it made; that no branch had the name when Prowl
  read the branches is no proof. The caller (or the person) checks the branch and deletes it
  when nothing needs it, in the repository (on its host for a remote folder):
  `git log <branch>`, `git worktree list`, then `git branch -D <branch>`. A new request for
  the same name fails with `BRANCH_ALREADY_EXISTS` until then.
- **Git made the worktree, but no load listed it in 30 seconds.** `details` is
  `{"created": true, "path", "name"}`, with `host` (`profile_id`, `label`) for a remote
  folder: the worktree is on the disk of its host at `path`, on the branch `name`. The app
  has no id for it yet. After the app has loaded it, `path` names it for a local worktree,
  and `label:path` for a remote one; a bare path never names a remote folder.
- **The app has the worktree, but its first tab did not open in 10 seconds.** `details` has
  the same fields and `id`, the id of the worktree in the app. Use `id` for `create tab`. A
  tab that the caller creates now can take the place of the first tab, and then the setup
  script does not run.
- **No details:** the project list did not load in 30 seconds, the repository is being
  removed, each default name is in use, or the command was cancelled.

Text mode prints the worktree of the `created` details as `name  path` (`label:path` for a
remote folder), and its `id` when the details have one. It prints `output_tail` line by line,
then `kept branch: <name>` when `kept_branch` is there.

# `worktree archive`

## Input

Wire input: `worktreeArchive` with `worktree`, and `force` (sent only when `true`). An empty
or blank `worktree` fails with `INVALID_ARGUMENT`, in the CLI before transport and in the app.

### `<worktree>`

A reference to one worktree: its id, its path, or its name (the branch). The rules are those
of `create`: an id or a path match wins over a name match; the CLI resolves `.`, `..`, `./…`
and `../…` against the current directory; a path matches with or without its trailing slash;
a remote folder is `alias:/path`; there is no local preference.

The difference from `create`: the matches are **not** merged by repository. A name in two
worktrees, in one repository or in two, is `TARGET_NOT_UNIQUE`. The message lists the ids,
and `error.details.candidates[]` has `id`, `name` and `path` for each worktree. The name of
a Git repository is not a worktree name. A plain folder or a workspace resolves by its id,
path or name, and is then refused with `NOT_GIT_REPOSITORY`.

### `--force`

Without `--force`, the command archives nothing when the worktree has terminal work that
Prowl protects (see Protected terminal work). With `--force`, that one check is skipped. No
other check is skipped: `--force` does not archive a main worktree, a plain folder, or a
worktree that is busy. The meaning is that of `prowl close --force`.

## Behavior

- **Background.** No alert and no toast, for a success and for a failure, and an alert that
  the person looks at stays open. The focus and the front window do not change. The
  selection changes only when the archived worktree is the selected one: it then moves to
  the next worktree by the rule of the app.
- **One archive path.** The command starts the archive of the app: the archive script of
  the repository, then the archive. While the script runs, the row in the sidebar shows it,
  as for an archive in the app.
- **Refusals.** Before anything else, in this order: the repository is being removed
  (`WORKTREE_BUSY`, `repository_removing`); the target is a plain folder or a workspace
  (`NOT_GIT_REPOSITORY`); the target is the main worktree (`WORKTREE_IS_MAIN`); the worktree
  is being deleted (`WORKTREE_BUSY`, `deleting`); a `worktree create` made the worktree and
  has not answered yet, because it waits for the load or for the first tab
  (`WORKTREE_BUSY`, `creating`); an archive of the worktree runs (`WORKTREE_BUSY`,
  `archiving`). A refusal has no effect. The archive in the app has the same refusals.
- **Limit of `repository_removing`.** The app marks a repository as "being removed" only
  while a removal still does work (the removal of a workspace together with its files).
  The removal of a Git repository from Prowl ends that mark in the same step, before the
  saved list and the reload that drop the repository. Until that reload ends, `list` still
  shows the repository, and an archive of one of its worktrees starts as usual.
  `worktree create` and an archive from the app have the same window.
- **A target that leaves during the archive.** The command then ends with an error: it
  reports no success, and it does not wait for ever. The error and its time depend on how
  the target left:
  - The app deletes the worktree (a delete that ends while the script runs). The command
    answers at once with `WORKTREE_ARCHIVE_FAILED`, without details. The archive script can
    still run at that time: this answer is not a sign that the script ended.
  - A reload drops the worktree or its repository (git removed the worktree, or the person
    removed the repository). The script continues, and the command answers when it ends.
    After a script that ended with success, the archive has no target: `TARGET_NOT_FOUND`.
    After a script that failed: `ARCHIVE_SCRIPT_FAILED`, as for each failed script.
- **Protected terminal work.** An archive closes each terminal of the worktree: each tab and
  each split, also tabs that are not selected. The app asks the person before it closes
  terminal work; the CLI has nobody to ask. So without `--force`, the command checks each
  pane with the rule of the close confirmation: an agent that works or waits for an answer
  (`agent_active`); a command that has reported progress to the
  terminal (OSC 9;4) for 10 seconds or more (`long_running_command`); text typed in the last
  10 seconds, or an input method that composes text (`recent_input`). One protected pane
  refuses the archive with `WORKTREE_PROTECTED`; `details.panes[]` has `id`, `tab_id` and
  `reasons` for each protected pane. Nothing changed, and the archive script did not run.
- **An unseen agent result.** The close confirmation of the app also protects an agent that
  is done with a result that nobody viewed in Prowl. The archive does not: `prowl read` and
  `prowl agents wait` do not mark a result as seen, so a caller without a person could
  never archive the worktree of a finished agent without `--force`. The archive closes
  that pane, and the success has an `unseen_result` warning whose message names the pane
  ids. With recent input, the pane is protected (`recent_input`). The close confirmation of
  the app does not change, also for a `prowl close` from a person or from a caller that
  Prowl cannot identify. For a close from an agent, see [close.md](close.md).
- **Work that is not protected.** The rule is that of `prowl close` and of the app, and the
  command adds nothing to it. A command that does not report progress is not protected, for
  how long it has run: a build or a test run without a progress report, a development
  server, a plain `sleep`. The archive closes it without `--force` and without an error. A
  caller must look at the worktree first (`prowl list`, `prowl read`).
- **One check.** The check and the start of the archive are one step in the app, so no
  terminal work can start between them. The check is not made again while the archive
  script runs, as in the app: work that starts in the worktree during the script is closed.
- **The caller's own pane.** The command does not treat the pane of the caller in a special
  way. When the caller runs in the worktree that it archives, its own agent usually protects
  the worktree. With `--force`, the archive closes the pane of the caller too, and the caller
  can lose the answer.
- **Archive script.** It runs in the folder of the worktree, with no time limit. When it
  fails, the worktree is not archived and its terminals stay: `ARCHIVE_SCRIPT_FAILED`. A
  repository without an archive script is archived at once.
- **Remote worktree.** The app does not run the archive script on a remote host. The command
  archives the worktree, and gives an `archive_script_skipped` warning when the repository
  has an archive script. Without a script, nothing was skipped, and there is no warning.
- **Already archived.** A worktree that is in the archived list is a success with an
  `already_archived` warning. Nothing starts, and no script runs, so a retry after a
  disconnect is safe. The archive that put the worktree in the list can still be in flight,
  for another caller or for the app. So this success has the same meaning and the same
  wait as each other success: see "When the command answers".
- **One archive for a worktree.** While an archive of a worktree runs, a second request for
  it is refused with `WORKTREE_BUSY` (`archiving`), also when the first one came from the
  app or from its cleanup sheet. The script never runs twice, and each request keeps its
  own result.
- **When the command answers.** A success says three things: the worktree is in the archived
  list, the list is saved, and the terminals of the worktree are closed. The command reads
  the saved list and the terminal state of the app for this, so it holds for an archive of
  any caller, also with an `already_archived` warning. The wait for the save and for the
  terminals is at most 10 seconds after the archive; see `WORKTREE_ARCHIVE_FAILED` below.
  After a success, `create tab` with the id fails.
- **Disconnect.** When the client disconnects, the command stops and the archive continues
  in the app, also its script. No alert shows when that archive fails.

## Success

```json
{
  "ok": true,
  "command": "worktree.archive",
  "schema_version": "prowl.cli.worktree.archive.v1",
  "data": {
    "worktree": {
      "id": "/Users/me/.prowl/repos/app/swift-otter/",
      "name": "swift-otter",
      "path": "/Users/me/.prowl/repos/app/swift-otter/",
      "root_path": "/Users/me/Projects/app/",
      "kind": "git"
    },
    "warnings": [
      { "code": "already_archived", "message": "…" }
    ]
  }
}
```

- `worktree` is the worktree object of `list` (`#/$defs/worktree`), with the values from
  before the archive, and with `host` for a remote folder.
- `warnings` is absent when there is none. The codes are `already_archived`,
  `archive_script_skipped` and `unseen_result` (the archive closed panes with an agent
  result that nobody viewed in Prowl; the message names the pane ids).

JSON mode keeps `warnings` in stdout. Text mode prints the worktree on stdout, and each
warning once on stderr.

## Errors

The app takes each code from the case of a structured failure, never from localized text.

| Code | Meaning |
| --- | --- |
| `INVALID_ARGUMENT` | `worktree` is empty |
| `TARGET_NOT_FOUND` | No loaded worktree matches the reference; or the worktree left Prowl before the archive ended |
| `TARGET_NOT_UNIQUE` | The reference matches more than one worktree. `details.candidates[]` has `id`, `name` and `path` |
| `NOT_GIT_REPOSITORY` | The target is a plain folder or a workspace |
| `WORKTREE_IS_MAIN` | The target is the main worktree of its repository |
| `WORKTREE_BUSY` | Another operation holds the worktree. `details.reason` is `archiving`, `creating`, `deleting`, `repository_removing` or `mission`. For `mission`, `details.mission_ids` lists the open Missions in the order to close them, including open children in other worktrees. `--force` does not override this refusal |
| `WORKTREE_PROTECTED` | Without `--force`: the archive would close terminal work that Prowl protects. `details.panes[]` has `id`, `tab_id` and `reasons` (`agent_active`: an agent works or waits; `long_running_command`; `recent_input`) |
| `ARCHIVE_SCRIPT_FAILED` | The archive script failed. The worktree is not archived, and its terminals stay. `details.output_tail` has the last lines of the script (at most 20, oldest first) and `details.exit_code` its exit code; `details` is absent when the script gave neither |
| `WORKTREE_ARCHIVE_FAILED` | The archive failed for another reason; see below |

`WORKTREE_ARCHIVE_FAILED` has two forms:

- **Prowl archived the worktree, but the list was not saved, or the terminals did not close,
  in 10 seconds.** `details` is `{"archived": true, "id", "path", "name"}`, with `host` for
  a remote folder. The message says which of the two did not end. The worktree is archived:
  do not archive it again.
- **No details:** the project list did not load in 30 seconds, the worktree was removed
  while its archive ran, the command was cancelled, or Prowl could not check Mission use.
  If another instance owns the coordination data, use that instance. If Prowl could not open
  the data, repair the storage and restart Prowl. Neither case allows `--force`.

Text mode prints, under the error line: the protected panes with their reasons, the lines of
`output_tail`, the candidates of an ambiguous reference, or the worktree of the `archived`
details.

# `worktree list`

## Input

Wire input: `worktreeList` with optional `repository`, and `include_archived` (sent only
when `true`). An empty or blank `repository` fails with `INVALID_ARGUMENT`, in the CLI
before transport and in the app.

### `[<repository>]`

Without it, the command lists each loaded Git repository. Plain folders and workspaces
are not in the list: they have no worktrees.

With it, the reference names one repository with the rules of `worktree create` (see
`<repository>` above): an id or a path match wins over a name match, the matches are merged
by repository, a remote folder is `alias:/path`, there is no local preference, and the CLI
resolves `.`, `..`, `./…` and `../…`. None is `TARGET_NOT_FOUND`; more than one is
`TARGET_NOT_UNIQUE` with `error.details.candidates[]`. A plain folder or a workspace
resolves, and then fails with `NOT_GIT_REPOSITORY`.

### `--include-archived`

Without it, archived worktrees are not in the list, as in the sidebar. With it, they are
in the list after the other worktrees of their repository.

## Behavior

- **Read only.** The command reads the repository list that the app has loaded. It sends
  no action, changes no state, and starts no load or poll. It has no option for a refresh.
- **Startup.** The command waits until the saved project list has loaded after launch (at
  most 30 seconds), as `create` and `archive` do.
- **Panes do not matter.** A worktree without a pane or a tab is in the list. `prowl list`
  shows only worktrees with a pane.
- **Pending creations.** A `worktree create` (or a creation in the app) that runs shows a
  pending row in the sidebar. That row is not in the list. After git made the worktree and
  a load listed it, it is in the list.
- **Order.** The repositories are in the order of the sidebar. In a repository: the main
  worktree, then the pinned worktrees, then the other worktrees, in the order of the
  sidebar. Then, with `--include-archived`, the archived worktrees of the repository, the
  oldest archive first.
- **Changes outside Prowl.** The list is the list that the app has loaded, so a change that
  git made outside Prowl (for example `git worktree add`) shows after the next load:
  - A local repository: Prowl watches `<git common dir>/worktrees`, and reloads about 2
    seconds after the change. Wait about 3 seconds before you list.
  - A remote repository: a reload does not read it again. Prowl polls the host: every 10
    seconds for the selected repository, every 45 seconds for the others, with a backoff up
    to 300 seconds after failures. No poll runs while the app is inactive.
  - Each activation of the app also reloads.

  There is no refresh that a caller can wait for.

## Success

```json
{
  "ok": true,
  "command": "worktree.list",
  "schema_version": "prowl.cli.worktree.list.v1",
  "data": {
    "count": 2,
    "items": [
      {
        "worktree": {
          "id": "/Users/me/Projects/app/",
          "name": "main",
          "path": "/Users/me/Projects/app/",
          "root_path": "/Users/me/Projects/app/",
          "kind": "git"
        },
        "is_main": true,
        "archived": false
      },
      {
        "worktree": {
          "id": "/Users/me/.prowl/repos/app/swift-otter/",
          "name": "swift-otter",
          "path": "/Users/me/.prowl/repos/app/swift-otter/",
          "root_path": "/Users/me/Projects/app/",
          "kind": "git"
        },
        "is_main": false,
        "archived": true,
        "archived_at": "2026-12-20T08:00:00Z"
      }
    ]
  }
}
```

- `count` is the number of items.
- `worktree` is the worktree object of `list` (`#/$defs/worktree`), with `host` for a remote
  folder. `kind` is always `git`. Give `worktree.id` to `create tab` or `worktree archive`;
  `create tab` refuses an archived worktree.
- `is_main` is true for the main worktree of the repository.
- `archived` is always there. `archived_at` is there only for an archived worktree: the
  time of the archive, as ISO 8601 in UTC (`2026-12-20T08:00:00Z`).
- An empty list is a success with `count` 0. It occurs when no Git repository is loaded.

Text mode prints one line per worktree: `<project>:<name>  <path>`, with `label:path` for a
remote folder. The line ends with `main` for the main worktree, and with
`archived <archived_at>` for an archived one. An empty list prints the sentence
`No worktrees found.`

## Errors

| Code | Meaning |
| --- | --- |
| `INVALID_ARGUMENT` | `repository` is given and empty |
| `TARGET_NOT_FOUND` | No loaded repository or worktree matches the reference |
| `TARGET_NOT_UNIQUE` | The reference matches more than one repository. `details.candidates[]` has `id`, `name` and `path` |
| `NOT_GIT_REPOSITORY` | The target is a plain folder or a workspace |
| `WORKTREE_LIST_FAILED` | The project list did not load in 30 seconds, or the command was cancelled |

Text mode prints the candidates of an ambiguous reference under the error line.
