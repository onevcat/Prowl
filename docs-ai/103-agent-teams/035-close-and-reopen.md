# 103.035 — B3a: Close and reopen a Mission

The plan has the rules ([000](000-plan.md#mission-lifecycle)), and the [contract](../013-prowl-cli/contracts/mission.md)
has the wire format. This record has the decisions of the implementation. Reopen comes with the next pull request.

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
- **A short wait.** The lead often works for some seconds after its report. When only the turns of agents are open, the
  close waits for their end, and at most 10 seconds.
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
([030](030-b13a-worktree-guard.md)).

- The dialog lists the Missions, each terminal that a member made with its title, the protected panes with their members
  and reasons, and the number of tasks, questions and runs that end. The terminals are there also when nothing protects
  them: a build that reports no progress shows only in this list.
- The person confirms what the dialog shows. When a Mission, a pane or a piece of open work is new at that moment,
  nothing closes: the dialog shows the current list and says why. A task that moved, and a pane of the list where a
  command or an agent now runs, are new too. Work that ended in the meantime needs no new confirmation, because the
  close then ends less than the person agreed to.
- After a restart, a pane that Prowl restored is an ordinary shell. It is not a pane of the Mission, so it stays,
  and the dialog says so.

## Verification

- `MissionCloseTests`: the list of open work, the wait, the close of a tree with its work, a launch in progress, and
  what needs a new confirmation.
- The scenario `close-reopen` runs in the Swift harness, which restarts after each step, and in real panes with stub
  agents. It archives the worktree after the close, so the guard of B13a holds nothing.
- The runs of `merged-while-working` pass with no change.
