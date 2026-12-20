# 103 — Agent Teams and Missions: Delivery Plan

> Living document. It lists each phase and each PR slice of [000-plan.md](000-plan.md). Update
> the **Status** column when a slice starts and when its PR merges. Each slice that ships
> writes its own numbered amendment (`003-…` and up) in this folder.

## Rules for all slices

- One slice is one pull request. Dependent slices use `gh stack`.
- A slice is useful when it ships. It does not depend on a later slice, and its Verify lines
  can run when only the slices of its **Depends on** column (and their dependencies) exist.
- The **Depends on** column is the authority for the order.
- When a slice adds a state, an event, or an item kind (for example paused, interrupted, a
  gate), it also adds it to each surface that exists then: the Mission summary, the rows, the
  island, the panel, the palette, and the reminders. A surface slice shows only what exists when
  it ships.
- When a file or a command names a feature that a later slice adds (for example gates before
  C3a), the start is refused with an error that names the feature. Prowl never ignores it.
- Each new CLI command follows the contract governance of `docs-ai/013-prowl-cli/contracts/` and
  [060](../060-prowl-cli-targeting-and-contract-governance/000-plan.md): contract, JSON schema,
  error codes, unit tests, and one socket integration test.
- Each slice updates `docs/` for the behavior that it ships, and the bundled skills when an
  agent must know the command.
- The names of commands and files in this plan are final only when the slice that adds them
  merges.
- Sizes are relative: S, M, L. A slice larger than L must be split before it starts.

## Phases

| Phase | Result | The stories of [proposal.html](proposal.html) that work after it |
| --- | --- | --- |
| A — Primitives | An agent makes worktrees, sends messages to working agents, gets results without a blocking wait, and its state survives a restart. | Story 5, with primitives only |
| B — Missions | Ad hoc Missions with a tree, reports, adjudication, lifecycle, limits, and UI. | Stories 1, 2, 3, and 5, without gates |
| C — Team definitions | Team bundles, bindings, charters, gates, bundled teams, and the editor. | Story 4; gates in story 1 |
| D — Memory and reach | Three kinds of memory, tidy, the phone, and Canvas. | The memory part of story 4 |

Order: A1a and A2 first (useful at once), then A1b, A3, A4a, A4b, A5, A6. Phase B starts after
A1a, A4b, A5, and A6. B1a and B1b ship in the same app release: without B1b, other agents can type
into the panes of members. C1 needs only B1a; gates (C3a) need B8 and B12. D1 and D2 can
start at any time. A1c, A8, A9, and D6 have no dependency. All later slices of phase B depend on
B1b, so no Mission feature is tested or released without the policy.

A slice ID does not change after this plan merges. A slice that must be split gets letters
(A1a, A1b). A new slice gets the next free number of its phase.

## Phase A — Primitives

| ID | Slice | Size | Depends on | Status |
| --- | --- | --- | --- | --- |
| A1a | `prowl worktree create` | L | — | Code on a local branch (spike); no PR |
| A1b | `prowl worktree archive` | L | A1a | Code on a local branch (spike); no PR |
| A1c | `prowl worktree list` | S | — | Planned |
| A2 | Messages to a working agent | S–M | — | Planned |
| A3 | Coordination store | M–L | A2 | Planned |
| A4a | Tasks: IDs, more than one for each pane, separate from workflow steps | M | A2, A3 | Planned |
| A4b | Adjudication and facts | S–M | A4a | Planned |
| A5 | Inbox and notify | M | A4b | Planned |
| A6 | Durable agent identity and resume | M–L | A5 | Planned |
| A7 | Workflow run index in the store | M | A3 | Planned |
| A8 | Bundled skills in Dedicated Homes | S | — | Planned |
| A9 | Folder trust option for profiles | S–M | — | Planned |

### A1a — `prowl worktree create`

- **Scope.** `prowl worktree create <repository> [--branch] [--base] [--fetch]`. It uses the path
  of the UI
  (`App/Sources/Features/Repositories/Reducer/RepositoriesFeature+WorktreeCreation.swift`), so the
  names, the copy rules, the location, and the setup script apply. It shows no sheet and does not
  change the selection or the focus. The success means that the first tab of the worktree exists.
- **Verify.** The returned `worktree.id` is accepted by `prowl create tab` at once. Errors are
  structured: invalid branch name, branch exists, missing base, not a Git repository, Git
  failure with the end of the output. A failed fetch is a warning.
- **State.** The protocol spike made this slice ([002-protocol-spike.md](002-protocol-spike.md)).
  The first plan had one slice of size S–M for both commands; the real size was two slices of
  size L (about 4,100 and 3,300 changed lines with tests and documents).

### A1b — `prowl worktree archive`

- **Scope.** `prowl worktree archive <worktree> [--force]`. It runs the archive script and
  uses the archive path of the UI. It refuses the main worktree, a worktree that is busy, and,
  without `--force`, a worktree with protected terminal work (the rule of `prowl close`). The
  success means that the archived list is saved and the terminals are closed. A second archive
  is a success with a warning.
- **Out.** Delete of a worktree. A new protection rule for a plain command that reports no
  progress (a known gap of `prowl close` too; a separate fix).
- **Verify.** A failed archive script leaves the worktree and shows no alert. After a success,
  `prowl create tab` refuses the ID, also after an app restart.

### A1c — `prowl worktree list`

- **Scope.** `prowl worktree list [<repository>]` returns all worktrees of a repository, also
  those that have no pane (`prowl list` shows only worktrees with a pane), with the archived
  state as an option.
- **Verify.** A worktree that `git worktree add` made outside Prowl is in the list after the
  next refresh.

### A2 — Messages to a working agent

- **Scope.** `prowl message <target> --text -`. The readiness rule of `agents.input`: deliver
  to an idle or working agent; hold for a blocked agent or a draft. The line names the sender
  (`[Prowl] <sender>: …`). Held messages wait in memory in this slice and move to the store in
  A3. `agents dispatch` keeps its idle rule until A4a. In this slice the body is in the line; A5
  changes the line to a pointer. The receiver must not see such a line as an authority, so the
  skill text says that a message is information from a different agent.
- **Verify.** A message reaches a working Claude Code agent and a working Codex agent, and the
  command returns `delivered`. A message for an agent on a permission prompt returns `queued`
  and arrives after the prompt is answered. Nothing is typed into a draft.

### A3 — Coordination store

- **Scope.** SQLite at `~/.prowl/state/coordination.sqlite`, opened only by the app. A small
  store type with migrations. The first tenants: dispatch records (they survive a restart; the
  cap of 256 goes away) and the held messages of A2. Bodies are files in `~/.prowl/state/`.
  The slice selects the SQLite wrapper and records the reason.
  A dispatch that was pending when the app quit becomes **interrupted**: its agent process is
  gone. This state is not final (A6 can resume it), but `agents wait --dispatch` ends at once
  with a structured error that names it, and `dispatch-abandon` accepts it.
- **Out.** Any table for Missions.
- **Verify.** A dispatch that was pending at the quit is in the store after the restart, and
  `agents wait --dispatch` on it returns the interrupted error and does not wait. A completed
  dispatch returns its receipt after the restart. A migration test opens a version 1 file with
  version 2 code. The store is not in `~/.prowl/config/`.

### A4a — Tasks: IDs, more than one for each pane, separate from workflow steps

- **Scope.** A dispatch becomes a task with a short ID. `prowl task read <id>`,
  `prowl task done|fail <id>`. A pane can hold more than one task. `agents dispatch` no longer
  needs an idle target (the delivery rule of the plan). `agents dispatch-complete` stays as an
  alias that completes the only open task of the pane; with more than one it fails and lists
  them. The receipt of a workflow step becomes a record of its own. Today it is the pending
  dispatch of the pane: admission refuses a pane with one (`DISPATCH_PENDING` in
  `App/Sources/CLIService/WorkflowRunAdmission.swift`), the wait of a message step fails on one
  (`App/Sources/CLIService/WorkflowRoleWaitPolicy.swift`), and `workflow deliver` finds its step
  through it (`App/Sources/CLIService/WorkflowRuntimeCoordinator.swift`). After this slice an open
  task does not block a run or a step. A pane still belongs to one run at a time (`PANE_BUSY`).
- **Verify.** Two tasks on one pane complete in any order with correct receipts. An agent with an
  open task starts Review Loop from its own pane and delivers each step. A task that arrives
  between two steps does not stop the run. `dispatch-complete` does not complete a workflow
  step, and `workflow deliver` does not complete a task. `agents wait --dispatch` still works for
  the recipes in the `prowl-cli` skill.

### A4b — Adjudication and facts

- **Scope.** `prowl task accept <id>`, `prowl task return <id> --reason -`, `prowl task cancel
  <id>`, `prowl task move <id> --to <pane>`, and an option that names the task that a new task
  serves, with the legal actions of the obligation table and a
  number for each submission. Adjudication is optional for a task outside a Mission: nothing
  waits for it. A third return fails with a clear error (the Needs You path comes in B2). A
  return to an agent that is gone changes nothing and names `task move` and `task cancel` (A6 adds
  the resume). Prowl adds measured facts to each submission: the head commit of the worktree and
  the count of files with changes that are not committed. `task read` of a submitted task shows
  them first. The transitions are in one place, and `dispatch-complete` and `dispatch-abandon` use
  them; for a task outside a Mission, `dispatch-abandon` keeps the authority of today.
- **Verify.** Only the party that gave a task can accept, return, move, or cancel it. A returned
  task keeps its ID, and its second submission has the number 2. A `fail` cannot be accepted. A
  submission from a worktree with a changed file shows the count. After the pane of the holder
  closed, a return changes nothing, and a move gives the same task ID to an agent in a second pane,
  for a submission and for a task that was working.

### A5 — Inbox and notify

- **Scope.** `--notify` on `agents dispatch` and on a prompted `create`. When the task is
  submitted, fails, or its turn ends with no receipt (after one nudge), Prowl writes a notice to
  the inbox of the caller and types one line. `prowl inbox`, `prowl inbox read <id>`. Item states:
  queued, delivered, read. Items for one target in a short time go as one line. Each line carries
  the item ID, and the sender that `inbox read` shows is the one that Prowl identified from the
  process ancestry. An item has a wake flag: a notice that needs no action ("accepted") starts no
  turn and goes with the next line. The nudge uses the rules of the plan for excused obligations
  and their links; open background work is the idle veto of
  [064](../064-agent-completion-signals/000-plan.md) for child work and shell jobs. `prowl
  message` (A2) also becomes an item: the line is a pointer and the body is in the inbox. `prowl
  message --ask` makes a question, and `prowl message --reply <id>` answers it. `--task <id>`
  names the task that the question is about. A question can be forwarded and withdrawn, and it
  ends by the rules of the plan. An item that needs an action and is not read is delivered one
  more time when the turn of the receiver ends.
- **Verify.** A line that `prowl send` types with a made-up ID has no item: `inbox read` fails. A
  coordinator starts two workers with `--notify`, ends its turn, and gets one line for each
  submission with no `agents wait`. A notice for a coordinator on a permission prompt waits.
  `agents wait --dispatch` still works. An "accepted" notice for an idle agent starts no turn. An
  agent that ends its turn with a shell job in the background gets no nudge until the job ends. A
  coordinator that has a task of its own, gives a task to a worker, and ends its turn gets no
  nudge for its own task. A coordinator that has the submission of worker A and waits for worker B
  gets a nudge for A only. An agent that asks with `--ask` and ends its turn gets no nudge; when
  the receiver ends its turn with no reply, the receiver gets a nudge, and after that the sender
  gets the notice "no answer", which starts a turn, and a reply after that arrives as a plain
  message. An agent with tasks X and Y that gave a task for X to a worker gets a nudge for Y only,
  before and after it submits X. A background job does not stop the nudge for a submission that
  waits. An agent that forwards a question and ends its turn gets no nudge, and the first sender
  gets no "no answer". When a task is cancelled, its open question is gone from the inbox of the
  receiver. A plain message changes nothing for the nudge. An item that arrives in a working turn
  and is not read is typed one more time after that turn, with the same ID.

### A6 — Durable agent identity and resume

- **Scope.** A record for each agent that Prowl starts from a profile: profile ID, runtime,
  native session ID, worktree, last pane. The record survives the pane and the app restart.
  `prowl agents resume <agent>` starts the profile again with the resume flag of the runtime
  (Claude Code and Codex first; `App/Sources/Domain/AgentRuntime/AgentRuntimeAdapter.swift`
  gets a resume intent). Open tasks and inbox items follow the agent to its new pane, and items
  that need an action and are not read are delivered again. A dispatch that A3 marked
  interrupted becomes active again. (B1a makes this command refuse a member of a Mission.)
- **Verify.** Close a pane, resume the agent, and it continues its session; a queued item is
  delivered to the new pane. The same after an app restart, also for an item that was delivered
  but not read before the quit. A runtime with no resume support returns a clear error that names
  `task move` (A4b), and the move works.

### A7 — Workflow run index in the store

- **Scope.** The index and state of workflow runs (today `history.json` and the state part of
  `run.json`, written by `App/Sources/Domain/Workflow/WorkflowRunStore.swift`) move to the
  store. Prompts, deliveries, action output, `log.md`, and the frozen bundle stay files. No
  migration of old runs: history keeps three days. Old run folders have no row in the store, so
  the cleanup must also find them on the disk, delete them after three days, and count them in
  the budget until then.
- **Verify.** Workflow History shows runs from the store. The retention and the 5 GiB budget
  rules keep their behavior, also for a run folder that an older app version wrote. The rules for
  the pair of files are gone from the code.

### A8 — Bundled skills in Dedicated Homes

- **Scope.** `prowl skills install` and `prowl skills list` also cover the homes of profiles
  with a Dedicated Home. The link points into the app bundle, so the skill stays current after
  an app update. Today such a home gets no bundled skill, and a copy that the person makes goes
  stale.
- **Verify.** A profile with a Dedicated Home loads `prowl-cli` after `prowl skills install`,
  and the loaded text changes with the app version.

### A9 — Folder trust option for profiles

- **Scope.** A profile option **Trust project folders**: off (the runtime asks, as today), or on
  for folders that are a repository or worktree that the person added to Prowl. When it is on,
  the launch adds the trust argument of the runtime (Pi: `--approve`). The option appears only
  for a runtime with a verified mapping, as the execution mode does. The slice records, for each
  runtime with managed hooks, how it stores and asks for folder trust and if a worktree of a
  trusted repository asks again. A new worktree is a new folder for a runtime, so a member that
  starts there can stop on a trust prompt (protocol spike, 2026-12-20).
- **Verify.** A Pi profile with the option on starts in a new worktree with no trust prompt.
  The same profile in a folder that is not a project of Prowl still asks.

## Phase B — Missions

| ID | Slice | Size | Depends on | Status |
| --- | --- | --- | --- | --- |
| B1a | Mission core and ad hoc teams | L | A1a, A4b, A5, A6 | Planned |
| B1b | Mission boundaries | M | B1a, A9 | Planned |
| B1c | Member sessions | M | B1b | Planned |
| B2 | Reports and Needs You (data, CLI, minimal list) | M–L | B1b | Planned |
| B3 | Lifecycle: complete, close, reopen, archive | M–L | A1b, B1c, B2 | Planned |
| B4 | Limits and controls | M | B1c, B2 | Planned |
| B5 | Mission summary and sidebar rows | M | B1c, B2 | Planned |
| B6 | Active Agents: one row for each Mission | M | B5 | Planned |
| B7 | Agent Island for Missions | S–M | B6, B10 | Planned |
| B8 | Reminders inside a Mission | M | B5 | Planned |
| B9 | Mission panel and toolbar status | M–L | B3, B4, B5 | Planned |
| B10 | Needs You UI | M | B2 | Planned |
| B11 | Tabs, Shelf, Command Palette, keyboard | M | B3, B4, B5, B10 | Planned |
| B12 | Resume a Mission after a restart | M | B3, B4, B5 | Planned |
| B13 | Missions protect their worktree | M | B3 | Planned |

UI principles for B5–B11 (see section 13 of [proposal.html](proposal.html)): the Mission is the
unit of attention and has one row in each surface; all surfaces show the same summary; a
surface is quiet while a Mission runs normally; a drill-down does not leave the view.

### B1a — Mission core and ad hoc teams

- **Scope.** Tables for Missions, members, and events. `prowl mission start --adhoc --seat
  <seat>=<profile>… [--worktree | --new-worktree …] [--brief -]`, `prowl mission status`, `prowl
  mission log`, `prowl mission assign <seat|member>`, which starts a seat on demand. Members get
  names (`lead`, `dev-1`). The parent is the caller, or the person. An agent that is in no Mission
  becomes a coordinator on its first start; an agent that Prowl cannot identify gets an error with
  the correction. The limits for depth, members, and live members apply from this slice, with
  fixed defaults (settings come in B4). A member launch gives the charter and waits; it makes no
  task of its own. Each member gets a short protocol card with the charter: the commands of its
  seat that exist (read a task, submit, message), the rule that it uses no other `prowl` command
  on other panes, and the rule that a request for work is a task and not a message. The card goes
  with the system prompt option of the runtime where one exists (Claude Code
  `--append-system-prompt-file`), so that it stays after a context compaction; other runtimes get
  it as the first text, and each line that Prowl types names the command that prints it again. A
  member needs no skill in its home. A member whose pane closes is "gone", and the party that gave
  its open tasks gets one notice. Each change of a Mission is an event row; `mission log` prints
  the timeline. `prowl agents resume` refuses a member, and `prowl task move` refuses a brief.
- **Out.** The policy for member panes (B1b). Resume, replace, and dismiss of a member (B1c).
  Reports to the parent (B2): until then the lead submits the brief with `prowl task done`, and B2
  removes that way. The protection of the worktree (B13): until then archive and delete behave
  as today.
- **Verify.** An agent starts an ad hoc Mission in a new worktree, the lead assigns two tasks
  to a seat that starts on demand, and `mission status` shows members and tasks. The lead submits
  the brief and the parent accepts it. `mission log` shows each assignment, delivery, read, and
  submission with its time. A member that got only its charter holds no task. A fourth level of
  Missions, a seventh member, and a 21st live member are refused.

### B1b — Mission boundaries

- **Scope.** The policy table of the plan ("Who can speak to whom"), in one place that each path
  uses, with the sender and the target as its input: `prowl send`, `prowl key`, `prowl agents
  dispatch` and `agents.input` (one handler today,
  `App/Sources/CLIService/AgentDispatchCommandHandler.swift`), `prowl message`, tasks, `prowl
  create`, and the source and roles of `prowl workflow run`. The connection of Remote Mirror is
  the person; the same socket command from an agent is not. A coordinator is not a member: its
  pane and its messages to agents in no Mission keep the behavior of today. The member token of
  the plan for a caller that the process ancestry does not show, and the check that a Codex member
  runs with no shared daemon. `prowl close` from an agent on the pane of a member follows the
  command table of the plan. Before `mission start` launches members, it checks each seat: when
  the profile of a seat can stop on a folder trust prompt in the target worktree (A9 data), the
  start response says so.
- **Verify.** Refused: a message from a member to a member of a different Mission, to an agent in no
  Mission, and to a coordinator that is not its parent; `send`, `agents dispatch`, `agents.input`,
  and a workflow role from an agent outside the Mission into a member pane; `prowl create
  --profile` from a member; a caller that Prowl cannot identify. Allowed: the same text from the
  person and from the phone; `prowl workflow run` of a member on its own pane, with all its steps;
  an agent in no Mission to a coordinator. With test doubles for the caller: a token of member 1
  from the pane of member 2, a token of an earlier launch, and a token from the shared Codex daemon
  are refused. A Codex profile in a Mission completes a task.

### B1c — Member sessions

- **Scope.** `prowl mission assign <member> --new | --resume`, `prowl mission dismiss <member>`, and
  `prowl task move --to <seat|member>`. The session rules of the plan: the lead decides for each
  assignment; tasks and items belong to the member and not to the pane. The notice to the parent
  when the lead is gone, and the start of a new or resumed lead by the parent or the person. The
  dismiss rules of the plan.
- **Verify.** Close the pane of a member with an open task and an unread item: the lead gets one
  notice, and after `--resume` the task is open and the item is delivered. Close the pane of the
  lead: the parent gets one notice, the members continue, and the resumed lead gets the
  submissions that arrived. A member with a held task is not dismissed; with force, the task is
  cancelled and no command opens it again. A member whose submission waits for the lead is
  dismissed with no force; a return of that submission then changes nothing, and a move to a second
  member gives it the task. Dismissed and gone members do not count as live.

### B2 — Reports and Needs You (data and CLI)

- **Scope.** `prowl mission report --kind progress|question|result`, `prowl mission reply`. A
  question can name a task (`--task`); a lead that sent a submission up as a question gets no
  nudge for it. Only the lead reports. A `result` report submits the task that the parent gave;
  the parent accepts or returns it. From this slice `prowl task done`, `task fail`, and
  `dispatch-complete` refuse the brief and name the report, and the report can say "failed".
  Prowl refuses a `result` report while the Mission has open
  work (the definition of the plan); `--force` sends it, and the submission then lists what was
  open. The facts of A4b on the submission also name the members that work. Needs You items in the
  store: questions and results for the person, a task that was returned more than two times, and
  requests. Each kind has its answers, and an item stays open until it is answered. A system
  notification for each new item. A minimal list in the bell popover with a reply field and the
  answers as buttons; `prowl mission reply` and the `task` commands do the same from a pane that
  has no agent. B10 makes the full UI.
- **Verify.** A question from a lead reaches its parent agent as one line; the parent sends it
  up; the person replies and the reply returns to the lead. The same works when the parent is in
  a turn at that time. A `result` report is refused while a task is not settled, while a member
  works on a message of the lead, and while a member has an unread message. It is sent with no
  force directly after the lead accepted the last task, also when the "accepted" notice is not
  read. After the third return, the person can return the task, move it, accept it (not a `fail`),
  or cancel it. The parent of a child question forwards it to the person and ends two turns: the
  child gets no "no answer", and the reply of the person reaches it through the parent. The brief
  cannot be submitted with `task done` or `dispatch-complete` while a child works. An agent that
  did not give a task cannot cancel it with `dispatch-abandon`.

### B3 — Lifecycle: complete, close, reopen, archive

- **Scope.** States completed, closed, archived. `prowl mission close` and `prowl mission reopen`
  with the rules of the plan: without `--force`, close changes nothing and lists the tasks that
  are not settled, the child Missions that are not closed, and the panes that the close protection
  of `prowl close` protects. With `--force` it closes the child Missions first. Close dismisses
  all members and closes the panes of the Mission. Timers: completed and no activity for three
  days → close, with a reminder one day before; closed for three days → archive. On archive, the
  worktree rule of the plan with the check of [100](../100-merged-worktree-cleanup/000-plan.md)
  and the archive path of A1b. Reopen follows the rules of a start: the limits, the second Mission
  in a worktree, and an error when the worktree is gone.
- **Verify.** Reopen starts each member with its session; when they do not all fit in the limit, it
  starts none. A running Mission is never closed by a timer. A close with a protected pane or an
  open child Mission fails with the list; a timer never forces. A worktree with local-only work,
  one that the person made, and one that a second Mission or a live agent uses, stay. A forced
  close with an open question to the person removes the item from Needs You.

### B4 — Limits and controls

- **Scope.** Settings for depth, members in one Mission, and live members of all Missions
  (default 20). The wake breaker. **Pause All Missions** in the menu of the Active Agents panel
  and the Command Palette, with the pause rules of the plan; the panel shows an indicator only
  while Missions are paused (B9 adds the toolbar). The optional approval switch. A request to
  raise a limit as a Needs You item with three answers. A pane of the Mission that is blocked on
  a prompt produces one notice to its lead.
- **Verify.** The 21st live member is refused with an error that names the request path; after the
  person raises the limit, the same command starts the member and the task is not lost. A paused
  Mission delivers nothing, a turn that runs continues, and the queue goes out after the pause.
  Agents that the person starts by hand do not count.

### B5 — Mission summary and sidebar rows

- **Scope.** One summary model for a Mission, used by all surfaces: a roll-up state and one reason
  line. The states, in order of priority: needs you (an item for the person, or a member on a
  permission prompt), problem (paused, interrupted, a task over the return limit, a member that is
  gone with open work), running (a member works, or a gate workflow runs), waiting (no member
  works and work is open), and completed (not seen, then seen). The reason line comes from the
  ledger ("2 of 5 tasks · dev works on T3", "waits for the parent", "a draft in dev-1 holds 2
  items"). Sidebar: one row for each Mission under its worktree row
  (`App/Sources/Features/Repositories/Views/WorktreeRowsView.swift`), collapsed by default, with
  member avatars; a state label only when the Mission needs attention. It opens to member rows. An
  agent with no Mission is a row too. The activity mark of the worktree row uses the roll-up
  state. A setting hides the rows.
- **Verify.** Unit tests for the roll-up order and each reason line, with fixtures for the states
  that later slices add (paused, interrupted, a gate). A click on a member row
  focuses its pane. State is text and shape, not color only. The order of worktrees and the
  worktree hotkeys do not change.

### B6 — Active Agents: one row for each Mission

- **Scope.** The Active Agents panel shows one row for each Mission and one row for each agent
  with no Mission (`App/Sources/Features/ActiveAgents/Models/ActiveAgentEntry.swift` gets a
  Mission entry). Row: team name and project, roll-up state; worktree and reason line; member
  avatars. A click focuses the pane of the lead; a click on an avatar focuses that member; hover
  shows the member list; a disclosure control opens member rows. The row opens by itself when a
  member is on a permission prompt, and so do the rows above it. A child Mission is a row under
  its parent, collapsed by default; the parent can be the row of a coordinator. The three sort
  orders apply to rows. The agent navigation shortcuts move between rows; a new pair of shortcuts
  moves between the members of the current Mission. `prowl agents --json` keeps its list of agents
  and adds the Mission and the seat of each.
- **Verify.** A Mission with six members is one row. A blocked member is one click away, also in a
  child Mission of a collapsed row. The panel of a user who has no Mission is the same as today.

### B7 — Agent Island for Missions

- **Scope.** The state counts of the bar count rows, not members. Attention cells, in this order:
  an item for the person (question, request, third return, result), a member on a permission
  prompt, a completed Mission. A cell shows the team name and the reason line. A click opens the
  Needs You item, or focuses the blocked member, or the lead. The expanded roster uses the rows of
  B6.
- **Verify.** A Mission with six members adds one to one count. The island still reads the
  state of Active Agents and decides no state of its own.

### B8 — Reminders inside a Mission

- **Scope.** The reminder rule of the plan: a turn of a member in which the person submitted no
  text is not marked Done when it ends, and no bell, Dock badge, or move of the worktree occurs.
  When the person submitted text in the pane at any time in the turn, the behavior of today
  applies. New reminder events: a Needs You item (system notification, Dock badge) and a member on
  a permission prompt (the Mission needs you; one reminder, not one for the pane and one for the
  Mission). A member that waits shows "waiting" with its reason, not Done. A coordinator that ends
  its turn while it waits for a child Mission shows "waiting" too.
- **Verify.** A Mission that runs for one hour with no question produces no notification and no
  unread mark. Text that the person types into a member pane produces the usual Done reminder,
  in an idle pane and in a turn that a delivery started. A delivery that arrives in a turn of the
  person does not remove the Done reminder.

### B9 — Mission panel and toolbar status

- **Scope.** The Mission panel: members, tasks with their states, child Missions, timeline,
  Pause, Close, Reopen. The toolbar status item shows the summary of the Mission of the selected
  worktree (with two, the selection rule of the plan) and the pause indicator. A workflow run
  that a member started is a part of that summary and takes no second item. Hover shows the
  panel; a click pins it, as for a workflow run.
- **Verify.** Close in the panel closes all panes of the Mission. A worktree with a Mission and
  a workflow run of a member shows one status item.

### B10 — Needs You UI

- **Scope.** Needs You at the top of the bell popover: questions with a reply field, results
  with their links and Accept / Return, requests with their answers. The badge of the bell counts
  the open items and the unread notifications. A view of the popover does not close an item.
  "Jump to Latest Unread" includes them, and a new action goes to the next item.
- **Verify.** A reply reaches the agent that asked. An item stays, and stays in the badge, after
  the popover was open and after an app restart, until the person answers it.

### B11 — Tabs, Shelf, Command Palette, keyboard

- **Scope.** The tab of a member has the seat name as its title and the profile icon; the tab
  of the lead is first. Shelf: a spine with a Mission has a team mark and the roll-up state; a
  tab slot shows the seat name. Command Palette: go to a Mission, open Needs You, pause or
  resume all Missions, close or reopen the current Mission. Accessibility labels for Mission
  rows.
- **Verify.** A custom tab title of the person still wins over the seat name. Each new action
  has a row in the Command Palette and can get a shortcut.

### B12 — Resume a Mission after a restart

- **Scope.** At launch, each Mission that was running or paused becomes interrupted. **Resume**
  (sidebar, `prowl mission resume`, and the panel when B9 exists) starts each member with its
  session and delivers the queue. A task that was working gets one line: it was interrupted;
  continue. The rules of the plan for a runtime with no resume, for the limits, and for a start
  that fails.
- **Verify.** Quit the app in the middle of a task, start it, resume, and the Mission reaches
  its `result` report. A submission that arrived before the quit and was not read reaches the
  lead after the resume. A member whose session cannot be resumed continues its task in a new
  session.

### B13 — Missions protect their worktree

- **Scope.** The worktree guard of the plan, in the worktree lifecycle
  (`App/Sources/Features/Repositories/Reducer/RepositoriesFeature+WorktreeLifecycle.swift`), so that
  each path asks it: the sidebar, the cleanup sheet, `prowl worktree archive`, and the action after
  a merged pull request. A person gets the offer to close the Missions first. The new decision
  for an automatic action after the last close, with the check of
  [100](../100-merged-worktree-cleanup/002-lossless-selection.md). It comes after B3, because
  before that slice nothing could end the protection.
- **Verify.** For Archive and for Delete: a pull request that merges while a Mission works, is
  interrupted, or waits for its parent changes nothing. After the merge, a file is changed or a
  different branch is checked out, and a timer closes the Mission: the worktree stays. With two
  Missions, the close of the first one changes nothing. With no risk, the close of the last one
  runs the action. `prowl worktree archive` fails with the list of Missions.

## Phase C — Team definitions

| ID | Slice | Size | Depends on | Status |
| --- | --- | --- | --- | --- |
| C1 | Team bundle: format, discovery, validation | M | B1a | Planned |
| C2 | Start from a bundle: binding, frozen copy, charters | L | C1, B1b | Planned |
| C3a | Gates | L | C2, B8, B12 | Planned |
| C3b | Workflow roles that bind to seats | M | C3a | Planned |
| C4 | Bundled teams, team guide and skill, `team save` | M | C2, C3a | Planned |
| C5 | Start a team from the UI | M | C2 | Planned |
| C6 | Settings › Agents › Teams editor | L | C2, C3b | Planned |

### C1 — Team bundle: format, discovery, validation

- **Scope.** `*.pwlteam` with `team.yaml` (`prowl.team/v1`): seats, lead,
  protocol, workflows, gates, children, limits. Three sources with the rules of workflows.
  `prowl team list|validate|schema`. A document package type for Finder, as for `.pwlworkflow`.
- **Verify.** `validate` works with Prowl closed and reports each error with its field. A
  repository file wins over a user file with the same ID. `prowl.*` IDs are reserved. `team list`
  shows a team that needs a later slice as not startable, with the reason.

### C2 — Start from a bundle: binding, frozen copy, charters

- **Scope.** `prowl mission start <team>`. Seats bind to local profiles (remembered choice,
  `suggest`, Recommended, question). The Mission keeps a frozen copy. The charter of each seat
  and the protocol text of the team go through the card path of B1a; this slice adds the Codex
  path (`-c developer_instructions`). A seat that starts `on-start` or `on-demand`.
- **Verify.** A team from a repository starts on a Mac with different profile names after one
  binding question. The charter of a lead is still active after a context compaction in Claude
  Code (manual test) and the result for Codex is recorded.

### C3a — Gates

- **Scope.** `gates.submit.<seat>: { run: <workflow>, verdict: <value>, summary: <value> }`. A
  workflow has no general final verdict, so the gate names the values that it reads from the
  finished run; for Review Loop these are `state.outcome` and the `summary` delivery
  (`App/Resources/workflows/review-loop.pwlworkflow/workflow.yaml`), and `team validate` checks
  that they exist. After `task done`, Prowl saves the gate attempt and starts the workflow with
  the member as its source; Prowl types the first step, as for a start from the UI. The task
  cannot be accepted or returned until the attempt ends, and the lead gets one notice then, not at
  the submission. The rules of the plan apply: the verdict in the headline, the gate summary
  before the report, new facts, a saved copy of the summary, the queue of gates for one member,
  the mapping of Review Loop verdicts, the attempt number, and "no verdict" with its reason.
  `prowl task gate <id> --retry | --cancel`; `prowl workflow cancel` on a gate run follows the
  command table. `gates.result`: `sections` (the refusal of a result with open work is structure,
  in B2). A member in a gate gets its items with no hold. The panes of the gate belong to the
  Mission: they count for the limits, a prompt in them sends the notice of B4, a run that needs
  attention makes the Mission "needs you", a pause holds the next step, and `mission close` stops
  the gate and closes them. The notifications of the run go through the Mission (B8 rule).
- **Verify.** A submission with a `review` gate reaches the lead only after the workflow ends,
  with the verdict in the line; `task accept` before that is refused. A message of the lead
  reaches a member in the middle of a gate. Two submissions of one member run two gates, one after
  the other. `needs user decision` makes a question for the lead and no Needs You item. A `result`
  report with a missing section is refused. `mission close` closes the reviewer pane of the gate.
  A quit in the middle of a gate gives the lead "no verdict: interrupted" after the resume, and
  `--retry` runs it again; a quit after the end of the workflow and before the notice gives the
  verdict. A refused start, then a retry, then a quit after the end of the second run gives one
  notice with the second verdict, and both attempts stay in the record. With the live limit
  reached, the submission stays and the notice names the limit.

### C3b — Workflow roles that bind to seats

- **Scope.** A launch role of a workflow can name a seat of the Mission in the team file
  (`gates.submit.<seat>.roles: { reviewer: <seat> }`). The run uses the live member of that seat,
  or starts one as a member, and opens no other pane. Today a `launch` step refuses a role that
  has a pane, and **Relaunch Role** removes the binding and opens a new pane
  (`App/Sources/Domain/Workflow/WorkflowRunMachine.swift`). For a role that is bound to a seat, a
  `launch` step sends its prompt as a message to the member, with the same output contract, and
  Relaunch Role resumes or replaces the member of the seat. An open task of that member does not
  stop the run (A4a); when the member is in a different run, the gate waits for its end. The
  binding is refused when the workflow has a `close:` step for that role, or when the role is the
  seat that submits. The member keeps its session between gate runs. Without this slice each gate
  run starts a new pane (spike finding 13).
- **Verify.** The reviewer of the workflow is the reviewer member of the Mission, and a second
  gate run uses the same pane, also while the reviewer has an open task. Two gates that need the
  same reviewer run one after the other. The first run with a live reviewer starts no pane. After
  the pane of the reviewer closes in the middle of a run, Relaunch Role starts the member again
  and the run ends with its verdict. A workflow that runs outside a Mission is not changed.

### C4 — Bundled teams, team guide and skill, `team save`

- **Scope.** Bundled teams Solo, Feature Team, Review Desk. `prowl team guide [<topic>]` prints
  the guide for leads and for authors of team files from the app, so that it is the same version
  as the commands. The guide has the rules that the spike found: one task is one change that a
  reviewer can read; a request for work is a task; read the facts of a submission before an
  accept; give no new writing task in the worktree while a gate reviews it. The bundled
  `prowl-team` skill is a short entry that tells an agent when to start a Mission and to read that
  guide; `prowl skills install` installs it with `prowl-cli`. `prowl team save <mission> --as
  <id>` writes an ad hoc team as a bundle. Manual pages in `docs/components/`.
- **Verify.** Each bundled team passes `validate` and completes one real task. A saved team
  starts again with the same seats.

### C5 — Start a team from the UI

- **Scope.** A **Start a team** section in the Agents popover and "Start Team: <name>" in the
  Command Palette. The start sheet: seats and their profiles, worktree (current or new), brief.
  The sheet opens only when something is not decided.
- **Verify.** A team whose seats are bound starts with one click. A file with errors is listed
  dimmed with its reason.

### C6 — Settings › Agents › Teams editor

- **Scope.** The list by source and the editor: seats, lead, protocol text,
  workflows, gates, child teams, limits; **Create with Agent**. The editor writes the bundle.
- **Verify.** A team that is made in the editor passes `validate` and starts. An edit does not
  change a Mission that runs.

## Phase D — Memory and reach

| ID | Slice | Size | Depends on | Status |
| --- | --- | --- | --- | --- |
| D1 | Project identity | S | — | Planned |
| D2 | Personal and project memory: store and CLI | M | D1 | Planned |
| D3 | Index, injection, and removal from the index | M | D2, A3 | Planned |
| D4 | Memory in Settings; changes to rules need approval | M | D2, B2, C1 | Planned |
| D5 | Tidy workflow | M | D3, B2 | Planned |
| D6 | Clone a profile with a Dedicated Home | S–M | — | Planned |
| D7 | Missions on the phone | M | B5, B10 | Planned |
| D8 | Cost of a Mission | S–M | B9 | Planned |
| D9 | Canvas for one Mission | S–M | B5 | Planned |
| D10 | Team memory | M | C2, D3, B3 | Planned |

### D1 — Project identity

- **Scope.** A project ID from the normalized `origin` URL (`host/owner/repo`). The folder
  `~/.prowl/config/memory/projects/<project-id>/` uses it as its name, with a rule that makes
  the ID a safe folder name. A repository with no `origin` has no ID unless the
  person sets one; its memory is local (the storage table of the plan).
- **Verify.** Two clones and all worktrees of one repository give the same ID over SSH and
  HTTPS URLs. A fork gives a different ID.

### D2 — Personal and project memory: store and CLI

- **Scope.** One store type for the memory tree of the plan (`~/.prowl/config/memory/`): a store
  is a folder with one file for each fact and `archive/` for the retirement records, and the
  kind of the store is only its key. This slice adds the stores `profiles/<profile-uuid>/` and
  `projects/<project-id>/`. Fact files have frontmatter (title, source profile, Mission, task,
  time, optional expiry). `prowl memory add --to me|project`, `list`, `show`,
  `search`, `retire <id> --reason`. `--to team` fails with a clear error until D10. A write is
  effective at once. The rules of the plan for two Macs: unique file names, no change to a fact
  file, a retirement is a new file, and expiry is a date that a reader checks. `--to me` needs a
  profile; an agent with none gets an error. The protocol card of a member (B1a) gets the memory
  commands when both slices exist.
- **Verify.** Two agents add facts at the same time with no loss. A fact that one agent
  retires is out of `memory list` and shows the reason and the name of the agent with
  `--retired`. Two clones of one config repository retire the same fact and expire a second one;
  `prowl sync` merges them with no conflict. A repository with no `origin` writes nothing to the
  config folder. A personal fact is in `config/memory/profiles/`, and the folder of the profile in
  `config/profiles/` does not change. `prowl sync` carries the new tree with no change to its
  rules.

### D3 — Index, injection, and removal from the index

- **Scope.** A generated `MEMORY.md` for each store, in `~/.prowl/state/memory/` with the same
  folders as the config tree (not synced; made again after a change or a pull). An agent that Prowl starts from a profile gets the indexes
  of its personal store and of the project store at launch. Read counts stay in the coordination
  store. When a store has more than 200 facts that can be in the index, the facts that were read
  least recently leave it.
- **Verify.** A new agent in a project sees a fact that another agent wrote there. With 201
  facts, the index has 200 lines, and `memory search` finds the fact that left. Two Macs with
  different read counts have different indexes, and `prowl sync` has nothing to commit.

### D4 — Memory in Settings; changes to rules need approval

- **Scope.** A list of facts by store in Settings, with edit, retire, and delete; new facts are
  marked. A store whose profile or team was deleted stays and shows as "no owner", with the
  actions delete and move to a different owner; the delete of a profile or a team says that its
  memory stays. `prowl memory propose --target agents|protocol --patch -`: the request of an agent to
  change a repository `AGENTS.md` or the `protocol.md` of a user team. It is a Needs You item with
  the diff; Prowl applies it only after approval, and refuses it when the file changed after the
  request.
- **Verify.** A proposal for `AGENTS.md`, and one for the `protocol.md` of a user team in
  `config/teams/`, change the file only after the approval. A proposal for a bundled team is
  refused. After the delete of a profile, its facts are in the list under "no owner", and a move
  gives them to a second profile.

### D5 — Tidy workflow

- **Scope.** A bundled workflow that reads the facts of one store and proposes merges,
  retirements, and deletions. With a config folder in Git, the result is one commit. With no Git,
  the workflow retires facts and deletes none, because nothing could bring them back. A reminder
  in Needs You when more than 200 facts of a store can be in its index.
- **Verify.** A tidy run in a Git config folder is one commit that the person can revert. A run
  with no Git leaves each fact file on the disk. The 201st fact makes one reminder.

### D6 — Clone a profile with a Dedicated Home

- **Scope.** `prowl profiles add --duplicate-of … --dedicated-home` and the same action in
  Settings, with an option to copy the global instructions and skills into the new home. No
  credentials are copied. The duplicate of today keeps the environment rows and the Extra
  Arguments (`App/Sources/CLIService/ProfilesCommandHandler.swift`), and these can hold a key. This
  clone leaves both out, and the result lists their names, not their values, so that the person
  can add what is safe.
- **Verify.** A source with an invented key in an environment row gives a clone with no such row,
  in the CLI and in Settings. The clone of a profile that signs in through its home asks for
  sign-in, and loads the copied instructions.

### D7 — Missions on the phone

- **Scope.** Remote Mirror groups panes by Mission with the summary of B5, sends Needs You
  items, and accepts replies.
- **Verify.** A reply from the phone reaches the agent that asked.

### D8 — Cost of a Mission

- **Scope.** Where a transcript has cost data (Claude Code today), the Mission panel shows the
  sum for its members.
- **Verify.** The sum is equal to the sum of the transcripts of the members.

### D9 — Canvas for one Mission

- **Scope.** Canvas can show the cards of one Mission; a card title is the seat name.
- **Verify.** The canvas of a Mission shows its members only, and the general canvas does not
  change.

### D10 — Team memory

- **Scope.** The team store of the plan, `config/memory/teams/<team-key>/`, with the store type
  of D2, and `prowl memory add --to team`. A
  member of a Mission from a bundle gets the index of the team store with its charter. When the
  parent accepts the result of such a Mission, the lead gets one item that starts a turn: write
  what the team learned. It is best effort and not an obligation: the Mission stays completed, and
  there is no nudge. A close drops the item when the lead did not take it. When the lead works on
  it, the close protection applies, as for each working agent: a close needs force, and a timer
  tries again the next day. An ad hoc Mission has no team store and gets no such item.
- **Verify.** A user team and a repository team with the same ID keep their facts apart. A write for
  a bundled team goes to `config/memory/teams/`, makes no folder in `config/teams/`, and `team
  list` does not change. A lead gets
  the item once after the accept. A close before the delivery works with no force; a close while
  the lead writes lists its pane. An ad hoc Mission gets no item.

## Not in this plan

- Composition of profile instructions from a base, a role, and a skill list inside Prowl.
- An explicit interrupt of a working agent.
- Team memory or project memory that is committed to a repository for all contributors.
- Aliases that join a fork and its upstream into one project.
