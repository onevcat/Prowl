# 099.012 — D3b: iOS project management page and the first project after pairing

## Context

Slice D3 of [000-plan.md](000-plan.md), project half. The Profile half is
[011](011-d3a-ios-profile-management.md). This part is on top of D2
([010](010-d2-ios-add-project.md)) and uses its Add Project sheet without a change. The
plan's rules do not change.

## Change

- `MirrorHostProjectsModel`: reads `list` of one Mac and makes one row for each project
  root and host, in the order of the Mac, with the number of its worktrees. It reads
  `list.worktrees` when the Host sends it (projects without a pane are there), else the
  worktrees of `items`. A remote (SSH) project is a row of its own with the label of its
  host, also at the path of a project on the Mac. No new command.
- `MirrorHostProjectsView`: the management page. The projects of the Mac (name, folder,
  worktree count) and "Add Project…", which opens `MirrorAddProjectView` with the roots of
  the projects on the Mac as `knownRoots` (D2's rule: the sheet browses the Mac). When the sheet closes with a project, the page reads the list
  again.
- `MirrorProjectsSection` in Settings: one row for each Host entry, under Agent Profiles and
  with the same rules. A row opens the page when the entry is connected and the Host lists
  `project-add-v1`; otherwise it says "Not connected" or "Update Prowl on the Mac".
- `MirrorMissingProjectStep` on the empty Agents screen: when the Mac has no project, the
  step says so and offers "Add Project…". A read that fails shows its reason and "Try
  Again". The step is above the Profile step: where, then who, as in New Session.
- UI fixture: the "Mac right after pairing" has no project now, and its `list` reports only
  what Add Project added.

## Decisions in this slice

- **The rows do nothing on a tap.** The plan gives the page a list and an add. Remove,
  rename and worktrees stay on the Mac, and the footer says so.
- **A project that the Mac stored and could not open leaves its reason on the page.**
  `projects add` then answers `PROJECTS_FAILED` with `details.added` true, and `list` does
  not have the project. Without the message the page would look as if the add did nothing.
  The next add that ends well removes it.
- **A second Settings section, not one page for a Mac with both lists.** The plan says
  "Settings → Hosts → a Mac → Profiles and Projects". D3a made a section with one row for
  each Host entry; this part follows it so that the two halves look the same. One page for a
  Mac with both lists is a change of both halves and can follow when the two lines are
  merged.
- **The Add Project sheet is not changed.** On an existing project its button says "Select"
  and its text speaks about New Session. From Settings, "Select" closes the sheet and the
  list is read again. The wording can be made general when the sheet is next edited; it is
  in D2's PR, which is in review.

## Verification

- Unit: `MirrorHostProjectsTests` (one row for each root from `items` of an older Host, a
  Mac without a project, a failed load, a project from the sheet, a project that the Mac
  could not open).
- UI (iPad simulator): `testSettingsListsTheProjectsOfAMacAndAddsOne` opens Settings →
  Projects → the Mac and adds a suggested repository.
  `testANewMacOffersTheFirstProjectOnTheEmptyAgentsScreen` uses the fixture Mac with no pane,
  no project and no Profile: both steps show, a pasted path adds the first project, the
  project step goes away and the Profile step stays.
- Not done: a run against a real Host.

## Refs

PR: (pending). Base: D2 (#1205), with D3a (#1203) merged in.
