# 099.006 — B2: `projects suggest`, `projects resolve`, `projects add`, `folders list`

## Context

Slice B2 of [000-plan.md](000-plan.md): the public CLI commands that find a folder on the
Mac and add it as a project, for a caller that is not at the Mac. Remote Mirror reaches them
through the same router in C1b. The add of A2 ([005](005-a2-repository-add.md)) saves the
project.

## Change

- **Wire** (`Shared/Sources/ProwlCLIShared`): four `Command` cases, `projectsSuggest`,
  `projectsResolve`, `projectsAdd` and `foldersList`, with the wire names
  `projects.suggest`, `projects.resolve`, `projects.add` and `folders.list` (one case for each
  leaf, as B1 does). Payloads in `ProjectsCommandPayload.swift`. Error codes
  `FOLDER_NEEDS_MAC`, `PROJECT_TARGET_CHANGED` and `PROJECTS_FAILED`; a missing folder and a
  file use the present `PATH_NOT_FOUND` and `PATH_NOT_DIRECTORY`.
- **Folder policy** (`LocalFolderBrowser`): one policy for the four commands. A protected
  location is `~/Desktop`, `~/Documents`, `~/Downloads`, `~/Library` or `/Volumes/*`, unless the
  path is inside a project that the Mac has or on the way to one. The test ignores case (the
  default APFS volume does) and reads `/System/Volumes/Data/...` as the same path without that
  prefix. The policy holds before each read:
  - `resolve` follows the requested path one component at a time with `lstat` and
    `readlink`, and stops before the first protected path, so it does not read inside it,
    also not to follow a link;
  - a listing reads only the entries of the listed folder. A protected child, or a link that
    leads into a protected location, gets its name and `needs_mac`, and nothing else is read;
  - the repository root that `resolve` and `add` find is tested too.
- **Handler** (`ProjectsCommandHandler`):
  - Each command waits until the project list has loaded after launch (before that, a folder
    inside a project would count as protected). The reads of the disk run off the main
    actor and give up after 10 seconds.
  - `projects add` resolves the folder again, compares the root with `expected_root`, then
    sends `addRepositoriesInBackground` with the root. It waits up to 30 seconds for the
    outcome and for the project to load, and returns the worktree for `create`. It takes the
    outcome from the app state on every path out, also on a timeout or a failure.
- **CLI** (`ProjectsCommand.swift`, `FoldersCommand.swift`, `OutputRenderer`): the four leaves
  and their text output. A relative path starts at the current directory
  (`PathArgument`, shared now with `create` and `tab`).
- **Contracts and manual**: `cli-output-schema.json`, `contracts/projects.md`, `input.md`,
  `schema.md`, `docs/components/cli.md`, the `prowl-cli` skill.

## Decisions in this slice

- **The local listing is Swift, not the `RemoteFolderListing` shell script.** The script tests
  each child and its `.git`; a listing of the home folder would read inside `~/Documents`.
  The policy needs a decision per child before any read of it, which the script cannot make.
  The entries have the same meaning (repository, accessible, hidden) and the same limit of
  2000.
- **`expected_root` is optional on the CLI.** A script that adds a folder it knows needs no
  second call. C1b makes it required for a remote request, as the plan says.
- **A root differs from `expected_root` only when it differs other than by case.**
- **`projects suggest` reads the `.git` modification time** for "newest first": a commit, a
  checkout or a fetch changes it.
- **The browser resolves the links of the home folder and of the project roots** with
  `realpath`, so that they compare with the resolved paths of `resolve`.

## Left open

- **The prompt measurements on a Mac** (Open questions of the plan) are not done. They need
  a person at the Mac to answer the macOS prompts, and `tccutil reset` changes the grants of
  the Debug app on that Mac. The policy stays the strict one of the plan until they are done;
  the relaxed rule is a follow-up.

## Verification

- App: `LocalFolderBrowserTests` (protected paths, case, the data volume path, projects in a
  protected location, links into a protected location, a listing of the home folder,
  suggestions), `CLIProjectsCommandHandlerTests` (resolve, `FOLDER_NEEDS_MAC` with details for
  the folder and for the root, missing and file paths, add with the worktree, a repeat, a
  changed root, a failed add, the launch wait, a load timeout that still takes the outcome,
  `folders list`, `projects suggest`).
- CLI: `ProjectsCommandParsingTests`, `ProjectsSchemaTests`, four socket round trips in
  `ProwlCLIIntegrationTests`.

## Refs

PR: #1200 (stacked on #1198).
