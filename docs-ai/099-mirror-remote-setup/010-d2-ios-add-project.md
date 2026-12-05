# 099.010 — D2: iOS Add Project

## Context

Slice D2 of [000-plan.md](000-plan.md), on the project half of the Host
([009](009-c1b-host-project-setup.md)) and the commands of B2 ([006](006-b2-projects-cli.md)).
A person with only the phone can now add a folder on the Mac as a project from New Session.
It uses the command queue and the repeat rules of D1 ([008](008-d1-ios-profile-editor.md)).

## Change

- **Sheet** (`MirrorAddProjectModel`, `MirrorAddProjectView`, `Features/Projects`): one
  navigation stack with three kinds of screens.
  - **Suggested** (first screen): the rows of `projects suggest` (name and parent folder). A tap
    opens Confirm for that repository.
  - **Browse**: `folders list` without a path (the home folder), with links to the parents of
    the projects that New Session lists, a field for a pasted path (`~/` is the home folder of
    the Mac), and **Enclosing Folder**. One folder level on each screen. A repository or a
    project that the Mac has opens Confirm; another folder opens its own level; **Use Folder**
    confirms the folder on screen. A `needs_mac` folder shows "Add on the Mac" and does not
    open; a folder without access shows "No access".
  - **Confirm**: from `projects resolve`: name, kind (Git repository or Folder) and the root. A
    folder inside a repository says that the whole repository is added. When New Session lists
    another project with the same name, the screen also shows the folder that holds this one.
    **Add** (or **Select** when the Mac has the project) sends `projects add` with
    `expected_root` set to the resolved root, through `MirrorSetupChannel.write`.
  - Each list has loading, failed (Try Again) and empty states. A read that is cancelled
    because the person left the screen leaves no state, so the next visit reads again.
- **Answers of the add**:
  - a result: the sheet closes with the worktree ID;
  - `PROJECT_TARGET_CHANGED`: Confirm reads `projects resolve` again, shows the new project and
    says so; the next Add is a new request with the new root;
  - `FOLDER_NEEDS_MAC`: Confirm says to add the folder in Prowl on the Mac once;
  - `PROJECTS_FAILED` with `details.added` true: the Mac stored the project and its load
    failed. The add is done: the sheet closes, New Session reloads and shows the message;
  - another refusal: the message, and Confirm stays;
  - a lost response on the same Host run: `write` repeats the request with its ID;
  - a lost response after a Host restart, or an unreachable Host: no repeat. The model reads
    `projects resolve` and reports the add as done only when it says `already_added` for the
    expected root (the exact string). Then it reads `list` for the worktree of that root.
    Otherwise Confirm stays with a message; a changed root shows the new project.
- **New Session** (`MirrorLaunchView`, shared `MirrorLaunchModel`): the project menu ends with
  "Add Project…" when the Host lists `project-add-v1`, and a Mac without a project offers
  "This Mac has no project. Add one…". Without the capability the present hint stays and adds
  "To add one from this device, update Prowl on the Mac." After an add the model pins the
  worktree (`pinnedWorktreeID`), which has priority over the project the person started from
  and over the present choice, also after a reload (F7). The message stays because the model
  stays. When the add has no worktree, the model pins the root (`pinnedProjectRoot`): a load
  that lists the project on the Mac pins its worktree; a load that does not selects nothing,
  and the screen says that the project is not in the list yet. A choice in the menu ends both
  pins. The menu now groups projects by root, not by name,
  because two projects can have the same name.
- **Demo and fixture**: `MirrorDemoProjectStore` holds folders and project roots in memory and
  answers the four commands with the cases that a client must handle: a protected folder, a
  subfolder of a repository, a project that the Mac has, and a changed root. The demo Host
  lists `project-add-v1`, reports every project in `list.worktrees`, and starts a session in
  a project that has no pane yet. The UI fixture uses a small store and lists the added
  projects.

## Decisions in this slice

- **A new request ID for each Add.** `write` keeps the ID for its own repeats. A later tap is
  a new request: the Mac adds a root once, and a retained failure of an earlier ID would
  otherwise come back for the same run.
- **The read-back gets the worktree from `list`.** `projects resolve` has no worktree ID, and
  the plan allows only reads after a restart. The model selects the main worktree of the root
  on the Mac (the root and the path compared without a trailing slash). A worktree with a
  `host` (SSH) is another project, also at the same path. When none is listed, the sheet
  still closes and New Session looks for the root on its next load.
- **Only the newest Confirm writes.** The person can go back and pick another folder while
  the Mac answers for the last one. Each `resolve` has a number; an older answer, or its
  cancellation, changes nothing.
- **Quick links come from the projects on the Mac only.** The browser lists folders of the
  Mac, so the parent of an SSH project is not a start point.
- **A repository row opens Confirm, not its subfolders.** A subfolder of a repository makes the
  same project. A plain folder can still be added with **Use Folder**.
- **Hidden folders are not listed.** They are rarely projects, and the home folder has many. A
  pasted path still opens one.
- **The quick links come from New Session.** They are the parents of the project roots that
  New Session lists, so they need no extra command.
- **The sheet is locked while an add waits** (no back, no swipe to close), so the answer is
  about the project on screen.

## Verification

- Unit (`make test-mirror-ios-unit`): `MirrorAddProjectTests` (suggestions, a failed read and
  a cancelled read, browse marks and quick links, a pasted path, a subfolder of a repository,
  a taken name, a protected folder, add with the confirmed root, a changed root with a new
  request, a folder that became protected, a project stored without a load, another refusal,
  a lost response on the same run, a Host restart with and without the add, an unreachable
  Host), `MirrorLaunchModelTests` on iOS and on the Mac (pinned worktree),
  `MirrorDemoHostTests` (project commands, `list.worktrees`, a session in a new project).
- UI (iPad simulator): `testAddProjectFromNewSessionIsSelectedAndKeepsTheMessage` types a
  message, opens the project menu, looks at Browse, adds a suggestion, and checks the selection
  and the message. It attaches five screenshots.
- Not done: a run against a real Host on a device.

## Refs

PR: #1205 (stacked on #1204, with #1201 and #1202 merged in).
