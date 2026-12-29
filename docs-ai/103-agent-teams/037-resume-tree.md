# 103.037 — B12: Resume a tree after a restart

The plan has the rules ([000](000-plan.md#mission-lifecycle)), and the [contract](../013-prowl-cli/contracts/mission.md)
has the wire format. This record has the decisions of the implementation, also for the buttons of the app.

## Who resumes what

`prowl mission resume <id>` is for the person and for an agent above the Mission. The person can name each Mission. An
agent can name a Mission that it started, or one below that. A member that started none of them cannot use it.

- **From the top.** When the parent agent of the named Mission is gone, the command goes up, until the parent of a
  Mission is live or is the person. It then resumes all Missions below that point. A coordinator at the top starts
  first, with `agents resume`.
- **An agent that the person started again by hand is not the parent.** It has a different agent ID, also when it has
  the same Profile and reads the old conversation. Prowl refuses it here, as in `assign` and `close`.

## Which members come back

- A quit saves the members that ran, in the JSON of the Mission (`membersAtQuit`). A member leaves the list when it gets
  a pane or is dismissed. A member that did not come back before the next quit stays in the list.
- The lead of a Mission that is not completed always comes back. The other members come back when they are in the list,
  or when they started a child Mission that is not completed: its reports go to them.
- A completed Mission stays completed. Only a member that started such a child Mission comes back.
- A member whose pane closed before the quit stays gone, and the lead can start it.

## What starts

1. Prowl looks at the worktree of each Mission. When it is missing or is a different one, that Mission and the
   Missions below it do not start, and the result says so.
2. **All places or none.** One transaction reserves the places of the whole tree. When they do not fit, nothing starts.
3. The coordinator starts. When it cannot continue its session, the Missions below it start all the same: their
   results wait.
4. Each Mission starts from the top down with `resumeTeam` of [035](035-close-and-reopen.md): the lead first, then its
   other members together. When the lead does not start, its Mission stays `interrupted`, and the Missions below it do
   not start. A different failure is only that of its member.
5. **The store is read again at each step**, because a person can close a pane or a Mission while the command waits.
   Before the Missions below start, their Mission must be open and its lead must have a pane. Otherwise their places go
   back. At the end, a member whose pane closed is `failed` and not `resumed`. A late write about a failure or a new
   session does nothing after a close of the Mission, or when the member has a later start.
6. **A close ends the command for that Mission, also when a reopen follows.** The command compares the event of the last
   close with the one before the start. Its result then has no members of that Mission: what the command knows about them
   is from before the close.

**The Mission that the caller named needs its lead.** When that lead has no pane at the end, or the Mission is closed,
the command fails, and the error has the whole result. A failure in a different Mission of the tree is only in the
result. When the pane of a lead opened and closed again during the command, its Mission is `interrupted` again, as after
a reopen, and the log has `mission.resume_failed`. The summary then says that the lead left again, and not that Prowl
quit.

**A lead with a pane has started, also when Prowl did not confirm its session.** The usual cause is a prompt at the
start, for example about an update. The members and the Missions below start all the same: they have their own tasks, the
person answers the prompt in the pane, and the lead then reads what happened. To hold them would need one more command
for each level of the tree. When the command waits longer than five seconds, it says so on the standard error.

**A lead that starts by a different command holds its tree.** `mission assign lead --resume` can wait before its launch,
and that launch can fail. The lead then has a place and no pane, so nothing else starts in its Mission or below it, also
when the command names a Mission below. The command fails and says to try again, also when that lead is ready before the
end.

**Only one `mission resume` runs for a tree.** A second one that needs a Mission of the first one fails at once and
changes nothing. Without this rule its exit code depended on the moment: it failed while the lead had no pane, and was
successful a second later.

A repeated command is safe. Prowl skips a live member, and joins a pane that still waits for its session. The result
has one line for each member: resumed, new session, live, waiting, gone or failed, and why. A member that a different
command started meanwhile is live.

## A session that cannot continue

Prowl decides this before the launch, from the record of the agent: the runtime has no resume form, or Prowl never
knew the session. When it cannot read the record, the command fails before it reserves a place: a failed read must not
replace a session that can continue.

- **With open work, the member gets a new session** and its card, tasks and items. Open work is also a question to
  answer and a submission to decide. The agents that gave the work get one item of the kind `member_new_session`, which
  names the member and its tasks. It wakes them, because the new session does not know what the last one learned.
- **With no open work, the member stays gone.** The lead can start it when it has work.
- A resume that fails or gets no answer never becomes a new session. The pane can wait at a prompt, and a second
  session would do the same work two times.

## What each member reads

- The recovery line of the session has its messages, its tasks and its digest, as after `mission assign --resume`. A
  submission that the lead read before the quit and did not decide is in the digest.
- For a member, the line says that the tasks were interrupted, that a part of the work can be there, and to continue.
- **The digest has no interrupted task whose holder has a place or a pane.** The lead starts first. Without this rule
  its digest would tell it to resume members that the tree starts a moment later. When such a member then does not
  start, the giver gets the `member_gone` item.
- **The digest names such a task and says not to give the work again**, when the giver gets a line for another reason.
  `mission status` says the same next to the task, and has `resuming` in the JSON. Both end when the member fails to
  start: the task is only `interrupted` then, and the giver gets the `member_gone` item. A run with real agents showed
  why: the lead woke up two seconds before its member, saw the task as interrupted, and gave the same work a second
  time.
- For the brief of a child Mission, the digest names `prowl mission resume`, because that brings back the whole team.

## A parent that is gone

The results of a Mission wait in the inbox of its parent agent. `mission status` and the result of the resume say so
when that agent is not there, and name the command that brings it back. The person can also decide on the result.

## The buttons of the app

The open row of a Mission in the sidebar has the buttons, and the Needs You list has the same ones
([032](032-reports-and-needs-you.md)). A button runs the command of the CLI as the person, so its rules are the same.

| Why the Mission stands still | Buttons |
| --- | --- |
| Prowl quit | Resume Mission |
| Prowl quit, and the lead was gone before that, or a resume did not bring it back | Resume Mission, New Session |
| The lead is gone, or a reopen did not start it | Resume Lead, New Session |

- **Resume Mission** is `mission resume`. **Resume Lead** and **New Session** are `mission assign lead` with `--resume`
  and `--new`, without a brief.
- **The buttons depend on the lead and not on the reason of the summary.** A result that waits for a decision comes first
  in the summary. But without the lead nobody can return it, so the row still has the buttons.
- While the lead starts, the row has no button, and a second click does nothing. When the lead does not come back, the
  row shows the cause. The cause goes with the next click, or when the Mission has its lead again.
- **A button does not end a pause.** Resume Mission starts the sessions of a paused Mission, and its row still says
  that it is paused. A new session waits for the end of the pause, as in the CLI.

## A new parent

When the parent is gone, the person can make a different agent the parent. This is an action of the app and not a
command, because an agent must not take a Mission.

- **Nothing moves before the click.** "Choose a New Parent…" in the open row shows a sheet with the agents that can be
  the parent now, and with all that moves: the Mission, the names of the open Missions below it, its brief, the result
  and the number of the questions. When this is different at the click, nothing moves, and the sheet shows the new
  state.
- **One Mission moves at a time.** A former parent can have more of them, and they can need different agents.
- **One transaction moves all that waits for the parent**: the brief with its undecided result, the open questions, and
  the unread items about the Mission. When one write fails, nothing changes. The log and the old answers stay.
- **The new parent is live, has a session, and is not in the tree of the Mission.** The whole tree stays inside the
  depth limit. A coordinator is a level too. A closed Mission does not count here: its reopen checks the depth
  ([035](035-close-and-reopen.md)).
- **A brief that waits for the start of the lead is for the parent at that time.** When the Mission gets a new parent
  before Prowl gives the brief, the command fails, also for the person, and no task has the former parent as its giver.
  With `--new` the lead does not start. With `--resume` it runs, without the brief.
- **A parent that is back keeps its Mission.** Prowl checks this again at the write, and refuses while a resume of the
  Mission runs. The list that the person looked at can be old.
- **The new parent gets one item, `mission_adopted`.** It names the brief, the result and the questions. The items that
  moved are not typed again. While the Mission or the new parent is paused, the item waits.
- **The brief is open work of the Mission of the new parent.** A member that gives a brief to a child Mission has the
  same rule: its own Mission cannot report a result before the brief has a decision. The item says so and names that
  Mission. A new parent that is in no Mission does not get this line.
- **The former parent gets one item, `mission_reassigned`.** It reads the item when it is back, and not from the first
  command that fails. Nobody else gets a line, and Needs You has no entry. A pause of the Mission does not hold the
  item, because the change already took effect. The item needs no action, so it is not open work. When the parent
  changes again before an agent read its notice, that notice is historical: a parent that got the Mission back does not
  read that it lost it.
- **The former parent has no authority over the Mission after that.** Each command that needs it says that the person
  gave the Mission to a different agent, and in which pane that agent is. This includes a late reply to a closed
  question, which Prowl otherwise sends to the lead as a message.
- **Gates do not move.** The giver of the task of a member is the lead, so only the lead or the person cancels or
  retries its gate.
- **The next automatic pause of the Mission is news for the new parent** ([038](038-mission-pause.md)), and not for the
  former one.
- The action can be done again. The former parent can get the Mission back in the same way when it is live and the
  current parent is gone.

The Mission keeps the IDs of its former parents in its body. This needs no new version of the database.

## For the next slices

- **C3a, the recovery of gates.** The launch deletes the panes of the last process. Before that, the store keeps the
  panes of workflow roles with their run and the member that started it (`interruptedWorkflowPanes`). C3a must read the
  files of a run before the history cleanup can remove them, and before a resumed member gets its line. `mission resume`
  is the point that waits for it.
- **B4a, the pause.** A resume starts sessions. It does not end a pause of the person.
