# `prowl projects` and `prowl folders` Contract

## Status

Current versions: `prowl.cli.projects.suggest.v1`, `prowl.cli.projects.resolve.v1`,
`prowl.cli.projects.add.v1`, `prowl.cli.folders.list.v1`.

Added 2026-12-05 (docs-ai 099 B2). The commands find a folder on the Mac and add it as a
project. They serve the Add Project flow of Remote Mirror, where nobody is at the Mac, so
they follow the folder policy below, also for a local caller.

## Input

```bash
prowl projects suggest [--json]
prowl projects resolve <path> [--json]
prowl projects add <path> [--expected-root <root>] [--json]
prowl folders list [path] [--json]
```

The commands accept no target. A path is a folder on the Mac. The CLI sends an absolute
path as typed, without a trailing slash, and resolves a relative path against the current
directory. The shell expands `~`. The app refuses a path that is not absolute with
`INVALID_ARGUMENT`.

Wire inputs: `projectsSuggest` (no fields), `projectsResolve` (`path`), `projectsAdd`
(`path`, optional `expected_root`), `foldersList` (optional `path`; absent means the home
folder).

## Folder policy

macOS asks the person before an app reads some locations, and the read waits for the
answer. Most people have allowed Prowl these locations already. Nobody may be at the Mac
when a remote caller asks, so one policy serves all four commands:

- **Protected locations:** `~/Desktop`, `~/Documents`, `~/Downloads`, `~/Library`,
  `~/Library/Mobile Documents` (iCloud Drive), `~/Library/CloudStorage` and every
  `/Volumes/*`. The list can change. Each is a boundary of its own: macOS decides about it
  apart from the others, also when one is inside another. The test ignores case, as the default APFS volume does, and treats a path through
  `/System/Volumes/Data` as the same path without it.
- **Exception:** a path inside a project that the Mac already has is read as any other path.
  The folders above such a project are passed (one `lstat` each) on the way to it.
- **A try, only for the path that the caller named.** `folders list`, `projects resolve` and
  `projects add` resolve the links of the requested path one part at a time. Before the
  first protected part they open that folder once. The open ends in one of three ways:
  - it works: the command reads inside that folder as inside any other, up to the next
    boundary (an open of `~/Library` does not open iCloud Drive);
  - macOS refuses it (`EPERM`): `FOLDER_NEEDS_MAC` with `reason: "denied"`;
  - it does not return, because macOS asks on the Mac: the command answers at its deadline
    of 10 seconds with `FOLDER_NEEDS_MAC` and `reason: "no_answer"`. The open stays blocked
    until the person answers.
  macOS shows one prompt at a time, so one such open runs at a time. The next one waits for
  its turn, which comes at once when macOS has decided. When the open before it has waited
  for a second, it starts no read and answers `no_answer`: for the same folder, and for
  another protected folder. `~/Library` itself never asks and is opened without a turn.
  A read that is slow after its folder opened is a plain timeout (`PROJECTS_FAILED`): macOS
  had allowed that folder. A path into an inner boundary passes the outer one without an
  open, so one command makes at most one try.
- **No try for a path that the caller did not name.** In `folders list`, a protected
  subfolder gets only its name with `needs_mac: true`; the command does not open it and does
  not follow a link into one, so a listing of the home folder makes macOS ask for nothing.
  `projects suggest` tries nothing. A repository root, or the Git folder of a linked
  worktree, in a protected location that the command did not open answers
  `FOLDER_NEEDS_MAC` with `reason: "not_tried"`.
- `error.details.path` is the protected path that the command could not read.
- Any other read of the disk that passes 10 seconds fails with `PROJECTS_FAILED`.

## `projects suggest`

Git repositories in the folders that hold the projects of the Mac (the parent of each local
project root, one level), that are not projects yet. Newest first by the last change of
their `.git`; then by name. At most 50. A subfolder with `needs_mac` is never suggested, and
a folder in a protected location is not searched.

```json
{
  "ok": true,
  "command": "projects.suggest",
  "schema_version": "prowl.cli.projects.suggest.v1",
  "data": {
    "count": 1,
    "suggestions": [
      {
        "path": "/Users/me/Projects/app",
        "name": "app",
        "parent_path": "/Users/me/Projects",
        "modified_at": "2026-12-05T08:00:00Z"
      }
    ]
  }
}
```

- `path` is the repository folder with links resolved; `name` is the name in the parent
  folder.
- `modified_at` (ISO 8601) is absent when the date cannot be read.

## `folders list`

One level of subfolders. Files are not listed. Without `path`, the home folder.

```json
{
  "ok": true,
  "command": "folders.list",
  "schema_version": "prowl.cli.folders.list.v1",
  "data": {
    "path": "/Users/me",
    "home": "/Users/me",
    "parent_path": "/Users",
    "entries": [
      {
        "name": "Documents",
        "path": "/Users/me/Documents",
        "is_repository": false,
        "is_accessible": false,
        "is_hidden": false,
        "already_added": false,
        "needs_mac": true
      },
      {
        "name": "Projects",
        "path": "/Users/me/Projects",
        "is_repository": false,
        "is_accessible": true,
        "is_hidden": false,
        "already_added": false,
        "needs_mac": false
      }
    ],
    "omitted_count": 0
  }
}
```

- `path` is the listed folder with links resolved. `parent_path` is absent at `/`.
- `entries` are sorted as Finder sorts names, and include hidden folders (`is_hidden`). A
  link to a folder is an entry; its `path` is the path of the link, not the target.
- `is_repository`: the subfolder has `.git`, or is a bare repository.
- `is_accessible`: the app can open and list the subfolder. It is `false` with `needs_mac`.
- `needs_mac`: the subfolder is in a protected location, and the listing did not look inside
  it. Name it in `folders list` to try it.
- `already_added`: the subfolder, with links resolved, is the root of a project of the Mac.
- At most 2000 entries; `omitted_count` is the number left out.
- A folder that cannot be listed fails with `PROJECTS_FAILED`.

## `projects resolve`

Read only. Reports the project that an add of the folder would make.

```json
{
  "ok": true,
  "command": "projects.resolve",
  "schema_version": "prowl.cli.projects.resolve.v1",
  "data": {
    "requested_path": "/Users/me/Projects/app/Sources",
    "root": "/Users/me/Projects/app",
    "name": "app",
    "kind": "git",
    "already_added": false
  }
}
```

- `requested_path` is the path as sent.
- `root` is the folder of the project, with links resolved: the repository root for a
  folder inside a Git repository, else the folder itself. Send it back as `expected_root`.
- `kind` is `git` or `plain`. `name` is the display name of the project.
- `already_added`: the Mac already has a project at `root`.

## `projects add`

Adds the folder as a project in the background. The selection, the focus and the front
window do not change.

```json
{
  "ok": true,
  "command": "projects.add",
  "schema_version": "prowl.cli.projects.add.v1",
  "data": {
    "requested_path": "/Users/me/Projects/app/Sources",
    "root": "/Users/me/Projects/app",
    "name": "app",
    "kind": "git",
    "already_added": false,
    "worktree_id": "/Users/me/Projects/app"
  }
}
```

- The command waits until the saved project list has loaded, resolves the path again as
  `resolve` does, and applies the folder policy again.
- **Expected root.** When `expected_root` is present and the folder now makes another root,
  nothing is added and the command fails with `PROJECT_TARGET_CHANGED`. `error.details` has
  `expected_root` and `root` (the root now). The caller shows the confirmation again.
- **Idempotent by root.** When the Mac already has the project, nothing changes and
  `already_added` is `true`.
- The command waits until the project has loaded and returns `worktree_id`, the worktree to
  give `create tab` for a new session in the project. A failed load fails with
  `PROJECTS_FAILED`.
- The whole command stops after 30 seconds with `PROJECTS_FAILED`. The add can still finish
  after that: `projects resolve` reports `already_added: true` when it did. When the add
  stored the project and only its load failed or was late, the error has `details.added`.

## Errors

All four commands use the common error envelope in
[`cli-output-schema.json`](../../../CLI/Sources/ProwlCLIContracts/Resources/cli-output-schema.json).

| Code | Commands | Meaning |
| --- | --- | --- |
| `INVALID_ARGUMENT` | `resolve`, `add`, `folders list` | The path is not absolute |
| `PATH_NOT_FOUND` | `resolve`, `add`, `folders list` | No folder at the path, or a link that does not resolve |
| `PATH_NOT_DIRECTORY` | `resolve`, `add`, `folders list` | The path is not a folder |
| `FOLDER_NEEDS_MAC` | `resolve`, `add`, `folders list` | The path or the repository root is in a protected location and could not be read. `details` has `path` (the protected path) and `reason`: `denied`, `no_answer` or `not_tried` |
| `PROJECT_TARGET_CHANGED` | `add` | The folder makes another root than `expected_root`. `details` has `expected_root` and `root` |
| `PROJECTS_FAILED` | all | The folder cannot be read or added, the project failed to load, or the command timed out. When `projects add` stored the project and only its load failed or was late, `error.details` is `{"root", "name", "added": true}`: the project is in the list |
