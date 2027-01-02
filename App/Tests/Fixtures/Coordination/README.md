# Coordination scenarios

Each JSON file is a protocol trace. Its name is the scenario name. Both
`CoordinationMachineTests` and `scripts/acceptance/run.py` read these files.
Keep text short, deterministic and free of personal data. Name panes by role and tasks and messages by alias.
The runners resolve each alias to the ID returned at runtime. Do not put dates, paths, delays or credentials in a scenario.

- `delivery-states` covers the terminal states and caller checks introduced in T1.
- `inbox-states` checks stored messages. See the dedicated trace below.
- `message-states` runs a stub from a plain shell for inline delivery. It requires immediate
  delivery of two consecutive messages during work, queues one behind a permission prompt,
  protects a draft, checks the size limit and drops undelivered messages at restart.
- `two-workers` is a reduced recording of real agents. Do not edit it by hand: see the
  [live run](../../../../docs-ai/103-agent-teams/acceptance.md#live-run). The lead dispatches twice,
  the second worker finishes first, and each submission wakes the lead after it ends its turn.
  The lead reads each notice, inspects the answer and accepts it. The workers leave the silent
  notices of the decisions unread. The driver then checks both receipts in issue order.
- `two-tasks` requires immediate delivery of Y while X is working, then retries X with and without its ID.
- `adjudicate` checks both versions of the same task across one return. The worker
  redraws its empty composer after attempting the unauthorized decision so the stub
  does not leave the previous command on screen as a draft. A second task moves
  after the first holder closes. The backup answers under the same ID.
- `task-and-workflow` starts a current-role workflow with X open, receives Y,
  and settles Y, the step and X independently. The Swift harness drives the
  receipt bridge directly. Real panes run a local workflow and validate its token.
- `resume` (A6a) closes the worker pane with a task open, resumes the worker and lets
  it answer from its new pane. Then the worker exits without a session end with a second
  task open, and a second resume brings it back again.

## Format, version 2

| Field | Meaning |
| --- | --- |
| `trace` | Optional replay mode. `inline` launches a single worker without a Profile. `questions`, `nudges` and `mission` use dedicated drivers. |
| `roles` | Pane names in launch order. The last one has focus. The reserved role `driver` runs outside all panes. |
| `scripts` | A map from role to input line to ordered actions. A delivery triggers its worker's `[Prowl] Task` line. |
| `steps` | Ordered pairs of role and input line. Each line releases one turn. The runner waits for the preceding effect before sending the next line. |
| `events` | Pairs of event kind and alias in commit order. Dispatch events omit the prefix. Message events keep `message.`. |
| `restarts` | Points where the real app also quits and starts again, each with its reason. A point is an event such as `returned x`. A repeated event has a number: `completed x 2`. `inbox-states` adds the points in `deliveryStops`. The Swift harness ignores this field and quits after every event. |
| `recorded` | Only in a recording: the commands that each agent sent, in order, and the ends of its turns. The runners ignore it. `record.py compare` shows how two recordings differ. |
| `summary` | Only in a `mission` trace: the state and the line of `prowl mission status` after the last step, when each agent ended its turn. Absent when the Mission is closed then. |
| `receipts` | Final summary by task alias, checked against the dispatch ID and worker pane. |

A trigger can write at most one event. A worker receiving a dispatch must first
report `working`. Its later `submit` input lets the runner quit before completion,
even when the worker is very fast. The harness substitutes a fake delivery for
the paste. The stub runs the bundled CLI as a child process for each command.

| Action | Effect |
| --- | --- |
| `["dispatch", "tests", "one", "inspect tests"]` | Deliver the task pointer to an idle or working pane and save its ID as `tests`. |
| `["notify", "tests", "one", "inspect tests"]` | Dispatch with `--notify`. A task and its new inbox item share a transaction and a quit point. |
| `["notice", "tests"]` | The driver verifies the pointer and its delivery event. |
| `["read-notice", "tests"]` | Read the item as its recipient. A silent acceptance can go straight from queued to read. |
| `["close", "worker"]` | Close the worker pane from the driver. |
| `["move-to-giver", "z"]` | Try to move a submission to its giver and verify refusal without a write. |
| `["holder-gone", "z"]` | Try to return a submission to a closed pane and verify refusal. |
| `["move", "z", "backup"]` | Move the submission to another live agent and verify its pointer. |
| `["list"]` | Read the caller identity from the process tree in the stub run. |
| `["complete", "tests", "Tests checked"]` | Submit a successful receipt from the worker. |
| `["wait", "tests"]` | Read the task receipt by ID. |
| `["message", "later", "worker", "text", "queued"]` | The driver sends a line and expects `queued` or `delivered`. Only queued lines write an event. |
| `["arrives", "later"]` | Check delivery of the queued line in the same step as the answer. |
| `["oversize", "worker"]` | Check rejection of a 4,001-character message. |
| `["hold", "draft", "other", "draft"]` | Bind a queued task without disturbing the draft or permission prompt. |
| `["resume", "ask"]` | Wait for the queued pointer and verify its body. |
| `["replay", "x"]` | Repeat the exact completion and compare the receipt. |
| `["inspect", "x"]` | Read the current submission and its measured facts as giver. |
| `["return", "x", "Add tests"]` | Return the answer and check the new pointer and reason. |
| `["unauthorized", "x"]`, `["stale", "x"]` | Attempt acceptance as worker or with obsolete versions. |
| `["accept", "x"]`, `["repeat-accept", "x"]` | Accept the current success and verify a retry has no effect. |
| `["legacy", "y"]` | Try an ID-less completion and verify the refusal lists Y. |
| `["workflow", "step"]`, `["deliver", "step"]` | Start the local workflow and deliver its brief. |
| `["state", "working"]` | Report working, idle, permission, background, shell, done or error. `background` shows done and `shell` shows working while a job of the ended turn runs. |
| `["draft", "keep this"]`, `["exit"]` | Fill the composer or leave the pane shell running without a stub. The stub exits without a session end, so the end of its launch interrupts each pending task of the role (`interrupted`). |
| `["close", "worker"]` | The driver closes the pane of the role. Each pending task of the role becomes `interrupted`. |
| `["resume", "worker"]` | The driver runs `prowl agents resume` with the agent ID of the role. The new pane becomes the pane of the role, and each interrupted task of the role is `resumed` there at the next assignment. A `resume` action of a pane role keeps its A4b meaning. |

Each role is a Profile launch whose agent can resume. A loss (`close`, `exit`) starts a wait on
each pending task of the role first. Each wait must return `DISPATCH_INTERRUPTED` at once, with
the cause (`app.pane-closed` or `app.agent-gone`) and the agent ID of the role. A workflow step
cannot be lost in a scenario: it would be gone.

## Inbox trace

`deliveryStops` selects a single worker and direct steps. `forge` tries a made-up ID.
`message` names an alias, the original body and the expected status. `end` waits for
one reminder. `permission` blocks delivery until `release` and its ordered aliases.
`read` reads twice. `draft` leaves the final message queued.
The trace can stop inside a batch after each event. The first queued event precedes
insertion. Two additional stops cover a paste without Enter and Enter before commit.
Each restart restores the same stub's inbox in the fixture and checks one read per ID.

## Running scenarios

Every acceptance test that launches the real app must use `private_bundle` from
`scripts/acceptance/run.py`. Keep both launches of each variant inside the same
context. It gives the signed app copy a unique UserDefaults domain and removes
it on exit. `ProwlInstance` and `PROWL_DEBUG_DATA_DIRECTORY` alone leave the
original app's preferences domain in use.

Run `make test` for the in-process harness and `make acceptance` for real panes.
The in-process harness also runs once per nonempty event prefix. The real app runs only the prefixes in
`restarts`, or all of them with `--all`. The events of one step in a `mission` trace are the same stop, so
`--all` runs it once, with the name of the last event. Restart reads the
same database with no live workers. A completed receipt survives unchanged and
a pending dispatch produces one interruption. A task that was already interrupted keeps its
cause and writes no event. Each inline message still held at quit
produces one drop event. Recovery ends that variant.
See the [acceptance manual](../../../../docs-ai/103-agent-teams/acceptance.md).

### Nudges

The `nudges` trace has four agents. `top` gives two tasks to `lead`, and `lead`
gives a part of the first one to `one` and `two`. `["end", role, state, outcomes...]`
ends one turn: `done`, `shell` (a background job runs) or `error`. Each outcome is an
event and its alias. A step with no outcome must write no event, and each step
compares the whole log. The agent reads its items before it ends the turn.

`["give", alias, giver, holder, parent]` gives a task with `--notify` and, if `parent`
is not empty, `--serves`. `submit`, `accept`, `ask` and `message` are the commands of
the same names. One turn can write two events, so a restart point stops at the end of
its step.

### Missions

The `mission` trace runs one team. The first of `roles` is the parent: an agent, or `person`, which is a shell with no
agent. A second role is an agent in no Mission. The members are new panes, and `scripts` names them.

- `adhoc-mission` and `manual-start` start a team, give work and settle it.
- `reports` sends questions up and answers down, and refuses a result for each kind of open work.
- `forced-result` sends a result with open work, and gives new work after a result.
- `person-decides` has a person who decides in the pane of the lead. The lead cannot decide by itself. The first result
  waits for a day before that, so its reminder ends. `remind` plays the line about a question that stays open.
- `boundaries` tries commands from inside and outside of the team.
- `member-sessions` closes the panes of a member and of the lead, and gives them a session again.
- `close-reopen` closes a team, opens it again with the same sessions, and gives it a new brief.
- `restart-tree` quits in the middle of the work and brings back the coordinator and its team with one command.

| Step | Meaning |
| --- | --- |
| `["start", parent, place, brief]` | Start a team with the seats `lead` and `dev`. `place` is `new` or `current`. An empty `brief` starts the lead with no task. |
| `["assign", alias, target]` | The lead gives a task. A seat starts its member, and a member name uses the live one. |
| `["type", "lead"]` | The person types into the pane of the lead. No event. |
| `["done", alias]`, `["report", alias]` | The holder submits a task, or the lead submits a brief. A new alias in `report` is a brief that the command opens. |
| `["accept", alias]`, `["return", alias]` | The giver decides. With a third item `parent`, the parent decides, and that answers the question of `limit`. With `lead`, the person types into the pane of the lead, and the lead uses `--from-person`. |
| `["think", brief]` | The person types text that is no decision, and that short turn ends. The lead then uses `--from-person` in a turn that it starts by itself, and Prowl refuses it. No event. |
| `["self-answer", question]` | The lead uses `--from-person` in the turn of its question, and Prowl refuses it. No event. |
| `["self-accept", brief]` | The lead uses `--from-person` in the turn of its result, and Prowl refuses it. No event. |
| `["close", member]` | The person closes the pane. The pending task of the member becomes `interrupted`, and the agent that gives work to it reads one notice. |
| `["resume", member]` | That agent runs `mission assign <member> --resume`. The interrupted task comes back at the next assignment, with the results that arrived meanwhile. |
| `["renew", alias, member]` | The lead gives a live member a new session with a new task. This is refused until the turn of the member ends. The last pane closes. |
| `["tell", member]` | The lead sends a message that the member does not read. The next `resume` brings it back, and the member reads it. No event. |
| `["stays", member]` | `mission dismiss` is refused for open work. No event. |
| `["dismiss", member]`, `["force-dismiss", member]` | The lead dismisses a member, and its pane closes. Without force it can have only a submission, and a return of that submission changes nothing. With force, its open tasks are cancelled. |
| `["move", alias, seat]` | The lead gives a submission to the one live member of the seat. |
| `["end", role]` | The agent ends its turn. No reminder and no "no answer" can follow. |
| `["ask", question]`, `["reply", question]` | The lead asks its parent, and the parent answers. Each one arrives as one line. The person has no line: with `lead` at the end of `reply`, the person types the answer into the pane of the lead, and the lead passes it on. |
| `["forward", question, up]` | The parent passes the question to the person as `up`. |
| `["progress"]` | The lead reports a progress. The parent gets no line. |
| `["message", alias, member]`, `["read", alias]` | The lead sends a message to a member, and the member reads it and works. |
| `["refused", item…]` | The lead reports a result, and Prowl refuses it with this open work, for example `task one` or `working dev-1`. |
| `["force", brief, item…]`, `["refuse-accept", brief, item…]` | The same list for a forced report, and for its accept. |
| `["limit", alias, question]` | The third return of the lead asks its parent and changes nothing. |
| `["stale", brief]` | The parent accepts a result that new work made void. Prowl refuses it. |
| `["refuse-close", caller, item…]` | The caller tries `mission close`. Prowl refuses it with this open work, for example `pane lead` for an agent in a turn. No pane closes. |
| `["close-mission", caller]` | The Mission closes. The panes of its members close, and all other panes stay. |
| `["reopen", caller, member…]` | The Mission opens again, and these members continue their sessions, the lead first. They have no task. |
| `["brief", alias]` | The parent gives the lead a new brief. |
| `["add", alias, seat]` | The lead gives a task to one more member of the seat. |
| `["quit", member…]` | The app quits and starts again. The pending tasks become `interrupted`. Prowl does not know the sessions of these members then. |
| `["stranger"]` | The person starts an agent with the Profile of the parent. Prowl refuses it as the parent. No event. |
| `["resume-tree", caller]` | `mission resume` brings back the parent, the lead and the members. A member of `quit` gets a new session. The digest of the lead names each submission that it did not decide. A second command changes nothing. |
| `["archive"]` | The worktree of the closed Mission can be archived. |
| `["abandon", alias, role]` | An agent that did not give the task tries `agents dispatch-abandon`. |

A member ends its turn after `done`. A task is read at once after each delivery, and so is each line to the parent
or the lead. `events` is the complete `prowl mission log`, which has no questions, so each runner checks the
questions itself. One step can make several events, so a restart point stops at the end of its step.

The person answers a question only in the app, so `reports` leaves it open. `MissionReportTests` has the answer.

The steps of `boundaries` add no event to the log of the team:

| Step | Meaning |
| --- | --- |
| `["refuse", caller, action, target]` | The command fails with `MISSION_BOUNDARY`, opens no pane, and writes nothing into the target. `caller` can also be `unknown` (outside all panes) or `shell`. |
| `["allow", caller, action, target]` | The command works, and the target gets the text. |
| `["shell", member]` | The member makes a shell pane, with the name `shell`. |
| `["other", role]` | The second role starts a team of its own. The name of its lead is `other`. |
| `["workflow", member, outcome]` | The member runs a workflow on its own pane: a step for itself, and a step for a role that it launches. At the limit of live panes, `outcome` is `stopped`. |
| `["fill"]` | Adds records of live panes up to the limit. No pane opens. |

`action` is `message`, `send`, `dispatch`, `launch` (a new agent), `accept` (the target is a task) or `workflow` (the
target is the source pane). The process layer asks only the policy about these commands, and the real app runs them.

`pause` starts a team and gives a task to a member. The private Debug copy plays the person's
choices in a fixed order. Only `pause` and `message-loop` set `PROWL_ACCEPTANCE_PAUSE=1`. No CLI
command can change a pause. On restart, the fixture checks the stored pause without playing those choices again.

| Step | Meaning |
| --- | --- |
| `["pause"]` | Pause the team, then pause all Missions. |
| `["queue-task", alias, member]` | Give another task to the busy member. The member can finish the first task. Neither the new task nor the result reaches its recipient yet. |
| `["continue", alias, finished]` | End the global pause. Both lines still wait. End the team pause and check that each line arrives once. |
| `["paused-child", "lead"]` | The lead starts a child Mission. Its result waits while the child is paused. The lead gets one line after the pause and accepts the result. The child has a separate log. |

`message-loop` exchanges replies after the lead accepts a task. In the signed private Debug copy,
only this scenario uses four wakes instead of twenty. The Swift trace uses the normal limit. A quit
at `mission.paused` also tests a replacement session and a resumed session. The replacement gets
only the wait instruction as a launch argument. Neither pane receives automatic input.

`blocked-member` keeps one worker at a permission prompt while another worker submits a task.

| Step | Meaning |
| --- | --- |
| `["exchange", sender, receiver]` | Alternate messages and reads until Prowl pauses the team. The next message waits. |
| `["release-loop"]` | The person ends the automatic pause. The held message arrives once. |
| `["permission", member]` | The member asks for permission twice without clearing its prompt. The lead gets one silent notice. |
| `["prompt-again", member]` | Dismiss the prompt and request permission again. The lead gets one more silent notice. |
| `["turn-error", member, task]` | Dismiss the prompt, then fail a turn. Only the failure shows a problem. The member tries again. |

`merged-while-working` uses the same steps as `adhoc-mission` and `manual-start`. It runs each variant
with both Archive and Delete. A local `gh` substitute reports a merge for the team and a control worktree.
For the points in `mergeAfterRestart` it waits until the app has restarted: the Mission is interrupted
or, with `--all`, already complete. In the other runs it reports the merge before the quit: while the
lead works, while the parent decides, or after the parent accepts. The first two quit points both finish
the start step, on opposite sides of the merge. In the complete run the person removes the
test draft and closes the Mission after restart. The team worktree must follow the current
setting exactly once, without another merge transition.

### Questions

The `questions` trace uses two agents. The lead asks and goes idle. The worker
reads the question and replies. The lead reads the reply, then withdraws a
second question before the worker reads its pointer. Finally the lead gives
a task and cancels it with an associated question behind a permission prompt.
A queued question and its event share one commit, as do cancellation and
withdrawal. In `events`, the answer alias names the reply inbox item.

Run the whole trace on each PR. It adds no default restart. The Swift trace
reopens after each transaction, and `inbox-states` already covers real quits
during paste. Use `--scenario questions --all` to restart the private app after
each transaction as well.
