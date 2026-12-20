# 103 — Agent Teams and Missions: Delivery Plan

> Living document. It lists each phase and each PR slice of [000-plan.md](000-plan.md). Update
> the **Status** column when a slice starts and when its PR merges. Each slice that ships
> writes its own numbered amendment (`003-…` and up) in this folder.

## Rules for all slices

- One slice is one pull request. Dependent slices use `gh stack`.
- A slice is useful when it ships. It does not depend on a later slice.
- Each new CLI command follows the contract governance of
  `docs-ai/013-prowl-cli/contracts/` and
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

Order: A1a, A1b, and A2 first (independent, useful at once). A3 before A4, A5, A6, A7. Phase B
needs A1a, A1b, and A2–A6. Phase C needs B1a–B3. D1 and D2 have no dependency on other slices; D3 needs only A3. A1c, A8, A9, and D6 have no dependency and can go at any time.

A slice ID does not change after this plan merges. A slice that must be split gets letters
(A1a, A1b). A new slice gets the next free number of its phase.

## Phase A — Primitives

| ID | Slice | Size | Depends on | Status |
| --- | --- | --- | --- | --- |
| A1a | `prowl worktree create` | L | — | Code on a local branch (spike); no PR |
| A1b | `prowl worktree archive` | L | A1a | Code on a local branch (spike); no PR |
| A1c | `prowl worktree list` | S | — | Planned |
| A2 | Messages to a working agent | S–M | — | Planned |
| A3 | Coordination store | M–L | — | Planned |
| A4 | Tasks: IDs, more than one for each pane, adjudication | M | A3 | Planned |
| A5 | Inbox and notify | M | A2, A4 | Planned |
| A6 | Durable agent identity and resume | M–L | A3 | Planned |
| A7 | Workflow run index in the store | M | A3; after A5 | Planned |
| A8 | Bundled skills in Dedicated Homes | S | — | Planned |
| A9 | Folder trust option for profiles | S–M | — | Planned |

### A1a — `prowl worktree create`

- **Scope.** `prowl worktree create <repository> [--branch] [--base] [--fetch]`. It uses the
  path of the UI
  (`App/Sources/Features/Repositories/Reducer/RepositoriesFeature+WorktreeCreation.swift`), so
  the names, the copy rules, the location, and the setup script apply. It shows no sheet and
  does not change the selection or the focus. The success means that the first tab of the
  worktree exists.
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
  A3. `agents dispatch` keeps its idle rule until A4.
- **Verify.** A message reaches a working Claude Code agent and a working Codex agent, and the
  command returns `delivered`. A message for an agent on a permission prompt returns `queued`
  and arrives after the prompt is answered. Nothing is typed into a draft.

### A3 — Coordination store

- **Scope.** SQLite at `~/.prowl/state/coordination.sqlite`, opened only by the app. A small
  store type with migrations. The first tenants: dispatch records (they survive a restart; the
  cap of 256 goes away) and the held messages of A2. Bodies are files in `~/.prowl/state/`.
  The slice selects the SQLite wrapper and records the reason.
- **Out.** Any table for Missions.
- **Verify.** A pending dispatch survives an app restart and `agents wait --dispatch` on it
  returns a correct state. A migration test opens a version 1 file with version 2 code. The
  store is not in `~/.prowl/config/`.

### A4 — Tasks: IDs, more than one for each pane, adjudication

- **Scope.** A dispatch becomes a task with a short ID. `prowl task read <id>`,
  `prowl task done|fail <id>`, `prowl task accept <id>`, `prowl task return <id> --reason -`.
  A pane can hold more than one task. `agents dispatch` no longer needs an idle target (the
  delivery rule of the plan). `agents dispatch-complete` stays as an alias that completes the
  only pending task. States: assigned, working, submitted, accepted, returned, failed,
  cancelled. A third return fails with a clear error (the Needs You path comes in B2). Prowl
  adds measured facts to each submission: the head commit of the worktree and the count of
  files with changes that are not committed. `task read` of a submitted task shows them first.
- **Verify.** Two tasks on one pane complete in any order with correct receipts. Only the
  party that gave a task can accept or return it. A returned task keeps its ID. A submission
  from a worktree with a changed file shows the count.

### A5 — Inbox and notify

- **Scope.** `--notify` on `agents dispatch` and on a prompted `create`. When the task is
  submitted, fails, or its turn ends with no receipt (after one nudge), Prowl writes a notice
  to the inbox of the caller and types one line. `prowl inbox`, `prowl inbox read <id>`.
  Item states: queued, delivered, read. Items for one target in a short time go as one line.
  Each line carries the item ID, and the sender that `inbox read` shows is the one that Prowl
  identified from the process ancestry. An item has a wake flag: a notice that needs no action
  ("accepted") starts no turn and goes with the next line. The nudge waits while the agent has
  open background work (the idle veto of
  [064](../064-agent-completion-signals/000-plan.md) for child work and shell jobs).
- **Verify.** A line that `prowl send` types with a made-up ID has no item: `inbox read` fails.
  A coordinator starts two workers with `--notify`, ends its turn, and gets one
  line for each submission with no `agents wait`. A notice for a coordinator on a permission
  prompt waits. `agents wait --dispatch` still works. An "accepted" notice for an idle agent
  starts no turn. An agent that ends its turn with a shell job in the background gets no nudge
  until the job ends.

### A6 — Durable agent identity and resume

- **Scope.** A record for each agent that Prowl starts from a profile: profile ID, runtime,
  native session ID, worktree, last pane. The record survives the pane and the app restart.
  `prowl agents resume <agent>` starts the profile again with the resume flag of the runtime
  (Claude Code and Codex first; `App/Sources/Domain/AgentRuntime/AgentRuntimeAdapter.swift`
  gets a resume intent). Pending tasks and inbox items follow the agent to its new pane.
- **Verify.** Close a pane, resume the agent, and it continues its session; a queued item is
  delivered to the new pane. The same after an app restart. A runtime with no resume support
  returns a clear error.

### A7 — Workflow run index in the store

- **Scope.** The index and state of workflow runs (today `history.json` and the state part of
  `run.json`, written by `App/Sources/Domain/Workflow/WorkflowRunStore.swift`) move to the
  store. Prompts, deliveries, action output, `log.md`, and the frozen bundle stay files. No
  migration of old runs: history keeps three days.
- **Verify.** Workflow History shows runs from the store. The retention and the 5 GiB budget
  rules keep their behavior. The rules for the pair of files are gone from the code.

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
| B1a | Mission core and ad hoc teams | L | A1a, A1b, A2–A6 | Planned |
| B1b | Mission boundaries | M | B1a | Planned |
| B2 | Reports and Needs You (data and CLI) | M | B1a | Planned |
| B3 | Lifecycle: complete, close, reopen, archive | M | B1a, B2 | Planned |
| B4 | Limits and controls | M | B1b, B2 | Planned |
| B5 | Mission summary and sidebar rows | M | B1a | Planned |
| B6 | Active Agents: one row for each Mission | M | B5 | Planned |
| B7 | Agent Island for Missions | S–M | B6 | Planned |
| B8 | Reminders inside a Mission | M | B1a, B2 | Planned |
| B9 | Mission panel and toolbar status | M–L | B3, B5 | Planned |
| B10 | Needs You UI | M | B2 | Planned |
| B11 | Tabs, Shelf, Command Palette, keyboard | M | B5 | Planned |
| B12 | Resume a Mission after a restart | M | A6, B3 | Planned |

UI principles for B5–B11 (see section 13 of [proposal.html](proposal.html)): the Mission is the
unit of attention and has one row in each surface; all surfaces show the same summary; a
surface is quiet while a Mission runs normally; a drill-down does not leave the view.

### B1a — Mission core and ad hoc teams

- **Scope.** Tables for Missions, members, and events. `prowl mission start --adhoc --seat
  <seat>=<profile>… [--worktree | --new-worktree …] [--brief -]`, `prowl mission status`,
  `prowl mission log`, `prowl mission assign <seat|member> [--new | --resume <member>]`,
  `prowl mission dismiss`. Members get names (`lead`, `dev-1`). The parent is the caller, or
  the person. An agent that is in no Mission becomes a Mission with one seat on its first
  start. A member launch gives the charter and waits; it makes no task of its own. Each member
  gets a short protocol card with the charter: the commands of its seat (read a task, submit,
  message, memory), the rule that it uses no other `prowl` command on other panes, and the rule
  that a request for work is a task and not a message. The card goes with the system prompt
  option of the runtime where one exists (Claude Code `--append-system-prompt-file`), so that
  it stays after a context compaction; other runtimes get it as the first text, and each line
  that Prowl types names the command that prints it again. A member needs no skill in its
  home. A member whose pane closes is "gone": the party that gave its open tasks gets one
  notice, and `mission assign --resume` starts it again. Each change of a Mission is an event
  row; `mission log` prints the timeline.
- **Out.** Boundaries and limits (B1b). Reports to the parent (B2).
- **Verify.** An agent starts an ad hoc Mission in a new worktree, the lead assigns two tasks
  to a seat that starts on demand, and `mission status` shows members and tasks. `mission log`
  shows each assignment, delivery, read, and submission with its time. A member that got only
  its charter holds no task.

### B1b — Mission boundaries

- **Scope.** The rules that make a Mission a closed unit. `prowl message` refuses a target
  outside the Mission. Depth and member limits with fixed defaults (settings come in B4). A
  pane of a member refuses `prowl send` and `prowl key` from each other agent, members of the
  same Mission included; reads stay open. Input of the person and of Remote Mirror is not
  changed. A member gets a Mission token in its launch environment for the case where Prowl
  cannot identify the caller from the process ancestry. Before `mission start` launches
  members, it checks each seat: when the profile of a seat can stop on a folder trust prompt in
  the target worktree (A9 data), the start response says so.
- **Verify.** A message to a member of another Mission is refused. A fourth level of Missions
  is refused. `prowl send` from another agent into a member pane is refused, and the same text
  from the person arrives. A Codex member completes a task with the token when the process
  ancestry gives no pane.

### B2 — Reports and Needs You (data and CLI)

- **Scope.** `prowl mission report --kind progress|question|result`, `prowl mission reply`.
  Only the spokesperson reports. A `result` report submits the task that the parent gave; the
  parent accepts or returns it. Prowl refuses a `result` report while a task of the Mission is
  not settled, a member works, or a member has an item that it did not read; `--force` sends
  it, and the submission then lists what was open. The facts of A4 on the submission also name
  the members that work. Needs You items in the store: questions and results for the
  person, a task that was returned more than two times, and requests. A system notification
  for each new item. A minimal list in the bell popover; the full UI is B10.
- **Verify.** A question from a lead reaches its parent agent as one line; the parent sends it
  up; the person replies and the reply returns to the lead. A `result` report is refused while
  a task is not settled, and while a member works on a message of the lead.

### B3 — Lifecycle: complete, close, reopen, archive

- **Scope.** States completed, closed, archived. `prowl mission close` (refused while a task is
  not submitted, unless forced), `prowl mission reopen`. Close dismisses all members and closes
  their panes and the panes that a gate started. It uses the close protection of `prowl close`:
  without `--force` it lists the panes with protected work and closes nothing. Timers: completed and no activity for three days → close, with a reminder one
  day before; closed for three days → archive. On archive, the worktree rule of the plan with
  the check of [100](../100-merged-worktree-cleanup/000-plan.md).
- **Verify.** Reopen starts each member with its session. A running Mission is never closed by
  a timer. A close with a protected pane fails with the list of panes; a timer never forces. A worktree with local-only work, or one that the person made, stays.

### B4 — Limits and controls

- **Scope.** Settings for depth, members in one Mission, and live members of all Missions
  (default 20). The wake breaker. **Pause All Missions** in the menu of the Active Agents panel,
  the menu of the toolbar status item, and the Command Palette; the toolbar shows an indicator
  only while Missions are paused. The optional approval switch. A request to raise a limit as a Needs You item with three
  answers. A pane of the Mission that is blocked on a prompt (a member, or a pane that a gate
  started) produces one notice to its lead. A pane that a gate started counts as a live
  member.
- **Verify.** The 21st live member is refused with an error that names the request path. A
  paused Mission delivers nothing and resumes with its queue. Agents that the person starts by
  hand do not count.

### B5 — Mission summary and sidebar rows

- **Scope.** One summary model for a Mission, used by all surfaces: a roll-up state and one
  reason line. The states, in order of priority: needs you (an item for the person, or a member
  on a permission prompt), problem (paused, interrupted, a task over the return limit, a member that is gone with open
  work), running
  (a member works, or a gate workflow runs), waiting (no member works and work is open), and
  completed (not seen, then seen). The reason line comes from the ledger ("2 of 5 tasks · dev
  works on T3", "waits for the parent"). Sidebar: one row for each Mission under its worktree
  row (`App/Sources/Features/Repositories/Views/WorktreeRowsView.swift`), collapsed by default,
  with member avatars; a state label only when the Mission needs attention. It opens to member
  rows. An agent with no Mission is a row too. The activity mark of the worktree row uses the
  roll-up state. A setting hides the rows.
- **Verify.** Unit tests for the roll-up order and each reason line. A click on a member row
  focuses its pane. State is text and shape, not color only. The order of worktrees and the
  worktree hotkeys do not change.

### B6 — Active Agents: one row for each Mission

- **Scope.** The Active Agents panel shows one row for each Mission and one row for each agent
  with no Mission (`App/Sources/Features/ActiveAgents/Models/ActiveAgentEntry.swift` gets a
  Mission entry). Row: team name and project, roll-up state; worktree and reason line; member
  avatars. A click focuses the pane of the lead; a click on an avatar focuses that member;
  hover shows the member list; a disclosure control opens member rows. The row opens by itself
  when a member is on a permission prompt. A child Mission is a row under its parent, collapsed
  by default. The three sort orders apply to rows. The agent navigation shortcuts move between
  rows; a new pair of shortcuts moves between the members of the current Mission.
  `prowl agents --json` keeps its list of agents and adds the Mission and the seat of each.
- **Verify.** A Mission with six members is one row. A blocked member is one click away. The
  panel of a user who has no Mission is the same as today.

### B7 — Agent Island for Missions

- **Scope.** The state counts of the bar count rows, not members. Attention cells, in this
  order: an item for the person (question, request), a member on a permission prompt, a
  completed Mission. A cell shows the team name and the reason line. A click opens the Needs You
  item, or focuses the blocked member, or the lead. The expanded roster uses the rows of B6.
- **Verify.** A Mission with six members adds one to one count. The island still reads the
  state of Active Agents and decides no state of its own.

### B8 — Reminders inside a Mission

- **Scope.** A turn has an origin: a delivery of Prowl, or input of the person in the pane.
  When a turn that a delivery started ends, the agent is not marked Done, and no bell, Dock
  badge, or move of the worktree occurs. A turn that the person started keeps the behavior of
  today. New reminder events: a Needs You item (system notification, Dock badge), a member on a
  permission prompt (the Mission needs you), a Mission that pauses or is interrupted (one
  notification). A member that waits shows "waiting" with its reason, not Done.
- **Verify.** A Mission that runs for one hour with no question produces no notification and no
  unread mark. Text that the person types into a member pane produces the usual Done reminder.

### B9 — Mission panel and toolbar status

- **Scope.** The Mission panel: members, tasks with their states, child Missions, timeline,
  Pause, Close, Reopen. The toolbar status item shows the summary of the Mission of the selected
  worktree; a gate workflow that runs is a part of that summary and takes no second item. Hover
  shows the panel; a click pins it, as for a workflow run.
- **Verify.** Close in the panel closes all panes of the Mission. A worktree with a Mission and
  a gate workflow shows one status item.

### B10 — Needs You UI

- **Scope.** Needs You at the top of the bell popover: questions with a reply field, results
  with their links, requests with their answers. The badge of the bell includes these items.
  "Jump to Latest Unread" includes them, and a new action goes to the next item.
- **Verify.** A reply reaches the agent that asked. An item stays after an app restart until
  the person handles it.

### B11 — Tabs, Shelf, Command Palette, keyboard

- **Scope.** The tab of a member has the seat name as its title and the profile icon; the tab
  of the lead is first. Shelf: a spine with a Mission has a team mark and the roll-up state; a
  tab slot shows the seat name. Command Palette: go to a Mission, open Needs You, pause or
  resume all Missions, close or reopen the current Mission. Accessibility labels for Mission
  rows.
- **Verify.** A custom tab title of the person still wins over the seat name. Each new action
  has a row in the Command Palette and can get a shortcut.

### B12 — Resume a Mission after a restart

- **Scope.** At launch, each Mission that was running becomes interrupted. **Resume** (panel,
  sidebar, `prowl mission resume`) starts each member with its session and delivers the queue.
  A task that was working gets one line: it was interrupted; continue.
- **Verify.** Quit the app in the middle of a task, start it, resume, and the Mission reaches
  its `result` report.

## Phase C — Team definitions

| ID | Slice | Size | Depends on | Status |
| --- | --- | --- | --- | --- |
| C1 | Team bundle: format, discovery, validation | M | B1a | Planned |
| C2 | Start from a bundle: binding, frozen copy, charters | L | C1 | Planned |
| C3a | Gates | M–L | C2, B2 | Planned |
| C3b | Workflow roles that bind to seats | M | C3a | Planned |
| C4 | Bundled teams, team guide and skill, `team save` | M | C2, C3a | Planned |
| C5 | Start a team from the UI | M | C2 | Planned |
| C6 | Settings › Agents › Teams editor | L | C1, C5 | Planned |

### C1 — Team bundle: format, discovery, validation

- **Scope.** `*.pwlteam` with `team.yaml` (`prowl.team/v1`): seats, leader, spokesperson,
  protocol, workflows, gates, children, limits. Three sources with the rules of workflows.
  `prowl team list|validate|schema`. A document package type for Finder, as for `.pwlworkflow`.
- **Verify.** `validate` works with Prowl closed and reports each error with its field. A
  repository file wins over a user file with the same ID. `prowl.*` IDs are reserved.

### C2 — Start from a bundle: binding, frozen copy, charters

- **Scope.** `prowl mission start <team>`. Seats bind to local profiles (remembered choice,
  `suggest`, Recommended, question). The Mission keeps a frozen copy. The charter of each seat
  and the protocol text of the team go through the card path of B1a; this slice adds the Codex
  path (`-c developer_instructions`). A seat that starts `on-start` or `on-demand`.
- **Verify.** A team from a repository starts on a Mac with different profile names after one
  binding question. The charter of a lead is still active after a context compaction in Claude
  Code (manual test) and the result for Codex is recorded.

### C3a — Gates

- **Scope.** `gates.submit.<seat>: { run: <workflow> }`: after `task done`, Prowl starts the
  workflow with the member as its source, waits for the end, and then writes one notice. The
  headline of the notice is the final verdict. The submission shows the final summary of the
  workflow first and the report of the member second. `gates.result`: `sections` (the refusal
  of a result with open work is structure, in B2). The mapping of Review Loop verdicts of the
  plan: `needs user decision` is a question to the lead. A member in a gate gets its items with
  no hold. A pane that a gate starts belongs to the Mission: it counts for the limits, a prompt
  in it sends the notice of B4, and `mission close` closes it. A gate run that an app restart
  interrupted starts again when the Mission resumes.
- **Verify.** A submission with a `review` gate reaches the lead only after the workflow ends,
  with the verdict in the line. A message of the lead reaches a member in the middle of a gate.
  `needs user decision` makes a question for the lead and no Needs You item. A `result` report
  with a missing section is refused. `mission close` closes the reviewer pane of the gate.

### C3b — Workflow roles that bind to seats

- **Scope.** A launch role of a workflow can name a seat of the Mission in the team file
  (`gates.submit.<seat>.roles: { reviewer: <seat> }`). The run uses the live member of that
  seat, or starts one as a member, and opens no other pane. The member keeps its session
  between gate runs. Without this slice each gate run starts a new pane (spike finding 13).
- **Verify.** The reviewer of the workflow is the reviewer member of the Mission, and a second
  gate run uses the same pane. A workflow that runs outside a Mission is not changed.

### C4 — Bundled teams, team guide and skill, `team save`

- **Scope.** Bundled teams Solo, Feature Team, Review Desk. `prowl team guide [<topic>]` prints
  the guide for leads and for authors of team files from the app, so that it is the same
  version as the commands. The guide has the rules that the spike found: one task is one change
  that a reviewer can read; a request for work is a task; read the facts of a submission before
  an accept. The bundled `prowl-team` skill is a short entry that tells an agent
  when to start a Mission and to read that guide; `prowl skills install` installs it with
  `prowl-cli`. `prowl team save <mission> --as <id>` writes an ad hoc team as
  a bundle. Manual pages in `docs/components/`.
- **Verify.** Each bundled team passes `validate` and completes one real task. A saved team
  starts again with the same seats.

### C5 — Start a team from the UI

- **Scope.** A **Start a team** section in the Agents popover and "Start Team: <name>" in the
  Command Palette. The start sheet: seats and their profiles, worktree (current or new), brief.
  The sheet opens only when something is not decided.
- **Verify.** A team whose seats are bound starts with one click. A file with errors is listed
  dimmed with its reason.

### C6 — Settings › Agents › Teams editor

- **Scope.** The list by source and the editor: seats, lead, spokesperson, protocol text,
  workflows, gates, child teams, limits; **Create with Agent**. The editor writes the bundle.
- **Verify.** A team that is made in the editor passes `validate` and starts. An edit does not
  change a Mission that runs.

## Phase D — Memory and reach

| ID | Slice | Size | Depends on | Status |
| --- | --- | --- | --- | --- |
| D1 | Project identity | S | — | Planned |
| D2 | Memory store and CLI | M | D1 | Planned |
| D3 | Index, injection, and removal from the index | M | D2, A3 | Planned |
| D4 | Memory in Settings; changes to rules need approval | M | D2, B2 | Planned |
| D5 | Tidy workflow and the close review | M | D3, B3 | Planned |
| D6 | Clone a profile with a Dedicated Home | S–M | — | Planned |
| D7 | Missions on the phone; Canvas for one Mission | M | B10 | Planned |
| D8 | Cost of a Mission | S–M | B1a | Planned |

### D1 — Project identity

- **Scope.** A project ID from the normalized `origin` URL (`host/owner/repo`). The folder
  `~/.prowl/config/projects/<project-id>/`. A repository with no `origin` has no ID unless the
  person sets one.
- **Verify.** Two clones and all worktrees of one repository give the same ID over SSH and
  HTTPS URLs. A fork gives a different ID.

### D2 — Memory store and CLI

- **Scope.** Fact files with frontmatter (title, source profile, Mission, task, time, optional
  expiry) in the three locations of the plan. The team store works for a team that has a
  bundle (C1); before that, `--to team` fails with a clear error. `prowl memory add --to me|team|project`,
  `list`, `show`, `search`, `retire <id> --reason`. A write is effective at once. Unique file
  names, so that two writers and two Macs do not conflict.
- **Verify.** Two agents add facts at the same time with no loss. A fact that one agent
  retires moves to `archive/` with the reason and the name of the agent. An expired fact
  retires.

### D3 — Index, injection, and removal from the index

- **Scope.** A generated `MEMORY.md` for each store (not synced; made again after a change or
  a pull). An agent that Prowl starts from a profile gets the indexes of its personal store and
  of the project store at launch. A member of a Mission also gets the index of its team store,
  with the charter. Read counts stay in the
  local store. When an index is longer than 200 lines, the facts that were read least recently
  leave it.
- **Verify.** A new agent in a project sees a fact that another agent wrote there. The index
  never has more than 200 lines. A pull on a second Mac makes the index again with no conflict.

### D4 — Memory in Settings; changes to rules need approval

- **Scope.** A list of facts by store in Settings, with edit, retire, and delete; new facts are
  marked. A request of an agent to change a team `protocol.md` or a repository `AGENTS.md` is a
  Needs You item with the diff; Prowl applies it only after approval.
- **Verify.** An agent cannot change `protocol.md` of a team through Prowl with no approval.

### D5 — Tidy workflow and the close review

- **Scope.** A bundled workflow that reads the facts of one store and proposes merges,
  retirements, and deletions as one commit in the config folder. A reminder in Needs You when an
  index is over its limit. On `mission close`, the lead gets one task: write what the team
  learned to the team memory.
- **Verify.** A tidy run is one commit that the person can revert. The close review writes at
  least to the team store and does not delay a forced close.

### D6 — Clone a profile with a Dedicated Home

- **Scope.** `prowl profiles add --duplicate-of … --dedicated-home` and the same action in
  Settings, with an option to copy the global instructions and skills into the new home. No
  credentials are copied.
- **Verify.** The clone starts, asks for sign-in, and loads the copied instructions.

### D7 — Missions on the phone; Canvas for one Mission

- **Scope.** Remote Mirror groups panes by Mission with the summary of B5, sends Needs You
  items, and accepts replies. Canvas can show the cards of one Mission; a card title is the
  seat name.
- **Verify.** A reply from the phone reaches the agent that asked.

### D8 — Cost of a Mission

- **Scope.** Where a transcript has cost data (Claude Code today), the Mission panel shows the
  sum for its members.
- **Verify.** The sum is equal to the sum of the transcripts of the members.

## Not in this plan

- Composition of profile instructions from a base, a role, and a skill list inside Prowl.
- An explicit interrupt of a working agent.
- Team memory or project memory that is committed to a repository for all contributors.
- Aliases that join a fork and its upstream into one project.
