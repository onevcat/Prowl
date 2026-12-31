# 103.035 — B3a: Close and reopen a Mission

The plan has the rules ([000](000-plan.md#mission-lifecycle)), and the [contract](../013-prowl-cli/contracts/mission.md)
has the wire format. This record has the decisions of the implementation.

## Close

`prowl mission close <id>` is for the parent agent and the person. The lead does not close its own Mission.

A plain close changes nothing while one of these is open, and `MISSION_OPEN_WORK` lists all of them: a task with no
decision, a question, a child Mission, a workflow run, and a pane that the close confirmation protects.

- The last check and the close are one step on the main actor. No task can start between them.
- The list of [032](032-reports-and-needs-you.md) answers a different question: can the lead report? It does not have
  the brief or a question to the parent, and it has the unread items. A close has the first two and ignores the
  unread items.
- A result that nobody looked at does not protect a pane, as with `worktree archive`. If it did, almost no Mission
  could close directly after its result.
- **A short wait.** The lead often works for some seconds after its report, and the person often typed the decision into
  its pane ([042](042-decision-through-lead.md)). When only turns of agents and recent input protect the panes, the close
  waits for their end, and at most 10 seconds. When the person still types then, it is refused.
- **A shell pane that a member made closes with the Mission.** If it stayed, it would keep the limits of a member that
  is gone. When the close confirmation protects it, it is a `pane` item that names the member.
- The protection is that of `prowl close`, with its gap: a plain command that reports no progress, for example a build,
  does not protect its pane ([005](005-worktree-archive.md)). The better rule belongs to all closes, not only to this
  one.
- A Mission that starts cannot close. Its start ends in a short time.
- The message tells an agent what it can do itself. The last sentence says that the person can close the Mission with
  its open work in the app.

## Close with open work

Only the person does this, in the app. No command does it.

1. One transaction marks the Mission and all its child Missions as closed, the children first. In the same transaction,
   the tasks with no decision are cancelled, the questions are withdrawn, and all places end.
2. The workflow runs of the Missions are cancelled.
3. The panes close, with no undo. A pane of the Missions that Undo Close still keeps is discarded too.

After step 1, `reserve` and `bind` refuse, so a launch that was in progress cannot open a pane later. A launch also
checks its place directly before the pane opens (`requirePlace`), because the agent starts with the pane. No step
suspends.
A quit between two steps leaves closed Missions with panes that the quit closes.

- A question goes away when a member asked it, or when it is about a task of the Mission. The second rule finds the
  question of a coordinator to the person about one more return of the brief.
- When the person closes the Mission of an agent, the agent gets one item of the kind `mission_closed`, also after a
  plain close. An agent that closes in the same step gets nothing.

## The dialog

The context menu of a worktree has **Close Missions…** while the worktree has an open Mission and the switch for
Missions is on. It opens the dialog that an archive or a delete of the worktree also opens
([030](030-b13a-worktree-guard.md)). Its title asks about the close, and only the other two talk about the archive or
the delete: a new request, or the next step of the same button ([050](050-old-results.md)).

- The dialog lists the Missions, each pane that closes with the reasons that protect it, and the number of tasks,
  questions and runs that end. A pane has the name of its member or its workflow role, or the title of the terminal that
  a member made. Panes that nothing protects are there too: a build that reports no progress shows only in this list.
- The person confirms what the dialog shows. When a Mission, a pane or a piece of open work is new at that moment,
  nothing closes: the dialog shows the current list and says why. A task that moved, and a pane of the list where a
  command or an agent now runs, are new too. Work that ended in the meantime needs no new confirmation, because the
  close then ends less than the person agreed to.
- After a restart, a pane that Prowl restored is an ordinary shell. It is not a pane of the Mission, so it stays,
  and the dialog says so.

## Reopen

`prowl mission reopen <id>` is for the parent agent and the person. In the app the person uses
[Recently Closed](045-missions-sidebar-and-coordinator.md#recently-closed).

- **Who comes back.** The close saves the members that had a pane at that moment in the JSON of the Mission
  (`membersAtClose`). They come back, and the lead always. The others stay gone or dismissed, also a member whose start
  the close stopped, and the lead can start them with `mission assign`.
- **All places or none.** One transaction opens the Mission and reserves the places. When a member does not fit, the
  Mission stays closed. The start needs no read of the store after that, so each place has an owner that gives it back.
- **The depth limit counts again.** The open Mission above this one can get a new parent while this one is closed, and
  then be lower in the tree ([037](037-resume-tree.md)). When the reopen would make one level too many, it is refused and
  names the parent Mission. Only a Mission whose parent is gone can move, so with a live parent this one stays closed.
- **A lead that never started** has no session. The person can close a Mission while its lead starts, and such a Mission
  stays closed.
- **The lead is first.** The others start together when the lead has its pane, because nobody else gives them work.
  After that, a failure is only that of its member, and the result gives the command for a new try.
- **A lead that does not start leaves the Mission `interrupted`**, with no other member. A return to `closed` would be a
  dead end for a lead whose session cannot continue: a new session needs an open Mission.
- **The state is `interrupted` until the lead has its pane.** A quit in the middle leaves a Mission that the resume of
  the tree (B12) can continue. When the pane of the lead opens and closes again before the command ends, the Mission is
  `interrupted` again, the log has `mission.reopen_failed`, and the command fails. If the lead closed before its session
  continued, no other member starts. If it closed later, the others can run already: they stay, and the error names
  them.
- **An old command changes nothing.** The person can close the Mission while the members start, open it again, or give
  the lead a new session. Then the lead has a different launch, and the first command only fails.
- **The old work does not come back.** The close cancelled the tasks. It also ends the items that a member did not
  read, because they are about that work. So a session that continues gets no line, and waits for the new brief. The
  log has `inbox.closed` for such an item, because `inbox.read` means that the member got the text.
- **No second session.** After a close, the person can resume an agent with `agents resume`. While it runs or waits for
  its agent, the reopen is refused and names the member. This is true for all members, also for one that stays gone: the
  lead could give it a second session later.
- `MissionTeamCommands.resumeTeam` starts the members of one Mission in places that are reserved. B12 uses it for each
  Mission of a tree.
- When the person reopens the Mission of an agent, that agent gets no item. The lead has no work, so nothing waits for
  the agent.

## Verification

- `MissionCloseTests`: the list of open work, the wait, the close of a tree with its work, a launch in progress, and
  what needs a new confirmation.
- `MissionReopenTests`: who comes back, each refusal, and a start that fails for the lead or for a member.
- The scenario `close-reopen` runs in the Swift harness, which restarts after each step, and in real panes with stub
  agents. The CI of a pull request runs it once, and the daily pack also quits after each step. The scenario closes
  the team, reopens it and gives a new brief. It archives the worktree after the last close, so the guard of B13a holds
  nothing. In real panes, the person also reopens the Mission after a quit.
- The runs of `merged-while-working` pass with no change.
