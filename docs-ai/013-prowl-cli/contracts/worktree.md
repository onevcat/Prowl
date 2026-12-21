# `prowl worktree` Contract

## Status

**Experimental.** This contract can change until acceptance of release 1 of
[Agent Teams](../../103-agent-teams/slices.md).

Current version: `prowl.cli.worktree.create.v1`.

Added 2026-12-20 ([013.003](../003-worktree-command.md)). `worktree` is the command group for
the worktrees of a repository. V1 has `create`. An orchestrating agent uses it to make a
worktree when nobody is at the Mac, then opens tabs in it with `create tab`.

## Input

```bash
prowl worktree create <repository> [--branch <name>] [--base <ref>] [--fetch] [--json]
```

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
  in the app. `prowl list` does not show a worktree without a tab; the sidebar shows the
  result. To try again safely after a stopped run, the caller passes the same `--branch`
  as before and first looks in `prowl list --json` for a worktree with that branch as its
  `name` in the repository. When it is there, the first run made it: use its `id`. When
  it is not there, a new `worktree create` either makes it, or fails with
  `BRANCH_ALREADY_EXISTS` while the first run still holds the name; then wait and look in
  `prowl list` again. A request does not join a creation that runs: each request is one
  attempt.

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
