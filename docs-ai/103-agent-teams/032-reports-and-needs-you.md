# B2 — Reports and Needs You

The lead of a Mission speaks to the party above it with `prowl mission report`, and that party answers with
`prowl mission reply`. The wire format is in the [contract](../013-prowl-cli/contracts/mission.md).

## Shape

- A report is not a new kind of record. A question is a row of `questions` and an inbox item, as with
  `prowl message --ask`. Thus the nudges, the "no answer" and the withdrawal of B0 apply with no change.
- The header of the item has the Mission and the kind of the question. The database has no new column.
- **The person is a receiver** with the fixed ID `person`. It has no pane and no turn, so Prowl types nothing
  and counts no turn end for it.
- **Needs You is a query**, not a list that Prowl keeps: the open questions whose receiver is the person, and the
  results of Missions that the person started and did not decide. An item goes away when the question or the result
  ends, for each reason, and it is there again after a quit.

## Where a question goes

| Kind | From | To |
| --- | --- | --- |
| `judgment` | the lead | the parent of the Mission: an agent, or the person at the root |
| `judgment`, passed on with `message --forward` | a member | its lead |
| | a lead | the parent of its Mission |
| | a coordinator | the person |
| `approval` | the lead, at each depth | the person |
| `judgment`, `approval` | a coordinator, with no Mission ([045](045-missions-sidebar-and-coordinator.md#a-question-of-the-coordinator)) | the person |

- The tree of Missions gives the next party, not the `serves` links of the tasks. A question then goes up also
  when it names no task. Agents outside Missions, and a coordinator with a question that is not from a lead,
  keep the rule of the tasks.
- An agent that already is in the chain does not get the question again.
- A question to a parent with no live pane is stored. The parent gets it when it starts again.
- With no `--task`, a question names the only open task that the lead holds, because an open question excuses
  the lead from an answer to that task. With two tasks Prowl does not guess.
- A result withdraws the open questions about its task, as each answer to a task does. Thus an item of the person
  goes away when the lead sends its result without the answer.
- When a Mission closes, the open questions of its members and those about its tasks are withdrawn
  ([035](035-close-and-reopen.md)).

## The third return

An agent returns a task two times by itself. In a Mission, its third return changes nothing and asks the party
above it: a question of the kind `return_limit`, with the reason and each earlier submission and return.

- A decision about the task answers the question: return one more time, accept, or cancel. A text does not. The
  open question gives the party above this authority, and only for that task. A move is not one of the answers,
  because a parent does not speak to a member of a child Mission. After one more return, the giver can move the
  task that is held.
- Each further return asks again.
- The question can go up more than one level. The party that decides answers the questions below it, and the
  questions above it are withdrawn.
- The person answers in the app only, and has no limit for the result of a Mission.

## The result

- **One check.** The report and its accept use one list of [open work](../013-prowl-cli/contracts/mission.md). The
  items have a type, so C3a can add a gate. Force passes only the check of the report.
- The list comes from the store and from the live panes. A member that is gone does nothing, but its
  tasks and the questions that it asked or did not answer still count: a different member can wait for them. An item that repeats a listed task or question is not listed again.
- A question whose two members are both gone blocks the result until one of them runs again, or the brief is
  cancelled. The message of the refusal says so. This depends on B1c (#1345), which starts
  a member again and comes to `main` before K4.
- An item that a member did not read counts also for the lead: a reply that it did not read can change the result.
- **A short wait.** A member often works for some seconds after its submission. When only the turns of members are
  open, the report waits for their end, and at most 10 seconds.
- **A new task makes the result void** when its line reaches the member, in the transaction that records the delivery
  or an earlier read. A task that does not reach its member goes away, and the result stays as it was. Until then the
  task is open work, so nobody can accept the result. A task that is older than the result does not make it void.
- The brief gets a new assignment number and not a new kind of state, so each old command is stale by the existing
  rule. This is not a return and does not count as one. An open question about one more return ends in the same
  transaction, because the party above did not see the new version.
- The facts of each submission in a Mission name the other members that worked at that moment.

## Progress

Progress wakes nobody. A parent agent finds it in its inbox; the pointer goes with the next line that wakes the
parent. The person sees the last one in `mission status`. The log has the event and not the text.

## Who can cancel a task

`agents dispatch-abandon` on a task that a member of a Mission holds or gave works only for the agent that gave
the task, from its own pane, and for the person. Outside Missions it stays as it was.

## The list in the app

- Needs You is the first section of the bell popover. Each row has the text, a text field and the answers that the
  item permits. The bell has its badge symbol while an item is open, but no count (B10). A successful result calls for
  24 hours and then moves to the end of the popover ([050](050-old-results.md)).
- The app reads the query again after each commit of the store. No writer must tell the list about a change.
- **An answer names the version that the person saw.** When the item changed or ended meanwhile, nothing is sent, also
  not as a message. The row stays with the text of the person until a click on "Dismiss".
  For a question about the return limit this includes the ID of the question: the giver can withdraw it and ask again
  about the same submission for a different reason.
  When a gate checked the submission ([040](040-gate-attempts.md)), it includes the gate attempt too. While a new attempt
  waits or runs, nobody can decide, so the question is not in the list. After the attempt it is there as a new version,
  with one new notification.
- **One item has one row.** The new version of an item takes the draft of the old one. The row says what changed, for
  example the number of the gate attempt, and that nothing was sent. The person must send the text again. A question
  about "Cancel Task" ends. Only an item that ended for good keeps its old row until "Dismiss".
- The answers about a task use the handler of `prowl task`, and a text has the limits of `prowl message`, thus the same
  checks apply.
- `approve` and `decline` are texts with a fixed first line. An approval stays a question: Prowl does not
  interpret the answer.
- A failed result has "Cancel Task" and "Return". Nobody can accept it, so the list must have a way to end it.
- The popover opens on hover, and then no field takes the keyboard from the terminal. A click into a field pins the
  popover, so a move of the pointer does not hide the text.
  A draft stays when the popover closes. When its item ends elsewhere, the row stays with the text until "Dismiss".
- "Open Pane" closes the popover when the pane opens, as a click on a notification does. When the pane is gone, the
  popover stays.
- "Cancel Task" asks again in the row, because nobody can undo it. The question ends when the popover closes.

## Notifications of the person

- Each new item gives one system notification with the title and the start of the text. A click opens the pane of the
  agent. The items of the last launch give none: the bell shows them.
- An item of a paused Mission is in the list, but its notification waits for the end of the pause
  ([038](038-mission-pause.md)). An item that the person settles during the pause gives none.
- **A gate that waits for the person is an item**, one for each stop of its workflow, and with the reason of
  [041](041-gate-verdicts.md). It has no text field. "Open Pane" goes to the pane of the role, or to the pane of the
  member when that one is closed. Retry stays in the workflow panel. The item ends when the workflow continues or the
  gate ends.
- **An automatic pause is an item**, also for a Mission that an agent started, because only the person can end it
  ([038](038-mission-pause.md)). It says how often Prowl woke the agents, in what time, and who woke whom last.
  "Continue Mission" ends the pause. The same pause gives no second notification after a restart or a reopen.
- `prowl mission status` does not list these two items in `needs_you`. It has its own fields for the gate and the pause.
- One event is a notice and not an item, because no answer settles it: the lead stopped again after its reminder with
  no result.
- **A lead that is gone is an item**, for a Mission that the person started. Without its lead the Mission stands still,
  also with no brief. The item has the buttons of [037](037-resume-tree.md#the-buttons-of-the-app) and no text field. It
  ends when the lead is back, or when the Mission is completed or closed.
  - With a result that waits, only the result is an item. A decision about it can end the Mission without the lead.
  - A quit alone makes no item: all Missions would have one after each start of Prowl.
  - A resume that fails again shows its cause in the same item and gives no second notification.
- A turn that ends with an error counts as stopped. The person gets one notice for one assignment, also when an error
  and a normal end follow each other, or when several results wait for the decision of the lead. When the lead gives
  work to others and stops again later, the count starts again. It also starts again when the last open result comes in
  and the lead stops again after the new reminder.
- The settings for system notifications, the sound and the Dock bounce apply. "Mute for the active pane" does not,
  because the item is not text that the person sees in the pane.

## Checks

The scenarios `reports` and `forced-result` run in the Swift harness, which restarts after each step, and in real
panes with a quit in the middle. Their steps are in the
[fixture notes](../../App/Tests/Fixtures/Coordination/README.md#missions). The real panes do not have the answer of the
person, because only the app gives it.

## Limits

- "Works" and "has a background job" come from the screen and from the hooks. Codex does not report a background
  job, so the list does not have it.
- The person can decide about a result in the pane of the lead too ([042](042-decision-through-lead.md)).
- The person answers questions and approvals only in the app. There is no CLI command, because an agent can
  type a command into a shell.
- When a person types into a pane right after Prowl pasted the line of an item, Prowl does not press Enter and does not
  paste that line again in this pane ([017](017-inbox.md#delivery)). If the person then clears the input box, a lead that
  waits for a reply does not learn about it. The reply is still in its inbox.
- An agent outside Missions can use a shell pane of the person to accept a result. The
  [boundaries](031-mission-boundaries.md#limits) do not restrict such an agent.
