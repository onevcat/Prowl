# B8 — Reminders inside a Mission

Each turn of an agent made a reminder: Done, a bell, the number of the Dock, a move of the worktree. In a Mission,
Prowl starts most of the turns, and the Mission reports what it needs. So a turn there makes a reminder only when the
person takes part in it.

## Who started the turn

`PaneTurnAuthor` keeps this for each pane, in memory.

- **Text of the person makes the turn theirs**, also in a turn that a delivery started. Typed text, a paste, the
  composer and the keys of a phone, and `prowl send` count. No agent can use `prowl send` into the pane of a member.
- **In a pane at rest, each Return of the person counts.** An arrow key shows the last prompt, and Prowl sees no typed
  text then. In a turn, a Return in an empty line sends nothing. A Return in a permission prompt is an answer and no
  text.
- **The turn stays theirs until the pane rests and a delivery starts the next one.** A delivery that arrives in the turn
  of the person changes nothing.
- **A delivery starts one turn.** When the next turn starts and Prowl saw no text for it, its author is unknown.
- **Text in a running turn protects the next turn too.** The runtime can add the text to this turn or keep it for the
  next one, and nothing says which.

## A quiet turn

- A turn in a pane of a Mission is quiet when the person did not take part. A pane of a Mission is the pane of a member,
  or of a role of its workflow.
- The end of a quiet turn is Idle and not Done. It makes no notification, no bell, no number, and no move of the
  worktree. Prowl also drops the notifications that the agent sends itself, and a phone gets no "completed" push.
- A line that Prowl types does not mark the notifications of the pane as read.
- The turn in which a coordinator asked the person is quiet too, because
  [the question](045-missions-sidebar-and-coordinator.md#a-question-of-the-coordinator) is the reminder.
- The line about [a forgotten answer](042-decision-through-lead.md#a-forgotten-answer) is a delivery, so it follows the
  same rules. The person gets no reminder when the agent only passes the answer on or does nothing.
- **The agent that started a Mission and waits for it is a coordinator.** Its turn is quiet only when a delivery started
  it. Prowl does not see each way in which a person starts this agent, for example a prompt in its launch command, and
  a missing reminder is worse than an extra one. When the Mission needs the coordinator, or has ended, the reminders of
  today apply. An agent can wait for two Missions: when one of them needs it, it does not wait for the other. Only the
  live agent counts, because its pane can have a different agent later.

## What makes a reminder

- **An item in Needs You**, as before. It is now in the number of the Dock.
- **A prompt in the pane of a member or of a workflow role.** The Mission needs you: its row and `prowl mission status`
  say so (103.036), and the person gets one notification with the name of the Mission.
- **A prompt in the pane of a coordinator.** The person gets the same notification, and the Dock counts it. But the
  coordinator is in no Mission, so the row of the Mission does not show "needs you".
- **One prompt makes one notification.** When the agent reports its prompt itself, the first of the two is the only one,
  within 5 seconds. After the answer, also from a phone, this notification is read. An older one of the pane stays
  unread after an answer from a phone. A key press on the Mac reads all of the pane, as before.
- **The run of a workflow reports the prompt of its role too.** The first of the agent, the run
  and the Mission is the only one. When Prowl did not see the prompt yet, the report of the run holds back the others
  only for 5 seconds, because no end of the prompt is sure to come.
- **A gate that stops for the prompt of its role** is an item in Needs You, and it reports the same prompt. The first of
  the Mission and the gate is the only notification, and the Dock counts one. When the prompt ends but the gate still
  waits for Retry, the item stays with no new notification.
  The Dock counts the prompt at once, but the item comes when the workflow stops. When only the screen shows the
  prompt, the workflow waits 30 seconds first.
- **A pause holds the reminder about a prompt in a gate**, also when a pane of the member is the role. The Dock counts
  the pane, and the item is in the list. When the last pause ends and the prompt is still there, the person gets the one
  notification. The same applies when the person answered the prompt but the gate still waits for Retry: nothing else
  tells the person about it. A pause does not hold the reminder about a prompt in a different pane of a member.
- **A run that a member started ends with no notification**, also when it skipped a step or reached its limit. The member
  gets the result. But a run that stopped for a different reason still makes its notification, for example when the
  agent of a role is gone. Only the person can continue it, and nothing in the Mission reports it. The `notify` step of a
  workflow is a message to the person, so it also stays.
- **A notification of a run belongs to a pane of the run.** When the pane of the role closed, it is on the pane of a
  different role, or else on the pane that started the run. Only when all of these closed, it is on the selected tab of
  the person, as before.
- **The lead of a Mission that the person started is gone.** The person gets one system notification with the name of
  the Mission, also when a resume or a reopen could not start the lead. It is an item in Needs You
  ([032](032-reports-and-needs-you.md)), so the number of the Dock has it. There is one notification until the lead has
  a session again, so a resume that fails again sends nothing. With a result that waits for a decision there is none:
  the result had its own. A member that gets a new session sends nothing to the person.
- **The number of the Dock** is the number of worktrees with unread notifications, plus the open items, plus the panes
  that show a prompt. The notification about a prompt does not count again, and neither does a prompt in the pane of an
  open item. The setting of the Dock number applies to
  all of these. An [old result](050-old-results.md) does not count.

## Waiting

An agent that ended its turn and waits for a different party shows **Waiting**, and the tooltip has the reason:
the rows of the sidebar, Active Agents, and the Agent Island.

- `MissionFacts.wait(of:)` gives the reason of a member: the answer to its question, the result of a task that it gave,
  its background job, or the decision about its result. It is nil when the next step is its own.
- A result in a gate (040) is no work for its giver yet. The holder and the giver both wait for the gate, also while
  its roles work. A retry at the return limit hides the question about this result until the gate ends. Other questions
  stay.
- `MissionFacts.isParentWaiting` is for the coordinator. Its reason names the Mission.
- **The label and the reminder are separate.** When the person asked a coordinator something and it still waits for its
  Mission, the label is Waiting, and the reminder comes as today, with the mark of an unread end.
- Waiting is no state of an agent. `prowl agents` and the protocol of the phone have the same states as before.

## Limits

- Prowl does not keep the author over a quit. The turn after a restart belongs to nobody until the person types.
- Text in a running turn can make one extra Done, for the turn after it.
- When Prowl does not see the prompt of an agent, a quiet turn gives no reminder of it: the notification of the agent
  itself does not say if it is about a prompt or an end.
- Two prompts with no work that Prowl can see between them make one reminder. Prowl reads the screen some times each
  second, so a shorter turn is not seen. The person can answer the first prompt from a phone and then get no reminder of
  the second. But the row of the Mission and the number of the Dock stay until the last answer.
- The tab label of the Shelf shows no Waiting.

## Tests

`PaneTurnAuthorTests` and `MissionReminderTests` have the rules. `MissionResumeTests` and `NeedsYouListTests` have the
notice about the lead. The scenario `adhoc-mission` runs with
`"reminders": true`: the stubs get their work with no key press, they send a desktop notification for each prompt and
each end, and a Debug copy records what the app sends to the person. From the first task to the result there is
nothing. Then the scenario checks one prompt, and the text of the person at rest, before a delivery, and in the turn of
a delivery. The scenario `boundaries` has the notifications of the runs that a member starts.
