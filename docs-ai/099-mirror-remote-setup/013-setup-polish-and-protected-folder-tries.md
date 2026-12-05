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
  on the Mac, and the person stays in the list. Confirm shows the same text for a pasted
  path, with **Try Again**.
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

## Left open

- **Measurement on a Mac.** The three outcomes follow how macOS is known to act (a read
  blocks while the prompt is open; a denied folder fails with `EPERM`). They were not
  measured with a reset TCC database: `tccutil reset` needs a person at the Mac to answer.
  The code does not depend on which read triggers the prompt: a denial and a deadline are
  handled wherever they occur.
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
