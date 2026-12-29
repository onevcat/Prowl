# B4a — Pause, wake breaker and blocked panes

A pause stops automatic work. It does not cancel a task, end a turn, dismiss a member or release a
worktree. Only the person can end a pause. See [Mission lifecycle](000-plan.md#mission-lifecycle).

## Part 1 — Pause and continue

The Active Agents menu and the Command Palette offer **Pause All Missions** and a control for one
Mission. When Missions are off, neither surface shows these controls. A command from an agent cannot
turn delivery back on.

The store keeps two independent facts: a switch for all Missions, and the reason for the pause of one
Mission (the person or the wake breaker). Either stops delivery. Turning the switch off does not clear
an individual pause. These facts survive a restart. They do not replace the lifecycle state: a running
Mission becomes interrupted on restart, and a resume of its sessions does not end its pause.

| Operation during a pause | Result |
| --- | --- |
| The person types, or a turn is in progress | Leave it alone. |
| `mission start` with the switch on | Refuse before creating a worktree. Say where the person can turn the switch off. Check again at registration. |
| A paused member starts a child Mission, or a Mission adds a member | Refuse the start. Do not allocate a place or issue the first task. |
| A member receives a task, a message, a notice or a report | Keep it in the queue. The sender need not repeat it. |
| The person or the parent closes the Mission | Apply the usual close rules. Never deliver a queued line to a closed pane. |
| The lead dismisses a member | Apply the usual rules for dismissal. Do not wake a replacement. |
| `mission assign --resume` for an existing member | Allow recovery of the session. Hold the digest and new task until the pause ends. |
| A gate starts or reaches the next step | Do not start it or send the next line. A step already in progress can finish. C3a connects the gate to this check. |

Pause automatic delivery in both directions. If a child is paused, its result or question must not
wake the parent. Do not hold lines from unpaused siblings behind it. The child summary shows the
number of reports on hold. The parent summary identifies a paused child it is waiting for, not an
idle member that failed to submit. A person can still read and decide results and questions in
Needs You. Do not send a system notification for these items during the pause. When the pause ends,
send one for each item that is still open and had none.

When a paused parent assigns or returns a brief, queue it for the child. A person who gives the
child a brief does not act as the parent for delivery. Only a pause on the child can hold that
brief. Neither rule changes who gets the result or stops unrelated work inside the child. Keep the
source of this assignment in the optional `sourceMissionID` of the existing task binding. A return
uses the caller of the return, not the caller who gave the first brief. Session recovery keeps this
source. The result still goes to the original giver.

Check both Missions before `--new` closes a live pane and again before starting the replacement.
For workflow roles, check after preparation as well as at reservation. If a pause now applies,
discard the prepared launch and release the place without opening a pane.

If the pause prevents a workflow role from starting, the run needs attention. After the pause ends,
choose Retry in the workflow. The pause does not schedule a retry.

A turn of the parent counts only for work it can act on. Do not nudge the parent for a paused
child's report, even if the pause started after delivery. Check again if the write had to wait for
the store. Conversely, a line on hold for one child does not stop the parent from getting a nudge
for another child. This also applies when one recovery digest contains work from both children.

The notification about a lead that is gone comes during a pause too. It cannot wake an agent, and the
end of the pause does not bring the lead back: the Mission would stand still with nobody aware of it.

For an agent, `member_gone` and `member_new_session` carry the Mission of the member, and
`mission_adopted` carries the Mission that has a new parent. They wait
until neither the source nor the recipient is paused. In contrast,
`mission_closed` and `mission_reassigned` report a decision that already took effect. Only a hold on the recipient can
delay them.
Closing a Mission does not end its pause. A closed Mission has no active reminder. If reopened, it
keeps its own pause and obeys the current global switch. Reopening can restore members but cannot
make them start work. Only the person can release the hold.

For a resume of a tree, check each Mission separately. A native resume has no startup text. If a
replacement session needs text, tell the member only that the Mission is paused and it must wait.
Do not include a task, message or digest. Restore the pending work through the normal queue after the
person ends the pause.

Use the existing event log for both controls. Read the changes once when opening the store. Publish
a change only after its write succeeds. This needs no schema migration. An older app can still read
the database but does not enforce a pause.

Check the pause again after asynchronous preparation and before a new launch or paste. A line already
inserted belongs to the existing submission. Do not paste it again. A pause must not make a pointer
obsolete. If the pause settings change while clearing a draft, queue the pointer and rebuild its
silent notices. Keep the receipt for the draft. Do not clear the input box a second time.
When the last hold ends, use the normal queue, including its checks for a draft, a prompt,
the current assignment and the identity of the recipient. Do not build a second list of deliveries.

`mission status`, the shared summary and the results of `mission resume` and `mission reopen`
identify each Mission that is still paused. They name the reason and tell the person how to continue.
Put the pause first and keep the description of the work, including members that are gone.
If a pane closes or the agent exits before it gets a queued task, interrupt the task with the other
work of the member. A resume can then move that assignment to the new pane. This does not change
what happens to a task outside a Mission or a paste with an unknown outcome.

A manual pause is a problem. A trip of the breaker needs the person. If both holds apply, show both.

## Part 2 — Automatic wakes and signals

An automatic wake is one submitted line that can start a turn, not each item in a batch. Record its
Mission, the obligations behind it, its time and whether the work changed. A poll, a held line, a
silent notice or a restart is not a wake. A task transition, a decision or a resolved question counts
as progress. Reading or exchanging messages does not. If Prowl submits the same pointers to unread
messages again after a turn, the new line counts as another wake. This stops a loop even when no one
sends a new message.

Pause one Mission after **20 consecutive automatic wakes without progress in 60 minutes**. Keep the
count across restarts. Only the person can end an automatic pause, in Active Agents or the Command
Palette. This resets the breaker. A separate pause of all Missions can still hold delivery. No CLI
command ends a pause. A session resume does not end one either. The threshold is not a setting.

**Scope of [#1378](https://github.com/onevcat/Prowl/pull/1378).** The Mission summary and
`mission status` explain the pause. The CLI reports `individual: automatic`. The menu and Command
Palette show **End Automatic Pause**. The parent sees whether the person or Prowl paused the child.
The person gets one Needs You item and one notification per trip, not per member or per retry
([032](032-reports-and-needs-you.md#notifications-of-the-person)). Ending the automatic pause clears
that item. Only the pause of all Missions delays its notification. All texts give the count and the time that the
wakes took, not the window of the breaker.

If an agent started the Mission, a trip also puts one `mission_paused` item in that agent's inbox.
The notice and pause commit together. The notice wakes the parent once, not the paused child. It
never counts toward a wake limit. If it shares a line with other work, only that work counts, once.
Otherwise a child could cause a chain of pauses all the way to the top of the tree. Like a
close notice, it comes from Prowl and respects the receiving Mission's own pause. Retire it on resume
of automatic delivery or close. A session resume alone does not retire it. Reopening does not send
another notice. The first line of the reopen receipt says if the automatic pause still applies.

`waiting_reports` counts reports to the parent agent. `waiting_inbox`, when nonzero, counts other
current queued items in member inboxes and notices about the child queued for its parent. It includes
silent items awaiting a line, not tasks, past prompts or items already delivered or read.

The Mission body keeps a bounded window of timestamps, agent IDs and obligation IDs, not message text.
The Needs You item reads the window to say who woke whom last, so a reopen of a paused Mission keeps it. A change
to a task or an answer marks the progress boundary in the same transaction. A line counts once after
Enter, even when it points to multiple inbox items. A recovery digest does not count. The window and
the pause event commit together. If the write fails, retry the write, not the line. Use the original
recipient and delivery time. A write from before the progress boundary cannot start the new count.
A closed Mission counts no wakes, even if an agent resumes outside it. Reopening the Mission starts
a new count but keeps an existing pause. Then the count starts when the pause ends. Both reopening and ending an automatic pause exclude delayed
writes from before that action. Resuming a session alone does not reset the count.

When a member returns, retire its outstanding absence notices in the transaction that binds its pane.
They do not become current again if the member leaves a second time. A direct read by ID explains
that the member returned. A ready member whose work is on hold waits for the pause to end. It is not
still starting. A replacement session that requires a first prompt gets a wait instruction as a launch
argument, not as input typed into its pane.

Put one silent `member_blocked` item in the lead's inbox for a permission prompt. It cannot start a
turn or count towards the wake limit. The lead can read it directly or get its ID with the next real
line. Retire it when the prompt ends. Repeated samples of the same
prompt do not repeat the notice. When the prompt clears, a later prompt can produce a new notice.
Other members can continue. Use the live prompt state for Needs You and `AgentTurnEnd.failed` for a
runtime error. An explicit failure after a permission prompt is still a failure. A new turn can finish
before Prowl sees it work. Its hook updates the result. A duplicate hook or a display that settles
does not clear an error. Do not infer errors from text on the screen.

### Which signals count

Use the decision for the current pane, not words on the screen, a log message, or the title of a
window. A permission request is a verified OSC 7501 decision with `kind=permission` from the root
or a blocked child. The runtime supplies the kind, so it can include a directory trust prompt. The
[producer measurements](../079-program-status-osc-7501/producer-baseline.md) cover these cases:

| Runtime | Permission evidence |
| --- | --- |
| Claude Code | Tool approval (`osc.blocked.permission`). |
| Pi | An extension's confirmation dialog. The built-in tools do not request permission. |
| Oh My Pi | Tool approval with the approval mode set to ask. |
| Antigravity, Grok Build | Tool approval or directory trust. |
| Devin, Droid | Tool approval. Droid asks above the selected autonomy level. |
| Copilot, Qwen Code | Tool approval. Authentication is a different kind. |
| Qoder | Tool approval or directory trust. |
| Codex, Amp | No permission kind in the measured versions. A generic block is not evidence of permission. |
| Gemini, Cursor, Cline, OpenCode, Kimi, Trae | No verified OSC permission source. |
| `prowl-stub` | The private Debug test runtime sends `osc.blocked.permission`. |

The table describes the versions measured, not a version check. Without a permission signal there is
no permission notice. The same rule applies to a member and a workflow role.
A role in a gate run is the exception: the gate sends one silent notice that names the task and gate.
Do not send a second `member_blocked` notice for the same prompt. The run ID identifies the gate.
Retire its unread notice when the prompt clears. A question, sign-in request or block without a kind
can still show the existing generic prompt state. The lead cannot approve a request for another
member. Do not send the lead a notice about its own pane. A notice is current only while that prompt lasts. A new prompt can produce
a new notice. A failed turn is different: show a problem until the next turn starts or the pane ends.

Retry a failed notice write only while the same prompt is active. When the prompt ends, exclude its
notice from unread items and delivery immediately, even if the database cannot save the change yet.

A failed turn reports the error to the task giver without using the holder's nudge. If the first
retry ends normally without a submission, only the holder gets the nudge, not the giver
([103.022](022-nudges.md)).

## Verification

- `pause`: let a turn finish, queue work, lift the two holds separately and deliver each line once.
  Check a pause during launch and delivery, and both surfaces with Missions off. Pause one child
  while it reports to a parent. Verify both summaries, delivery from another child, the notification
  on close and a decision by the person without a system notification.
- With B1c and B3a, test dismissal, session recovery and close while paused. With B12, restart a paused
  Mission and resume the tree. The member does not start work. End the pause and check that each
  queued item reaches the member once.
- `message-loop`: two members exchange messages without changing a task. Check the threshold, the
  time window, a restart, a change of work and one wake for the parent agent. The signed private Debug
  copy identifies this scenario from its log label and stops at four wakes. The Swift trace uses twenty.
  On restart after the automatic pause, check a replacement session and a resumed session. Only the
  replacement gets a wait instruction as an argument. Neither pane gets a line of input.
- `blocked-member`: keep one member at a prompt while another submits. Check one silent notice, a second
  prompt after the first clears and a failed turn distinct from a turn the person stopped.
