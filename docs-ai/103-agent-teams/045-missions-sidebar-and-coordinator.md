# 045 — The Missions page and the coordinator

The sidebar gets a second page with one flat list of all Missions, and **New Mission** starts a coordinator from one
text. onevcat asked for both during the acceptance of release 2 and chose the layout in a mock on 2026-12-30.
This page replaces the rows of Missions and agents below the worktrees
([036](036-mission-summary.md#the-sidebar)). The states and their reasons stay those of 036.

The [mock](https://app.raft.build/artifacts/VSh6QJ5sRSyWDqSJgwixAs) (version 3, needs a login) shows each state below.
Its data is invented. Where this text and the mock differ, this text applies.

| The list | The row of a worktree | New Mission |
| --- | --- | --- |
| ![The Missions page](045-missions-sidebar-and-coordinator/missions-page.png) | ![The Repos page with one mark for each Mission](045-missions-sidebar-and-coordinator/repos-page.png) | ![The form with one text field](045-missions-sidebar-and-coordinator/new-mission.png) |

## Decisions

| Decision | Rejected | Reason |
| --- | --- | --- |
| Text tabs in the line of the "Repositories" header | A segmented control in its own line | The sidebar already has one segmented control at the top, and the tabs use no more height. onevcat, 2026-12-30. |
| A click on a row opens the pane of the lead; the chevron opens the row | A click opens the row | A Mission is like a chat: a click goes to the conversation. onevcat, 2026-12-30. |
| The Missions of a coordinator are below it, and the group has the place of its most urgent row | One flat order, with the name of the coordinator in each row | One request stays together. onevcat, 2026-12-30. |
| The person gives one text, and a coordinator splits it | A form with a team, a worktree and a brief | The person does not know the best split before the work starts. onevcat, 2026-12-30. |
| A worktree row keeps only a mark | Rows of Missions and agents below it | Two lists of the same Missions compete, and the agents outside of Missions are in Active Agents. |

## The two pages

- While the switch of Missions is on and "Show Missions in the sidebar" is on, the line of the "Repositories" header has
  the tabs **Repos** and **Missions**. If one is off, the sidebar is the one of today, with no tab and no mark. The
  setting keeps its stored value; its label loses "and agents".
- A horizontal swipe or a click on a tab changes the page. The change follows the fingers and stops at a page. With
  Reduce Motion, a click changes the page at once.
- The tab **Missions** always has its mark, on each page: the number of rows in the first part of [the order](#order),
  else a dot for a completed Mission that the person did not see. The number counts rows, not items: a Mission with two
  questions counts once.
- The top control, the footer, Active Agents and the toggle of all repositories do not change. The toggle is only on the
  Repos page. Each page keeps its scroll position. The app saves the visible page and starts with it; the first time it
  is Repos.
- The command that shows the selected worktree in the sidebar goes to the Repos page. A selection by a hotkey does not
  change the page. The order of worktrees and their hotkeys do not know the Missions page.
- The hidden page takes no focus and no hotkey, and VoiceOver does not read it.

## The list

**New Mission** is a full-width button above the rows and stays there when the list scrolls. In an empty list it is the
main item of the page, with one sentence that says what a coordinator does.

### Rows

| Part | Content |
| --- | --- |
| First line | The chevron, the name, a dot for an end that the person did not see, and the time |
| Second line | The mark of the state, "Needs you" or "Problem" when it applies, and the reason of the summary |
| Third line | The repository and the worktree, and the icons of the members (three, then "+n") |

- The reason has two lines when the row needs the person or has a problem, else one. The tooltip and the open row have
  all of it. The state is a shape and a text, never a color only.
- The time is the last event of the Mission in the log, such as a task, a report, a question or an accept. The turn of a
  member is no event, so a Mission that works does not change its place each minute.
- The row of the Mission whose pane has the focus is selected.
- **A click opens the pane of the lead.** If the lead is gone, the click opens the row, because the buttons that bring
  it back are there. The chevron always opens and closes the row. All rows are closed at first.
- **An open row has**, in this order: the first line of the question or the text of the result, the buttons, and the
  members and workflow roles with their states. A click on a member opens its pane.

A coordinator has a row too: its icon, its name, its state, and "Coordinator · 3 Missions". Its chevron hides its
Missions. It has no worktree in the third line and no list of members. See [The coordinator](#the-coordinator).

### Order

1. **Needs the person:** needs you, then problem.
2. **New:** a completed Mission that the person did not see.
3. **In progress:** running and waiting, then the ones that the person paused.
4. **Completed** and seen.

- The latest event is first in each part. The parts have no titles, because the marks show them.
- A Mission or coordinator that starts from **New Mission** is the first row until it runs.
- **A pause of the person is no problem in this order**, although its summary is `problem`: the person made it and needs
  no call. An automatic pause of the wake breaker stays in the first part. If the paused Mission also needs the person,
  its state is `needs_you` and it is in the first part.
- **A completed Mission whose lead works again is in progress.** A person can type in the pane of the lead after the
  accept, and no task records it. The row says that the lead works, from the activity of `044-mission-activity.md`.
- **A group is a root with all its Missions.** The root is a coordinator, or a Mission of the person that has child
  Missions. The group has the place of its most urgent row, also while it is closed, and the root stays first in it. The
  other rows have the same order inside the group. All of them have one indentation; the third line of a deeper child
  starts with "for" and the name of its parent. Three levels of indentation do not fit in 220 points.
- A row moves with a short animation. While the pointer moves above the list, the order waits until the pointer rests
  for two seconds or leaves, so that a click does not hit a different Mission.

### Buttons in the open row

| State | Buttons |
| --- | --- |
| The result waits for the person | **Accept**, **Return…** |
| A question or a request for the person | **Answer…** opens the item in Needs You |
| Running or waiting | **Pause** |
| Paused | **Resume**, or **End Automatic Pause** |
| Interrupted, or an agent is gone | The buttons of [037](037-resume-tree.md#the-buttons-of-the-app) |
| Completed | **Close Mission**; with a planned close also **Keep Open 3 Days** |

- The buttons run the same commands as Needs You and the Command Palette, so the rules are the same. Accept and Return
  carry the version that the row shows. When the item changed, nothing is sent and the row says why.
- **Return…** asks for the reason in the row. **Close Mission** in the context menu of each other Mission uses the
  confirmation of [035](035-close-and-reopen.md).
- Needs You keeps all its items. A decision in one place ends the item in the other.

### The planned close

A completed Mission closes after three days with no activity. The notice of the day before is quiet: it is the reason
line of the completed row, with the planned date first ("Closes on Dec 31"). It is no item of Needs You, it has no
notification, and it does not move the row. **Keep Open 3 Days** moves the close by 72 hours. If the close cannot
happen, the line says what stops it. The data comes with the automatic close (B3b, the early part).

### Recently Closed

A section at the end of the list, closed at first. It reads the history of `043-recently-closed-missions.md`
only when it opens, so its title has no number: the mock shows one, but a count of all closed Missions says nothing.

- A row has the name, the time of the close, the reason, the repository and the worktree. The section shows 20 teams and
  **Show More**.
- **Reopen** uses the checks of 043. It is disabled with the reason when the worktree is gone. A failure stays in the
  row. After a partial reopen, the Mission is a row of the list again, and it names each member that did not come back.
- The menu has **Show Log**, a sheet with the events up to this close, and **Copy ID**.

## The marks of worktrees

- The row of a worktree, a folder and a workspace has one mark for its Mission, with the same shapes as the list. A
  Mission that works or waits has the mark of a team, a paused one the mark of a pause, and a completed and seen one a
  check mark. With two Missions, the more urgent one gives the mark.
- A click on the mark changes to the Missions page, scrolls to the row, and shows it for a moment. The tooltip has the
  name and the reason.
- The rows of Missions and agents below the worktrees go away. A prompt in a pane of the worktree still comes first in
  the mark of its agents.

## New Mission

A sheet with one required field, **What do you want done?** Start is disabled while it is empty, and Command-Return
starts. A line below says that a coordinator splits the text into Missions and chooses the places. The
line names the trust question of Claude Code only when Prowl expects one.

**Options** is closed at first and shows its values in one line:

- **Coordinator:** the Agent Profile. The sheet starts with the last one used here.
- **Where:** "Let It Decide" with the list of repositories, all selected; or the current worktree. The second one starts
  one Mission with a lead there and no coordinator, and the profile is the one of the lead. If a Mission uses this
  worktree, Start is disabled and the line names that Mission.
- The repositories are a real limit: `mission start` refuses a different one, also for a child Mission.

While all Missions are paused, Start is disabled and the sheet offers **Resume All**, because a start is refused then
([038](038-mission-pause.md)). The app keeps the text when the sheet closes without a start.

### After the start

The sheet closes, the Missions page shows the new row, and its pane opens on the right.

| Moment | The row says | The person can |
| --- | --- | --- |
| Start | "Starting the coordinator…" | Open the pane |
| The coordinator reads | "Reads your request and the repositories." | Type in the pane |
| Missions start | "Coordinates 2 Missions." Each new Mission is a row below: "Creating worktree…", "Starting lead…", then its summary | Open each pane |
| It asks | Needs you: the first line of the question | Answer in Needs You or in the pane |
| A trust prompt, in the coordinator or in a lead | Needs you: "Claude Code may ask you to trust this folder. Answer in the pane of the lead." | Click the row to open that pane |
| The coordinator does not start | Problem: "The coordinator didn't start: its command ended at once." | **Edit and Retry** (the sheet with the same text), **Remove** |
| The coordinator is gone and has a session, as after a restart | Problem, with the reason | **Resume** |
| The lead of a new Mission does not start | Problem in the row of that Mission | The buttons of 037 |
| A start of the coordinator is refused, for example because the worktree cannot be made | No new row: the coordinator gets the error and decides | Read it in the pane |

A refusal before the launch stays in the sheet with its reason. For one Mission in the current worktree this includes a
worktree in use and the limit of live panes. A coordinator does not count for that limit.

**Remove** is not possible while a Mission of the coordinator is open. The mock shows a row for a worktree that cannot
be made; the app has none, because the start is refused as a whole.

## The coordinator

<!-- onevtail writes this part: the early record, the folder, the card, the trust question. -->

## Open items

- The lead adds a seat after the start.
- An agent that the person started by hand starts a Mission: is the person the parent?
- The coordinator is gone: its Missions go to the person, or to an agent that the person chooses.

## Verification

The slices are in [slices.md](slices.md#the-missions-page-and-the-coordinator). For the page as a whole:

- Unit tests give each state of 036 and compare the part, the order in it, the group and the mark of the tab.
- A Debug build with the scenarios of release 2: swipe with a trackpad, a vertical scroll in each page, 220, 260 and 320
  points, light and dark, VoiceOver, Reduce Motion, and a list of 50 Missions with no slow scroll.
- With the switch of Missions off, the sidebar is the same as before this change.
