# 099.013 — Setup polish, and a try for protected folders

## Context

After the slices of [000-plan.md](000-plan.md) merged, the owner used the build and asked
for five changes. Four are in the iOS setup screens. The fifth changes a rule of the plan:
the Mac no longer refuses every folder in a location that macOS protects.

## Change

### iOS: Agent Profiles

- **The Profile list reads as content.** A row of `MirrorHostProfilesView` is a button, and
  a button gives its label the tint, also for `.primary` and `.secondary`. The row sets the
  label colours itself, so only **Add Profile…** has the tint.
- **No mark for an unrestricted Profile.** An unrestricted Profile is the usual case for the
  owner, so the orange shield said nothing.
- **One way to add a Profile, and nothing stored before Save.** The one-tap **Add <agent>**
  buttons are gone: a Profile that they made could not be removed from the phone. **Add
  Profile…** opens the editor sheet, which first asks what the Profile starts from (an agent
  of the Mac, or a Profile to copy) and then shows the form. Cancel stores nothing.
  `MirrorHostProfilesModel` now only reads the Profiles; the editor reads the agents.
- **One verb.** New Session said "New Profile…" next to "Add Project…". Both are **Add** now,
  as on the Mac ("Add Profile").

### Protected folders: try, then say why

- **Policy** (`LocalFolderBrowser`, `ProjectsCommandHandler`). `folders list`, `projects
  resolve` and `projects add` open the first protected folder on the path that the caller
  named (`LocalFileSystem.open`: `opendir`). The open tells what macOS allows:
  - it works: the command reads inside that folder as inside any other;
  - `EPERM`: `FOLDER_NEEDS_MAC` with `details.reason` `denied`;
  - it does not return: macOS asks on the Mac. The command answers at its deadline with
    `reason` `no_answer`. `LocalFolderAttempts` remembers the folder until that open
    returns, so a later command answers `no_answer` at once and holds no other read place.
- **Boundaries.** iCloud Drive and the cloud providers in Library have a protection of
  their own. An open allows only the paths that macOS decides about together with the opened
  folder; a listing of Library shows iCloud Drive by its name, and a path into it passes
  Library without an open (from review).
- **One range for "waits for an answer".** A command answers `no_answer` only while its
  `opendir` has not returned, which is also the range in which a second open is refused. A
  read that is slow after the open is a plain timeout (from review).
- **A listing still opens no protected subfolder**, and follows no link into one: a look at
  the home folder would else ask for Desktop, Documents and Downloads at once. Such an entry
  keeps `needs_mac`, which now means "not looked inside; name it to try it".
  `projects suggest` tries nothing.
- **Wire.** `FOLDER_NEEDS_MAC` gains `details.reason` (`denied`, `no_answer`, `not_tried`).
  No capability changes: an older app shows a protected folder as before, and an older Mac
  sends no reason, which the app reads as `not_tried`.
- **iOS** (`MirrorAddProjectModel.open`, `MirrorAddProjectView`). A protected folder is a
  row like the others. A tap asks the Mac to list it and shows progress in the row; the next
  screen opens only when the listing arrived. Else an alert gives the reason and what to do
  on the Mac, and the person stays in the list. The same holds for the rows that can lead
  into a protected folder (Near Your Projects, Enclosing Folder) and for a pasted path,
  which is resolved before Confirm opens and goes there only with a project. An answer counts only on the screen that asked:
  after the person went elsewhere it moves nothing and shows no alert (both from review).
- The demo Mac allows its protected folders. The UI fixture has one that is denied and one
  that opens.

## Decisions

- **The owner accepts that a remote request can cause the first macOS prompt.** The plan's
  Open questions said that it must not. The owner's reason: most people have allowed these
  folders in Prowl on the Mac, and a refusal for all of them costs more than a prompt that
  waits on the Mac. The alert for `no_answer` says that macOS is asking there.
- **No test before the read.** macOS has no public call that tells whether an app may read
  Desktop, Documents or Downloads. The read itself is the test; the deadline tells a prompt
  from a grant or a denial.
- **The try is scoped to the named path.** This keeps the number of prompts that one action
  can cause at one.
- **Delete from the phone is not added.** With no one-tap add, a Profile exists only after
  Save. `profiles remove` would be a new command and a new capability.

## Measured

On a Mac where the Debug app had no decision for Documents (2026-12-05):

- `folders list ~` answers in 0.09 s, marks the four folders `needs_mac` and causes no
  prompt.
- `folders list ~/Documents` causes the macOS prompt and answers `no_answer` after 10.7 s.
  While the prompt is open, the same command and `projects resolve` below Documents answer
  `no_answer` in 0.04 s.
- `folders list ~/Library` lists at once. `~/Library/Mail` answers `denied` at once, with no
  prompt (it needs Full Disk Access).
- macOS shows one prompt at a time: with the Documents prompt open, Desktop and Downloads
  waited too and answered `no_answer` at the deadline, each holding one read. Since then
  one open that can ask runs at a time (`LocalFolderAttempts`): the next waits for its turn,
  and when the open before it has waited for a second it starts no read and answers
  `no_answer`. So one prompt holds one read place, also when requests arrive together
  (from review). Measured again: with the Documents prompt open, Desktop and Downloads
  answer `no_answer` in 0.04 s. Library itself never asks and is opened without a turn. A request that waits for its turn
  gives its read place back, so folders that need no prompt keep listing. When its turn
  comes it may read on only with a free read place; else it opens nothing and answers that
  the Mac is busy, so the reads that run never pass the limit (both from review).
- A prompt stays on the Mac after Prowl quits, until a person answers it.

- After the person denied Documents: `folders list ~/Documents` and `projects resolve`
  below it answer `denied` in under 0.1 s with no prompt, so a denial is `EPERM`.
- After the person allowed Desktop and Downloads: both list at once, and `projects resolve`
  below Desktop returns the project. `folders list ~` still marks all four `needs_mac`.
- The reads that had passed their deadline ended when the prompt was answered, and no later
  command was taken for `no_answer`.

## Left open

- A repository whose root or Git folder is in another protected location than the named
  folder still answers `not_tried`.

## Verification

- App: `LocalFolderBrowserTests` (a named protected folder is opened and read, a denied one
  is not, a listing opens none, a named link is followed and tried, a folder that waits is
  not opened twice; the strict tests without an attempt stay), `CLIProjectsCommandHandlerTests`
  (allowed, denied for `resolve`, `folders list` and `add`, no open during a listing, a
  folder that waits answers `no_answer` at the deadline and at once for the next command,
  a project in a protected location needs no try), `MirrorProjectSetupTests`.
- iOS: `MirrorAddProjectTests` (open works, `denied`, `no_answer`, a refusal without a
  reason, another failure), `MirrorHostProfilesTests`, UI tests for Add Profile (choose,
  cancel, save) and for a denied and an allowed protected folder.

## Refs

PR: #1209.
