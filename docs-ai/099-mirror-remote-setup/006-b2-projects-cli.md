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
  location is `~/Desktop`, `~/Documents`, `~/Downloads`, `~/Library` or `/Volumes/*`. The test
  ignores case (the default APFS volume does) and reads `/System/Volumes/Data/...` as the same
  path without that prefix; it errs to the protected side on a volume that tells case apart.
  The exceptions for a project compare the resolved path as it is, with its case. The browser
  tells two rights apart:
  - **read** (list a folder, test for `.git`, read a date): a folder that is not in a
    protected location, or is inside a project that the Mac has;
  - **pass** (one `lstat` of the entry): a folder that it can read, or one on the way to such a
    project. It does not list a folder that it can only pass.

  `resolve` follows the requested path one component at a time with `lstat` and `readlink`,
  and stops before the first path that it may not pass, so it does not follow a link into a
  protected location. A listing reads only the entries of the listed folder; a child that it
  may not read gets its name and `needs_mac`. The repository marks (`.git`, or `HEAD`,
  `objects` and `refs`) are tested with `lstat`, which follows no link. The repository root
  that `resolve` and `add` find must be readable too. All reads go through
  `LocalFileSystem`, so a test records them.
- **Resolution of the project** (`resolve`, `add`):
  - Outside a protected location, the folders above the folder are not protected either. `git`
    can still read a Git folder elsewhere: the `.git` file of a linked worktree or a submodule
    names it, and its `commondir` can name another. The browser reads these files and needs
    each named folder to be readable; else the folder answers `FOLDER_NEEDS_MAC` and Git is
    not asked. Then the command uses the app's own resolution (`resolveRepositoryAdd`:
    `wt root`, and the check of a plain folder), and stores the root in the form of the saved
    list (`RepositoryEntryNormalizer`). So the preview, the add and each later load agree on
    the root and the kind, also for a linked worktree, whose root is the main worktree.
  - In a protected location, `git` and the check of a plain folder would read the folders
    above. Only the root of a project that the Mac has resolves there, with the kind from the
    app state. Any other folder there answers `FOLDER_NEEDS_MAC`.
- **Handler** (`ProjectsCommandHandler`):
  - Each command waits until the project list has loaded after launch (before that, a folder
    inside a project would count as protected).
  - Each read of the disk, and the question to Git, has a deadline of 10 seconds. The
    command answers at the deadline also when the read does not end; the read keeps running
    on a Dispatch thread (not a thread of the Swift concurrency pool). Each read holds one of
    4 places until it ends, also after its deadline, so reads that do not end cannot pile up:
    with no free place, a folder command fails at once and starts no read.
  - `projects add` resolves the folder, compares the root with `expected_root` (as it is: a
    volume can tell case apart), then sends `addRepositoryEntriesInBackground` with that
    checked entry. The add saves it as it is and resolves nothing again, so the root that was
    compared is the root that is saved. A caller that was cancelled, or a deadline that
    passed, while the folder resolved starts no add. A project that the Mac has and shows is
    returned at once, with no add and no load. It waits up to 30 seconds for the outcome and for the
    project to load, and returns the worktree for `create`.
  - The app keeps an outcome only while the caller waits (`awaitedBackgroundRepositoryAddIDs`).
    The command ends the wait on every way out (`backgroundRepositoryAddOutcomesConsumed`):
    a result, a failure, a timeout, a cancellation. An outcome that arrives after that is not
    kept.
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
- **`projects suggest` reads the `.git` modification time** for "newest first": a commit, a
  checkout or a fetch changes it.
- **The browser resolves the links of the home folder and of the project roots** with
  `realpath`, so that they compare with the resolved paths of `resolve`.

## Left open

- **The load after an add** reads every saved project again, with Git, as each reload of the
  app does (on activation, on a refresh). A remote add causes one such reload and reads no
  folder that the app does not read anyway.

- **The prompt measurements on a Mac** (Open questions of the plan) are not done. They need
  a person at the Mac to answer the macOS prompts, and `tccutil reset` changes the grants of
  the Debug app on that Mac. The policy stays the strict one of the plan until they are done;
  the relaxed rule is a follow-up.

## Verification

- App: `LocalFolderBrowserTests` (protected paths, case, the data volume path, read and pass,
  links into a protected location, a listing of the home folder, suggestions, and a recorded
  run that reads nothing inside a protected folder), `CLIProjectsCommandHandlerTests`
  (resolve, `FOLDER_NEEDS_MAC` with details for the folder and for the root, missing and file
  paths, a protected folder that resolves only as a project the Mac has, add with the
  worktree and one resolution, a repeat, a root that changed after the preview, a failed add,
  the launch wait, a load timeout and a cancellation that end the wait, a read that does not
  end, the limit of reads at the same time, `folders list`,
  `projects suggest`), `RepositoriesBackgroundAddTests` (an outcome that nobody waits for,
  a checked entry saved without another resolution).
- `ProjectsAddIntegrationTests`: the real repositories reducer and real Git in temporary
  folders: a plain folder and a linked worktree go through preview, add and reload with the
  same root and kind, and the root of a project in a protected location resolves without Git.
- CLI: `ProjectsCommandParsingTests`, `ProjectsSchemaTests`, four socket round trips in
  `ProwlCLIIntegrationTests`.

## Refs

PR: #1200 (stacked on #1198).
