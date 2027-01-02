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
- The command that shows the selected worktree in the sidebar goes to the Repos page, and so does a new empty group. A
  selection by a hotkey does not change the page. The order of worktrees and their hotkeys do not know the Missions
  page.
- The hidden page takes no focus and no hotkey, and VoiceOver does not read it.
- A folder that the person drops on the sidebar is added from each page.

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
- While all Missions are paused, one line above the list says so and stays there when the list scrolls. The rows do not
  repeat it. Each row says only its own pause, if it has one, and its own reason. It does not say where to end a pause,
  because the page has the buttons. The tooltip and the summary of `mission status` still have the full text.
- The time is the last event of the Mission in the log, such as a task, a report, a question or an accept. The turn of a
  member is no event, so a Mission that works does not change its place each minute. The events that Prowl writes for a
  quit, and a reminder about an open question, do not count: a restart keeps the times and the order. A coordinator has
  the time of the latest one of its Missions and of its own events: the submit, the start, a start that failed, and a
  turn that ended while no Mission of it runs.
- The row of the Mission whose pane has the focus is selected. On the canvas, this is the pane of the card with the
  focus.
- **A click opens the pane of the lead.** If the lead is gone, the click opens the row, because the buttons that bring
  it back are there. The chevron always opens and closes the row. All rows are closed at first.
- **When the reason tells the person to look at a different pane, the click opens that pane**, also when the lead is
  gone. This is the pane of a member or a workflow role that shows a prompt, stopped with an error, or was not detected,
  and of a role that stopped while a member waits for it.
- **An open row has**, in this order: the first line of the question or the text of the result, the buttons, and the
  members and workflow roles with their states. A click on a member opens its pane.

B15 has the question, the buttons that exist before it, and the agents. The text of the result comes with its buttons
(B16).

A coordinator has a row too: its icon, its name, its state, and "Coordinator · 3 Missions". Its chevron hides its
Missions. It has no worktree in the third line and no list of members. See [The coordinator](#the-coordinator).

### Order

1. **Needs the person:** needs you, then problem.
2. **New:** a completed Mission that the person did not see.
3. **In progress:** running and waiting, then the ones that the person paused.
4. **An old result:** it waits for the person, and [its reminder ended](050-old-results.md).
5. **Completed** and seen.

- The latest event is first in each part. The parts have no titles, because the marks show them.
- A Mission or coordinator that starts from **New Mission** is the first row until it runs.
- **A pause of the person is no problem in this order**, although its summary is `problem`: the person made it and needs
  no call. An automatic pause of the wake breaker stays in the first part. If the paused Mission also needs the person,
  its state is `needs_you` and it is in the first part. If it also has a problem of its own, such as a member that
  is gone, it stays in the first part too.
- **A completed Mission whose lead works again is in progress.** A person can type in the pane of the lead after the
  accept, and no task records it. The row says that the lead works, from the live state of its pane. The versions of
  `044-mission-activity.md` only stop an automatic close, and they give no state.
- **A group is a root with all its Missions.** The root is a coordinator, or a Mission of the person that has child
  Missions. The group has the place of its most urgent row, also while it is closed, and the root stays first in it. The
  other rows have the same order inside the group. All of them have one indentation; the third line of a deeper child
  starts with "for" and the name of its parent. Three levels of indentation do not fit in 220 points.
- A row moves with a short animation. While the pointer moves above the list, the order waits until the pointer rests
  for two seconds or leaves, so that a click does not hit a different Mission. A Mission that starts in this time shows
  at once: a new group at the end of the list, and a new child at the end of its group. Only the groups after a new
  child move down.

### Buttons in the open row

Each line below is a fact of its own, so a row can have the buttons of more than one line. For example, a paused Mission
with a result and no lead has the buttons for the result, for the lead and for the pause.

| Fact | Buttons |
| --- | --- |
| A successful result with no open work waits for the person | **Accept**, **Return…** |
| A successful result waits, and open work stops the accept | **Return…**, and the line names the open work |
| A failed result waits for the person | **Return…**, **Cancel Task**, which asks again in the row |
| A question or a request for the person | **Answer…** opens the item in Needs You |
| The lead is gone, or Prowl quit | The buttons of [037](037-resume-tree.md#the-buttons-of-the-app): **Resume Mission**, **Resume Lead**, **New Session** |
| The parent agent is gone | **Choose a New Parent…**, as in [037](037-resume-tree.md#a-new-parent) |
| The Mission has no pause of its own, and is not completed | **Pause** |
| The Mission has a pause of its own | **End Pause**, or **End Automatic Pause** |
| Completed | **Close Mission**; with a planned close also **Keep Open 3 Days** |

- The buttons run the same commands as Needs You and the Command Palette, so the rules are the same. The buttons for a
  result carry the version that the row shows. When the item changed, nothing is sent and the row says why.
- **To end a pause and to bring sessions back are two things** ([038](038-mission-pause.md)). Thus the button is End
  Pause here, and not "Resume Mission" as in the menu of today. It ends only the pause of this Mission. While all
  Missions are paused, the list has a line above the rows with **Resume All**, and each other pause stays.
- A member that is gone has no button. Its lead gets the notice and decides, and the line says who is gone.
- **Answer…** opens the popover of the bell at the item. Where the window has no bell, it first shows the pane that asks.
- **Return…** asks for the reason in the row, and so does an accept that needs one ([041](041-gate-verdicts.md)). While
  the text field has the focus, no row moves, and the keys that select a worktree or an agent or delete a worktree do
  nothing. The key that deletes a worktree does not change the text. Escape closes the field and keeps its text. Needs
  You has the same text.
- **Close Mission** is also in the context menu of each other open Mission. In both places it uses the confirmation and
  the checks of [035](035-close-and-reopen.md), also for a completed Mission: its lead can work again after the accept.
- Needs You keeps all its items. A decision in one place ends the item in the other.

### The planned close

A team Mission must have an accepted brief and no work in progress. An accept by the parent agent counts too.
Neither the seen mark nor the position of the row enters the decision. Work or input in a member pane cancels the
plan ([044](044-mission-activity.md)). When work stops, a new three-day interval starts. A pause of the
Mission or of all Missions does the same: the interval starts again when the pause ends. An older installation
without a timer starts that interval on the first observation, not on the date of the last event.

After 48 hours the reason line of the completed row shows the planned date first ("Closes on Dec 31."). It is no
item of Needs You, has no notification and does not move the row. **Keep Open 3 Days** starts a new 72-hour interval
at the click. An action for an old notice cannot change a new plan. If the close cannot happen, the line says why
("Kept open. …"), and the tooltip has the time of the next check. If Prowl cannot save the new interval, the
row says that the close is still planned.

The plan needs at least 72 hours of inactivity **and** 24 hours when Prowl can show the notice. The person need not
open the Missions page, scroll to the row or read it. If Prowl was not running when the notice was due, it first
offers the notice on the next start and allows a full day. If it quit during that day, only the remaining time runs
after the restart. While **Show Missions in the sidebar** is off, no row can show the notice, so no Mission closes
because it was idle for three days. The close after a merged pull request ([048](048-mission-close-after-merge.md)) is
a different path and does not read that setting. Neither time outside Prowl nor a build without the notice line
supplies notice time. A normal quit saves the progress. An unexpected exit can delay a close until Prowl makes up the
time since its last checkpoint. A timer that is due is not permission to close: the safety checks still apply.

### Recently Closed

A section at the end of the list, closed at first. It reads the history of
[043](043-recently-closed-missions.md) only when it opens, so its title has no number: the mock shows one, but a count
of all closed Missions says nothing.

- A row has the name, the time of the close, the reason, the repository and the worktree. The section shows 20 teams and
  **Show More**. While it is open, it reads the history again when a Mission opens or closes, and when a worktree
  comes, goes, or is archived or restored. It always reads from the newest close, because a new one moves the others.
  While the pointer moves above the list, the read waits: a new row would move a different button below the pointer.
- **Reopen** uses the checks of 043. It is disabled with the reason when the worktree is gone, archived or replaced.
  The page shows the row of the Mission when it opens, and does not move the focus to a pane. After a
  failure the section reads the history again. If the Mission is still closed, the cause is in its row here. If its lead
  did not start, the Mission is open and interrupted ([035](035-close-and-reopen.md)): it is a row of the list again,
  with the cause and the buttons that bring the lead back.
- After a partial reopen, the Mission is a row of the list too, and it names each member that did not come back until
  the person closes the row.
- The menu has **Show Log**, a sheet with the events up to this close, and **Copy ID**. The sheet has the event names of
  `prowl mission log`, so that the person and an agent use the same words.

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
A second line says that Codex has no network and how to permit it. It shows when an enabled Profile of Codex gets the
socket values of [below](#commands-without-a-question), by the check of the launch.

**Options** is closed at first and shows its values in one line. A click anywhere in that line opens or closes it. It
opens and closes like a blind: its content stays in place, and the sheet changes its height in the same animation. The
buttons stay at the lower edge. With Reduce Motion there is no animation. The line:

- **Coordinator:** the Agent Profile. The sheet starts with the last one used here. It lists only Profiles whose
  sessions Prowl can continue. With none, the sheet says why and opens the settings of the Profiles.
- **Where:** "Let the Coordinator Decide" with the list of repositories, all selected; or the current worktree. The
  second one starts one Mission with a lead there and no coordinator, and the profile is the one of the lead. If a
  Mission uses this worktree, Start is disabled and the line names that Mission.
  The Mission has the first line of the text as its name, and the person as its parent. The sheet waits until the lead
  has its pane, because Prowl removes the Mission when the lead gets none. It then opens that pane. Any enabled Profile can
  be the lead, also one whose sessions Prowl cannot continue. When no Profile can be the coordinator, the choice stays
  visible above the notice for this reason. A retry does not offer this place, because its row is that
  of a coordinator.
- The repositories are a real limit: `mission start` refuses a different one, also for a child Mission.
- **The Missions can use:** all enabled Profiles, all selected. This is no limit, and a Profile that the person adds later
  is permitted too. When the person removes a check mark, the coordinator can use only the selected ones. With none, Start
  is disabled. onevcat, 2026-12-30: 「这里的 UI，默认都勾上吧」, because an empty list that permits everything is the
  opposite of what a person expects.
- This is a real limit too. `mission start` refuses a different Profile before it makes a worktree, for each seat and
  also for a child Mission, and names the seat and the permitted Profiles. The request of the coordinator keeps the limit,
  so a restart and Edit and Retry have it. A Profile that is new since then stays without a check mark. The Profile of the
  coordinator itself does not need to be one of them. The form then says that the coordinator still uses it.
- The next form has all Profiles selected again, because the limit is for one request. The form keeps the Profile of the
  coordinator.
- The form is never higher than the window. Its content scrolls, and the buttons with the reasons that stop a start stay
  visible. A list that is too long ends in the middle of a row.
- A Profile can have a description: what it is for and when to use it, in the words of the person. The list shows its
  first line below the name, and all of it as the help text.
- The card of the coordinator does not forbid a model or a size of team. It says: choose a Profile by its description,
  or by its model and effort when it has none, look at the size of the work, and say in the report why a team has more
  than its lead.
- **One field, `description`:** the name of the Profile is already the short part, such as "Reviewer". `prowl profiles
  list` gives the full text to the coordinator, so it has a limit of 2,000 characters. The text is for the one who
  chooses; see [The person and the position](000-plan.md#the-person-and-the-position).

While all Missions are paused, Start is disabled and the sheet offers **Resume All**, because a start is refused then
([038](038-mission-pause.md)). The app keeps the text when the sheet closes without a start.

### After the start

The sheet closes, the Missions page shows the new row, and its pane opens on the right.

| Moment | The row says | The person can |
| --- | --- | --- |
| Start | "Starting the coordinator…" | Open the pane |
| The coordinator reads | "Reads your request and the repositories." | Type in the pane |
| Missions start | "Coordinates 2 Missions." Each new Mission is a row below: "Starting lead…", then its summary | Open each pane |
| It asks before it starts a Mission | Needs you: "Ended its turn and started no Mission." | Click the row and answer in the pane |
| A trust prompt, in the coordinator or in a lead | Needs you: "Claude Code may ask you to trust this folder. Answer in its pane." | Click the row to open that pane |
| The coordinator does not start | Problem: "The coordinator didn't start: its command ended at once." | **Edit and Retry** (the sheet with the same text), **Remove** |
| The coordinator is gone and has a session, as after a restart, and its work is not completed | Problem, with the reason | **Resume** |
| The lead of a new Mission ends after its pane opened | Problem in the row of that Mission | The buttons of 037 |
| `mission start` of the coordinator fails, for example because the worktree cannot be made or the lead has no pane | No row stays: the coordinator gets the error and decides | Read it in the pane |

The buttons are in the row while the state is a problem or completed. The context menu always has those that apply.
**Remove** asks first. The pane opens only when the person still looks at the same place as at the start.

A refusal before the launch stays in the sheet with its reason. For one Mission in the current worktree this includes a
worktree in use and the limit of live panes. A coordinator does not count for that limit.

The mock shows rows for a worktree that Prowl makes and for one that cannot be made. The app has none: Prowl registers a
Mission after its worktree is there, and removes it when its lead gets no pane.

## The coordinator

New Mission starts one agent from a Profile and gives it the request of the person. The agent is a *coordinator*: it is
in no Mission, it splits the request into Missions, and it is their parent ([000](000-plan.md#mission-lifecycle)). The
CLI and the store have the parts already. This section adds the early record, a place for the pane, and the card.

Three runs with real models (2026-12-30, Claude Haiku, two small repositories, the same request, one run each) are the
base of the decisions:

| The coordinator had | Result |
| --- | --- |
| The `prowl-cli` skill, and a request that names Missions | Two Missions, checked and accepted. It searched the disk for the repositories, polled, and the work had no commits. |
| The same skill, and a request that does not name Prowl | No Mission. It changed the main checkout of both repositories itself. |
| The first draft of the card | The correct two repositories from `prowl worktree list`, the second Mission after the first was accepted, no polling, commits on the branches, about 90 seconds. |

Not measured: a different runtime as the coordinator, a restart, a large repository, and a request that is not clear.

### The early record

Until now a coordinator got its row in `missions` when it started its first Mission, and the start needed its native
session. The Missions page shows the coordinator from the submit of the form. Thus New Mission saves the row first.

1. **Submit.** One transaction saves a row of the kind `coordinator` with the state `starting`: the request, the
   Profile, and the options. It has no agent yet. A start that Prowl refuses at once (all Missions are paused, the
   Profile is gone) saves nothing, and the form stays open.
2. **Launch.** When the pane opens, the row gets the pane and the agent ID, which Prowl makes at the launch. Prowl does
   this before the agent can run a command, so `mission start` finds this row and does not make a second coordinator.
3. **Session.** When Prowl knows the native session, the state is `running`.

- **The rule for a parent does not change.** A coordinator with no native session cannot start a Mission
  (`MISSION_PARENT_NOT_DURABLE`). Today the check of the session is only for an agent that has no row, so the check must
  move: a row alone does not prove a session.
- An agent that starts a Mission from a pane that New Mission did not open becomes a coordinator as before. Its row has
  no request.
- **A failed start keeps the row** with its cause, and has the state `interrupted`. The session decides what the person
  can do: with no session **Edit and Retry** or **Remove**, with a session **Resume**. Retry uses the same row with a
  new agent. Keep the failed pane until the new one is bound and shown, so the folder never loses its last tab
  during a successful retry. If the person moved away, close the failed pane without showing the new one. If a
  later start or resume still uses the failed pane as its starting point, wait for it to finish before closing the
  pane. An automatic tab selection must not count as a move by the person. If the launch fails, close both panes and
  keep the interrupted row unless the person removed it.
- **This is the only case in which a coordinator is `interrupted`.** A coordinator that ran before a quit keeps its
  state, and its agent record says that it is gone, as in [029](029-b1a-mission-core.md).
- **The first turn is a turn of the person**, because the person sent the request. Prowl must not record it as a
  delivery, or a question at its end is [quiet](039-mission-reminders.md#a-quiet-turn).
- **A quit during the start** is a failed start with the cause "Prowl quit before the coordinator started". Today the
  recovery at the start of the app deletes each row that is `starting` and each member with no agent. It must keep
  these.
- When the start of its first Mission fails, Prowl removes a coordinator that has no other Mission. A coordinator from
  New Mission stays, because the person started it.
- **Resume** after a restart is `agents resume`, also when the coordinator has no Mission. `mission resume` starts it
  first when one of its Missions is resumed, as before ([037](037-resume-tree.md)).
- **Resume in the row shows the new pane** when the person did not go to a different place meanwhile, as a start does.
- **A restart restores no tab in the folder of the coordinators.** A resume uses a new tab, and only the row of a
  coordinator goes to this folder, so a restored shell would stay for good. A shell that the person opened there is
  not restored either.

The columns of `missions` are sufficient. The database keeps its version.

### The state of the row

The first line that applies gives the state. It is the state of the coordinator itself; the order of the group also uses
its Missions. Until now a coordinator had no state for a surface ([036](036-mission-summary.md#the-states)).
`mission status` does not change.

| State | When |
| --- | --- |
| Needs you | Its pane shows a prompt: folder trust or a permission |
| Needs you | It has an open question to the person. The reason is the first line of the oldest one |
| Problem | It did not start, or it is gone before it started a Mission or while one is not completed. The reason says if its agent ended or if Prowl quit |
| Problem | Prowl has not detected its agent, or its last turn ended with an error of the runtime |
| Running | It starts, or its turn or its background work runs |
| Waiting | Its turn ended, and it has a Mission that is not completed or an item to read |
| Needs you | Its turn ended, and it never started a Mission: it asks for something, or it did not split the request |
| Completed | All its Missions are completed or closed. New until the person sees its pane, because its last text is the report |

- **A question of a coordinator is an item of Needs You.** It asks with a command, see
  [below](#a-question-of-the-coordinator). Prowl does not read the text in the pane. A question that is only there shows
  as "It ended its turn and started no Mission", or only as waiting while its Missions run. The card thus tells it to
  use the command.
- A coordinator that is gone and has only completed Missions is no problem. Its row stays completed and has **Resume**.

### A question of the coordinator

A coordinator asks the person with `prowl mission report --kind question --text -`, as a lead does. `--approval` works
too. The coordinator is from New Mission, or it is an agent that the person started and that started a Mission.

- **The question is in no Mission.** It is no open work, so each Mission can send its result and close. A question that
  names a task of a Mission would hold it, so Prowl refuses such a `--task`.
- **The person answers in Needs You or in the pane.** The open row of the coordinator has **Answer…** for each
  question, as the row of a Mission has. The oldest question is the reason of the row, so its text is not there again. After an answer in the pane, the coordinator passes it on with
  `mission reply --from-person`, by the rules of [042](042-decision-through-lead.md).
- **The turn in which it asks ends with no second reminder**, because the question called the person. Only this turn is
  quiet: the next turn has the usual [rules](039-mission-reminders.md#a-quiet-turn), also while the question is open.
  When the person types in the pane after the question, or the pane shows a prompt, the turn is not quiet.
- **The question stays while the coordinator has its row.** When its agent is gone, the answer waits in its inbox for
  **Resume**. When the person closes the pane and no Mission is open, the row and the item go away, and a resume brings
  both back. The event `question.asker_pane_closed` records the close. An answer that the person did not send stays in Needs
  You, with a text that says so, and is in the field again after the resume. "Dismiss" deletes it. **Remove** withdraws
  the question, and its confirmation says how many questions have no answer. A removed coordinator cannot ask again,
  also after a resume.
- **A close of the pane asks first while a question is open.** It is the usual confirmation of a close, for ⌘W and for
  the button of the tab. It says how many questions have no answer, and if the row goes away. A row that went away has no
  button in the app: only `prowl agents resume` brings it back with its questions. A `prowl close` of the person asks
  too. A `prowl close` of an agent, a close with `--force` and `prowl worktree archive` do not look at the questions.
- **A coordinator that the person started by hand** has a row only while a Mission of it is open. The row shows its
  question as above. With no row, the question is in Needs You and is answered there or in the pane, until the pane
  closes.

### The end of the row

- **A coordinator from New Mission stays until the person removes it**, also when all its Missions are closed: this row
  is the only way to its pane. **Remove** closes the pane and the row, and is for the person only. When the person
  closes the pane and no Mission of the coordinator is open, the row goes away too. It comes back when the agent is
  resumed. The row of a failed start stays without its pane, because it has the only copy of the request.
- **Prowl refuses Remove while a Mission of the coordinator is open.** A completed Mission is open until it closes.
- **A different coordinator has a row only while one of its Missions is open.** Its pane belongs to a worktree of the
  person.

### The folder

All coordinators from New Mission run in one folder that Prowl makes: `~/.prowl/coordinator/`. Each has its own tab. The
folder is a project of the kind `plain`, because the state of a terminal needs a worktree. An agent that the person
started stays in its own worktree.

**One folder for all, not one for each.** Claude Code stores the answer to its trust question by folder, and an answer
for one folder does not cover the folder next to it ([007](007-a9-folder-trust.md)). A new folder for each coordinator
would ask at each New Mission. The conversations stay apart: Prowl resumes each agent by its exact native session ID, as
it does for the members of a Mission, which also share one folder. The briefs go to stdin, so two coordinators do not
write the same file.

- **Prowl hides the folder in each list of projects**: the Repos page, its order and its hotkeys, the Command Palette,
  and `prowl worktree list`. It is not in `repository-entries.json`, so the person cannot remove or archive it by
  accident.
- **The pane stays in each list of panes and agents**: Active Agents, Canvas, the Shelf, `prowl list`, and
  `prowl agents list`. The coordinator row of the Missions page opens it.
- **On the Shelf, all coordinators share one book**, because they share the folder. Its spine says “Coordinator” and has
  one tab for each coordinator. The book is always the last one, so the numbers of the other books do not change. It
  opens when a coordinator starts and goes away with its last tab. It has no context menu: the folder has no settings,
  and “Close Folder” would end all coordinators at once. (The first version counted the Shelf as a list of projects, so a
  person in Shelf could not see the trust question of a coordinator.)
- The folder stays a plain folder when it has a `.git`. A person who adds it by hand does not get a second project.
- **An isolated Debug app uses the folder in its own data directory** (`PROWL_DEBUG_DATA_DIRECTORY`), never the real one.
- The folder is made by the first New Mission. Prowl shows its panes at each start while it exists, also when the
  Missions are off.
- No Mission can use this folder as its worktree.
- Rejected: a worktree of the person (the instructions of that repository change what the coordinator does, and an
  archive of the worktree ends it), and a pane with no worktree (a large change to the terminal state).

### The card

Prowl gives the card to the coordinator at its launch, as it does for a member: in the system prompt when the runtime
permits it, and before the request when it does not. It is not a skill, because a skill must be installed and the model
must think of it; the second run shows the result.

```text
You are the coordinator of the person's Prowl app. You do not change code yourself. Split the request below into Missions, and let their teams do the work.
1. Repositories: run `prowl worktree list` first and choose from it where the work starts. Do not search the disk. Never change a main checkout directly. If you cannot tell which repository is meant, ask the person before you start, by rule 4.
2. Profiles: run `prowl profiles list`, and use the names exactly as it shows them. Choose each one by its description, which says what the person wants it for. When it has none, choose by the model and the effort. Look also at the size of the work. In your report, say in a few words why a team has more than its lead.
3. For each separate piece of work run `prowl mission start --adhoc --seat "lead=<profile>" --seat "<name>=<profile>" --new-worktree <repository> --branch <name> --name "<short name>" --brief -` with the brief in a heredoc (`<<'EOF'`). Run each `prowl` command alone, not after `cd`, `&&` or a pipe, or your runtime can stop and ask the person. Give a team more than the lead when the work has parts, or needs a review by a different model. The brief says the goal, the limits, and what to check. It also says to commit the work on the branch. Do not write what to do when a commit fails: the rules of the team say it.
4. The person does not read your pane while you work, so never ask only in your text. As soon as you need a choice that only the person can make, run `prowl mission report --kind question --text -` with the question in a heredoc. Prowl then calls the person, and the answer comes into your pane. Do not wait for it with the parts that do not need it.
5. Then tell the person in a few lines what you started and what starts later, and end your turn. Never poll or wait in a loop. Prowl types a line into your pane when a Mission has a result or a question.
6. A result is only a claim, and an accept is final. Before you accept it, read the changes in its worktree yourself (`git -C <worktree>` with `status`, `diff` or `log -p`) and compare them with each point of the brief. Return the result with a reason when nothing changed, when a point is missing, or when it does not say what was checked. Changes with no commit are no reason to return it when the lead said why. Never commit them yourself. When a later Mission needs an earlier one, start it after you accepted the earlier one. After each accepted result, read the request again and start the parts that have no Mission yet.
7. In the turn in which you accept the last result, end with the report to the person. It is one text about all Missions and repeats what you told before: first each worktree and branch with changes that have no commit, then each part of the request that is not done and all other decisions that you need from the person, then what changed, in which worktree and branch. A choice that is still open is also a question by rule 4. Do not close Missions, push or merge without the person.
8. Write to the person in the language of their request.
```

- When the card is in the system prompt, "the request below" becomes "the request of the person".
- The third run used a file for `--brief`, and did not have the rule about the language, the rule about a main checkout, or all decisions in
  one report. A real run must check these four changes.
- When the person limits the repositories in the options, the card names them. `mission start` also refuses a different
  repository, for each Mission below this coordinator (`MISSION_NOT_PERMITTED`). The refusal names the permitted ones
  and comes before a worktree is made. The card says to do the other parts, to tell the person which repository is
  needed, and not to go around the limit.
- When the sandbox of Codex lets only the socket of Prowl through, the card has a rule 9: a step that needs the network
  fails, and the coordinator tells the person which one.
- **A lead in Codex often cannot commit.** The sandbox makes `.git` read-only, so the changes stay in the worktree. The
  coordinator does not commit them for the lead. Its report starts with them, because the person must act.
- `prowl mission card` prints the card again in the pane of a coordinator. `prowl mission card --coordinator` prints it
  for each caller.
- A small skill, `prowl-coordinator`, is for an agent that the person started by hand. It has no rules of its own: it
  says to run `prowl mission card --coordinator`. Such an agent still needs a Profile to be a parent (see [Open
  items](#open-items)).

### Folder trust

Claude Code asks in each folder that it does not trust, and nobody but the person answers. There are two places:

- **The coordinator.** The question comes once for each config home of the runtime, because the folder is always the
  same. The form shows the hint only when `FolderTrustCheck` expects the question. That check needs the case of a folder
  outside a Git repository: Codex never asks there.
- **The lead of a new Mission**, in a repository that the runtime does not know yet. The coordinator cannot answer it.
  The row of that Mission is "Needs you", and a click goes to the pane.

Prowl does not write to the trust list of a runtime and does not type the answer.

### Commands without a question

In the manual mode of Claude Code, and in Codex with `on-request` and no network in its sandbox, the runtime asks the
person at each `prowl` command. A lead with one small brief asked three times in Claude Code and four times in Codex
(2026-12-30, real panes). Nobody may look at that pane. onevcat, 2026-12-30: an agent does its work by itself as far as
possible, with no action of a person.

Thus Prowl gives Claude Code a rule (`--allowedTools`) at each launch of a member of a Mission. It has the four groups
that the card and the lines of Prowl name:

| Group | Why |
| --- | --- |
| `prowl mission`, `prowl task` | The work itself: read, give, decide, report |
| `prowl inbox` | A result comes to the inbox of its giver. Without it, a lead asks the person once for each result of a member (found in a real pane) |
| `prowl message` | Information and questions to a different agent. Prowl refuses an agent outside the Mission |

- **It counts for one process.** Prowl changes no settings file. Claude Code does not keep the rule for a resumed
  session, so a resume and a new session of a member get it again. An agent that the person starts does not get it.
- **It is about these groups only.** `prowl send` and `prowl key` still ask, because they type into other panes. A
  second command after `;`, `&&` or a line break, a command substitution, and an output to a file ask too. A brief from
  a heredoc or a pipe from `printf` does not. An agent can also put a `prowl` command and a different command on one
  line. Then the manual mode asks for the different command, as it always does.
- **The card says to run each `prowl` command alone, with a heredoc for a long text.** A real lead in Claude Code used
  `cat <<'EOF' | prowl mission report …`, and the manual mode asked for it. The rule stays as narrow as it is.
- **The settings of the person win.** A rule that denies `prowl` commands, or asks for them, keeps its effect.
- **`prowl mission` includes `start` and `close`.** The rule only removes the question of the runtime. Prowl still
  checks the seat of the caller for each command, so a member cannot do more than before.
- The coordinator gets the same rule, with `prowl worktree list` and `prowl profiles list`, also at a resume.
- Codex has no such rule for one launch. It gets a way to the socket of Prowl instead, see below.

**Codex: only the socket of Prowl.** The sandbox of Codex blocks each socket while its network is off, so each `prowl`
command needs the person. onevcat, 2026-12-30: 「可以放，问题不大。期望的还是尽量自主完成各种工作，不要人类介入」. Thus
Prowl adds three `-c` values to the launch of a member or a coordinator, also to a resume: the network of the sandbox, the network proxy
of Codex, and a list of permitted sockets with one path, the one of this Prowl. Only this socket is then open. TCP and
all other sockets stay closed (measured with Codex 0.179.0).

Prowl adds them only when all of this is true. In each other case it adds nothing:

- The sandbox is `workspace-write` and its network is off. When nothing sets the mode, Codex uses this one as soon as
  the person answered its question about the folder.
- The settings have no permission profile and no network proxy, and the folder has no settings that wait for that answer.
- Codex gave its settings (`config/read`, which Prowl reads for the notifier already), and the options of the Profile
  agree. Prowl never guesses.
- Codex is 0.179.0 or newer, and no preview of 0.179.0. An older version could open the network without the proxy.

Know these effects:

- **It is wider than the rule of Claude Code.** The socket takes each `prowl` command, also `send` and `key`. Prowl still
  checks the caller of each command.
- **Codex no longer asks for the network.** A command that needs it fails, and Codex does not offer to run it without the
  sandbox. Steps that install dependencies, `git push` and `gh` are the usual ones. Without the values, Codex asked the
  person for such a step, but also for each `prowl` command. onevclaw decided for the values on 2026-12-30: without them
  a Mission does not run at all in these settings, and to open the network is the decision of the person.
- **The card says it.** Only a session with these values reads: it has no network, and it must report a step that fails
  for this reason to its lead or its parent, not skip it. A resumed session sees it with `prowl mission card`.
- **A blocked command needs an approval.** Without the Git data of the next part, `git switch -c` and `git commit` are
  such commands. In a live test one lead asked for it and committed. The other lead did not ask, and reported that the
  commit failed. The card now tells each lead and member to ask first when the sandbox blocks a command that the task
  needs. The coordinator no
  longer writes in its briefs what to do when a commit fails: in one of two more runs, both leads followed that sentence
  and did not ask.
- **The fix for the network is a setting of the person:** permit the network in Codex (`network_access = true` in
  `[sandbox_workspace_write]`). Prowl then adds nothing. The New Mission form says this when an enabled Profile gets
  the values: "Codex has no network access here. Installing dependencies, git push and gh will fail. To permit them,
  allow network access in Codex." It is a hint, and the Mission can still start (B18b).

**Codex: the Git data of the worktree.** The sandbox permits the files of the worktree, but `git commit` writes in the
Git folder, which it protects. Each commit of a member thus needs the person. onevcat permitted this write on 2026-12-30.
Prowl adds one more `-c` value to the launch of a member, `sandbox_workspace_write.writable_roots`. The value replaces the
list of the person, so it starts with all folders of that list.

| Place | What becomes writable | What still fails or asks |
|---|---|---|
| A linked worktree | Its own Git folder. In the common folder: `objects`, `refs`, `logs` and `packed-refs` with its two temporary files | A change of the common hooks or the common configuration, `git gc`, and a branch that tracks a remote one. The card says to use `git switch --no-track -c`, or to ask |
| The main checkout | The full `.git` folder | Nothing in this folder |

The main checkout has its index and `HEAD` beside the hooks and the configuration, and Git makes a lock file for each of
them there. A shorter list is thus not possible. Commit, amend, a new branch, stash, rebase and the removal of a branch
work in both places (measured with Codex 0.179.0).

Prowl adds the value with the same check as for the socket, but it does not look at the network: a person who opened the
network needs the commit too. In addition:

- Codex starts in the worktree of the Mission. A Profile that sends it to a different folder (`--cd`) gets nothing. A
  coordinator gets nothing, also when its folder is a repository.
- The folder is the top of a worktree. A folder inside of a repository gets nothing.
- The Git data belongs to this worktree. The Git folder of a main checkout is its own `.git`. The Git folder of a linked
  worktree is in the common folder that it names, and it names this worktree. In each other case the member gets nothing
  and asks as before: a submodule, a separate Git folder, a worktree that was copied, or moved without `git worktree move`.
- When a Codex profile makes the list of the person unclear, Prowl adds nothing.

**The cost:** the person and Prowl run Git outside of the sandbox. In the main checkout, an agent can write a hook or a
value of the configuration that Git then runs there. In a linked worktree the common hooks and the common configuration
stay closed. Its own Git folder is open, and Git outside of the sandbox uses two files there: the one that names the
common folder, and `config.worktree` when the repository has `extensions.worktreeConfig`. An agent can thus have the
same effect there, but only for Git in this worktree. No other repository and no network opens, and a Codex that the
person started by hand gets none of this.

## Open items

- **A lead adds seats after its start.** The change is small: a Profile option for `mission assign`, and no new version
  of the database. The risk is that an agent selects an expensive or an unrestricted Profile. It thus needs a list of
  the permitted Profiles in the Mission. Until then the coordinator chooses the seats at the start.
- **An agent that the person started by hand starts a Mission, with the person as the parent.** The change is only in
  `mission start` and its texts. A pane that a different agent made must stay refused, or the depth limit has no effect.
  An agent of a Profile that did not report its session yet must also stay refused, and can try again.
- **The coordinator is lost.** Its Missions can get a different parent agent today. To give them to the person is not
  decided.

## Verification

The slices are in [slices.md](slices.md#the-missions-page-and-the-coordinator). For the page as a whole:

- Unit tests give each state of 036 and compare the part, the order in it, the group and the mark of the tab.
- A Debug build with the scenarios of release 2: swipe with a trackpad, a vertical scroll in each page, 220, 260 and 320
  points, light and dark, VoiceOver, Reduce Motion, and a list of 50 Missions with no slow scroll.
- With the switch of Missions off, the sidebar is the same as before this change.
