# B5 — The Mission summary

A Mission has one state and one line that says why. Each surface shows this summary and computes no other.
Part 1 is the summary and `prowl mission status`. Part 2 is the rows of the sidebar.

## Shape

- `MissionFacts` is a Mission at one moment, from the store and from the live panes. `MissionSummary(facts)` is a pure
  function, so a unit test can give each state.
- The reason is an enum with its values, and `text` makes the line. The app and the CLI use the same line. A person that
  read no documentation must understand it, so it names who must act, and what is missing.
- `mission status` adds the summary, and the open items of the person. It has no text of a question, and it does not
  read the file: a question is for its receiver, and any caller can run this command. The line names the party that
  asks. The ID of the question is only in the list of the open items: a person has no use for it. The sidebar is for
  the person, so its tooltip adds the first line.

## The states

The first one that applies wins.

| State | When |
| --- | --- |
| `needs_you` | An item for the person is open, or a member or the agent of a workflow role shows a prompt in its pane |
| `completed` | The parent accepted the result |
| `problem` | The person paused the Mission or all Missions; the Mission is interrupted; the lead is gone and there is no result; a member is gone with an open task or an open question to it; Prowl opened a pane for a member or a workflow role and sees no agent there; a task was interrupted |
| `running` | A member works, starts, or has a background job |
| `waiting` | All other cases: nobody works, and the work is not finished |

A closed Mission has no summary. A [pause](038-mission-pause.md) does not change the lifecycle.
If the person has a decision to make, `needs_you` stays first. A completed Mission keeps its result.
Otherwise the pause takes priority over an interruption. Its reason names the controls and includes
the number of reports that cannot reach the parent yet. The gate of a member comes with C3a.

- **`waiting` names the cause that stops the others.** In this order: a paused child Mission; messages that cannot go into the pane of a member
  (usually because of a forgotten draft); a question or a decision at the return limit; a result without a decision,
  also the one of a child Mission; a member that did not read a message; a member that stopped before its result; a
  child Mission; the lead that stopped before its result; a lead with no task. When the agent that gives this lead its
  tasks has no session, the line says so and asks the person.
- **A question waits at the last party of its chain.** A question can go up from a child Mission to the person. Each
  Mission on the way names the party that must answer now. The Mission of a member that got a question from a child
  Mission has this question too, so it is a problem there when that member is gone.
- **The line asks for an accept only when Prowl allows it.** A result that the lead sent with force can have open work.
  Then the line says that the party cannot accept it yet, and gives the first open work of the
  [check of the accept](032-reports-and-needs-you.md). For a child Mission it says only that the Mission has open work:
  the summary of that Mission names it. A failed result can only be returned or cancelled.
- **A task at the return limit is not a problem.** The slice said so before B2 made it a question to the party above.
  When the person has the question, it is `needs_you`. When an agent has it, the Mission is `waiting` for the decision
  of that agent: somebody has the work, so a problem would call the person for nothing.
- A result with a lead that is gone is no problem: its parent can still decide. The row still has the
  [buttons](037-resume-tree.md#the-buttons-of-the-app) that bring the lead back.
- The count "2 of 5 tasks accepted" has the tasks of the current brief, without the cancelled ones, and the tasks of an
  earlier brief that are not finished.
- A member starts until Prowl sees the agent in its pane, and an agent with a task until its first turn. `mission start`
  answers before that, and a lead that did not begin is not a lead that stopped. A start has at most 60 seconds, counted
  from the launch of the pane. Then an agent that rests has stopped, and an agent that Prowl did not see is a problem,
  because a command that fails leaves a shell and no other sign. An agent that comes late ends the problem. The same
  applies to the role of a workflow.
- A member that waits for the agent of its workflow has a background job, although its own turn ended. An agent that
  Prowl did not see yet counts only while the run is open: a short role can end before that.
- An interrupted Mission says why: Prowl quit, or a [reopen](035-close-and-reopen.md) did not bring the lead back. The
  last of these two events in the log decides. While a reopen or a [resume](037-resume-tree.md) starts the lead, the
  Mission is `running`. An interrupted task is no problem while its member starts again, because it continues the task.
- A coordinator has no summary, because it is not a Mission.

## Seen

- `seen` is about the end of a completed Mission. It is most useful when the person was away, so it must stay after a
  quit. It is in the JSON body of the Mission, so the database keeps its version.
- An accept by the person in the app sets it. An accept by an agent clears it, also when an earlier end was seen.
- The person also sets it when they open the row of the Mission, or look at the pane of its lead: the pane has the
  focus and is in view: its window is the key window, and on the canvas the pane is in the visible part.
  Prowl asks this each second, but only while the end of a Mission is unseen. `mission status` never sets it.
- **A command is no act of the person.** `prowl focus` and `prowl open` can show the pane while nobody is there. After
  them, a look counts again only when the person presses a key, clicks or scrolls in Prowl, or comes back to it from
  another app.

- `interrupted` is for a lead that the quit stopped. When the lead was gone before the quit, the line says that.
- A result with open work does not hide the other items of the person: an item that can end now comes first.

## The sidebar

**Planned change, 2026-12-30:** [045](045-missions-sidebar-and-coordinator.md) moves the Missions to their own page and
removes the rows below the worktrees. It also gives a coordinator a state for its row. Until B15 merges, this
section is correct.

- **One row for each open Mission, under the row of its worktree.** A folder and a workspace show it under their own row.
  It has the name and the icons of the team, and it is closed at first. A click opens the rows of the members and of the
  workflow roles; a click on one of these shows its pane.
- **A label only when the person must look:** "Needs you", "Problem", or "Completed" until the person saw the end. The
  mark has its own shape for each. The reason is one line below the name, all of it is in the open row, and the tooltip
  has it for each state.
- **The tooltip of a question also has its first line.** An agent wrote this text, so line breaks and control
  characters go away, and the line has 120 characters at most.
- **An agent outside of Missions has a row too.** An agent of a Mission has no second row, also when its pane is in a
  different worktree.
- **The mark of the worktree shows "needs you" or "problem" before the work of its other agents.** A prompt in a pane
  comes first, as before. A folder and a workspace have the same mark in their own row.
- **The rows are no worktrees.** The order of worktrees and their hotkeys do not know them.
- **Settings → General → Missions → "Show Missions and agents in the sidebar"** hides the rows and the marks. While the switch of
  Missions is off, the sidebar has no row and no mark, and this setting is not there.

`MissionList` reads the Missions after each commit of the store, after each change of an agent, and when a start has had
its 60 seconds, because nothing else reports that no agent came. It sends only a changed list.

## Tests

Each `mission` scenario has the expected summary after its last step, when each member ended its turn.
`CoordinationMachineTests` compares it in one process, and `scripts/acceptance/run.py` in real panes with
`mission status`. After each quit, the summary must be `needs_you`, `completed` or `problem`.
